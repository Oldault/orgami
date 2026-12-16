#!/usr/bin/env bash
# hooks/room-hook.sh, every Claude Code event the room hears about. What this
# pins:
#   - no room, no token, or a checkout of another organization: every event
#     silent, no request, no background process, and fast;
#   - posts are detached: the hook answers in well under 100 ms while the
#     background poster sends session.start, files, commit, push, pr, status
#     and session.end, each as <login>/<first 8 of the session id>;
#   - files are debounced to one post per 20 s per session, and a save inside
#     the window is sent by the turn's end (Stop), never lost;
#   - the set is content: an untracked file the session did not write is not
#     in it until staged, and a change of mode alone is in neither the set
#     nor a commit's paths;
#   - a session the hook never placed in a checkout (started outside, its
#     shell moved in later) opens no lane by its turn's end or its end;
#   - a commit is sent once, with its paths, and not when its subject fails the
#     credential screen; a push only when the upstream holds HEAD;
#   - the session start adds one line: the room, the live lanes, the unread
#     counts and thread subjects, never a word of a message, and what the agent
#     is asked to do (intent first, a watch in the background); a room that
#     does not answer costs at most 1.5 s;
#   - the declare gate denies this session's first edit, commit, push or pull
#     request until `orgami room intent` succeeded, and lets it through for a
#     subagent, a file outside the checkout, a room that did not take the last
#     request, a token of another room, or ORGAMI_ROOM_GATE=0;
#   - before an edit, an unread collision thread listing the file is named
#     with the other agent, once per thread per 10 minutes, from the local
#     cache only, and not once the inbox was read;
#   - a session that started in one checkout and works in a worktree beside
#     it (by absolute path, `cd <wt> &&`, `git -C <wt>`) is reported from the
#     worktree: its files, its branch, its commits, its gate;
#   - the token is never in a process argument or a log.
#
# Network-free: curl and gh are stubs; the origin is named, never reached.
set -euo pipefail

cd "$(dirname "${BASH_SOURCE[0]}")/.."
root=$PWD
hook=$root/hooks/room-hook.sh

tmp=$(mktemp -d)
settle() {
  local i
  for i in $(seq 1 120); do
    pgrep -f -- "$tmp/" >/dev/null 2>&1 || return 0
    sleep 0.1
  done
}
trap 'settle; rm -rf "$tmp"' EXIT
tmp=$(cd "$tmp" && pwd -P)

fail=0
check() {
  if [[ $2 == "$3" ]]; then echo "ok   $1"; else
    echo "FAIL $1: expected '$3', got '$2'" >&2
    fail=1
  fi
}
has() {
  if [[ $2 == *"$3"* ]]; then echo "ok   $1"; else
    echo "FAIL $1: no '$3' in: $2" >&2
    fail=1
  fi
}
hasnt() {
  if [[ $2 != *"$3"* ]]; then echo "ok   $1"; else
    echo "FAIL $1: '$3' should not be in: $2" >&2
    fail=1
  fi
}
under() {
  if (($2 < $3)); then echo "ok   $1 (${2} ms)"; else
    echo "FAIL $1: took ${2} ms, the limit is $3" >&2
    fail=1
  fi
}

mkdir -p "$tmp/home" "$tmp/bin" "$tmp/canned" "$tmp/orgami/acme" "$tmp/empty"
export CURL_LOG=$tmp/curl.log CANNED=$tmp/canned
: >"$CURL_LOG"

cat >"$tmp/bin/curl" <<'STUB'
#!/usr/bin/env bash
# curl as the room's client calls it: the config (the token) on stdin. Logs
# argv, the config and the body; serves $CANNED/<METHOD>_<path>.json, or
# echoes a posted event back with a seq. CURL_SLEEP slows GETs, and a sleep
# past --max-time ends like curl's own timeout.
cfg=$(cat)
args=("$@") out="" method=GET url="" body="" max=""
while (($#)); do
  case $1 in
    -o) out=$2; shift 2 ;;
    -X) method=$2; shift 2 ;;
    --data-binary) body=${2#@}; shift 2 ;;
    --max-time) max=$2; shift 2 ;;
    -w | -H | -K) shift 2 ;;
    -*) shift ;;
    *) url=$1; shift ;;
  esac
done
path=/${url#*://*/}
line="ARGV ${args[*]}"$'\n'"CFG $cfg"$'\n'"REQ $method $path"
[[ -z $body ]] || line+=$'\n'"BODY $(jq -c . "$body")"
printf '%s\n' "$line" >>"$CURL_LOG"
if [[ $method == GET && -n ${CURL_SLEEP:-} ]]; then
  if awk -v s="$CURL_SLEEP" -v m="${max:-999}" 'BEGIN { exit !(s > m) }'; then
    sleep "$max"
    printf 000
    exit 28
  fi
  sleep "$CURL_SLEEP"
fi
name=$method$(printf '%s' "${path%%\?*}" | tr '/' '_')
status=200
if [[ -f $CANNED/$name.json ]]; then
  cp "$CANNED/$name.json" "$out"
elif [[ $method == POST && $path == /api/events ]]; then
  jq -c '. + {seq: 500, at: "2026-12-11T10:00:00Z"}' "$body" >"$out"
else
  echo '{"error": "nothing here"}' >"$out"
  status=404
fi
[[ -f $CANNED/$name.status ]] && status=$(cat "$CANNED/$name.status")
printf '%s' "$status"
STUB
printf '#!/usr/bin/env bash\necho "gh $*" >>"%s/gh.log"\nexit 1\n' "$tmp" >"$tmp/bin/gh"
chmod +x "$tmp/bin/curl" "$tmp/bin/gh"

URL=https://room.example.test
TOKEN=orgami_tok_0123456789abcdefTOKEN
echo '{"default": "acme"}' >"$tmp/orgami/config.json"
jq -n --arg u "$URL" '{org: "acme", now: {off: true, room: {url: $u}}}' >"$tmp/orgami/acme/config.json"

SHOP=$tmp/shop
git init -q -b main "$SHOP"
git -C "$SHOP" remote add origin https://github.com/acme/shop.git
git -C "$SHOP" config user.name t
git -C "$SHOP" config user.email t@t
mkdir -p "$SHOP/src" "$SHOP/script"
echo 'export const tick = 1' >"$SHOP/src/runtime.ts"
printf '#!/bin/sh\n' >"$SHOP/script/run.sh"
git -C "$SHOP" add -A
git -C "$SHOP" commit -q -m init
OTHER=$tmp/other
git init -q -b main "$OTHER"
git -C "$OTHER" remote add origin git@github.com:someone-else/side.git

S1=ee8c87c9-aaaa-bbbb-cccc-000000000001
S2=b0b0b0b0-aaaa-bbbb-cccc-000000000002
S3=c3c3c3c3-aaaa-bbbb-cccc-000000000003

ev() { # ev <event> <session> [tool] [extra jq object] — one hook input, in the shop
  jq -nc --arg e "$1" --arg s "$2" --arg t "${3:-}" --arg d "${CWD:-$SHOP}" --argjson x "${4:-{\}}" \
    '{hook_event_name: $e, session_id: $s, cwd: $d, transcript_path: "/dev/null"}
     + (if $t == "" then {} else {tool_name: $t} end) + $x'
}
edit() { ev "$1" "$2" Edit "$(jq -nc --arg f "$3" '{tool_input: {file_path: $f}}')"; }
bash_ev() { ev PostToolUse "$1" Bash "$(jq -nc --arg c "$2" --arg o "${3:-}" '{tool_input: {command: $c}, tool_response: {stdout: $o, stderr: ""}}')"; }

# run_hook <json> — the hook as Claude Code starts it, under a bare
# environment: out, rc, ms.
run_hook() {
  local t0 t1
  rc=0
  t0=${EPOCHREALTIME/[.,]/}
  out=$(env -i HOME="$tmp/home" PATH="$tmp/bin:/usr/bin:/bin" ORGAMI_HOME="${HOOK_HOME:-$tmp/orgami}" ORGAMI_AUTOUPDATE=0 \
    CURL_LOG="$CURL_LOG" CANNED="$CANNED" ${CURL_SLEEP:+CURL_SLEEP="$CURL_SLEEP"} ${SAFE:+CLAUDE_CODE_SAFE_MODE=1} \
    ${GATE:+ORGAMI_ROOM_GATE="$GATE"} \
    bash "$hook" <<<"$1" 2>"$tmp/hook.err") || rc=$?
  t1=${EPOCHREALTIME/[.,]/}
  ms=$(((t1 - t0) / 1000))
}
# wait_for <grep -E pattern> [n] — until the request log holds it n times (6 s at most).
wait_for() {
  local i
  for i in $(seq 1 60); do
    (($(grep -cE -- "$1" "$CURL_LOG" || true) >= ${2:-1})) && return 0
    sleep 0.1
  done
  return 1
}
# cli <session> <args...> — orgami itself, as an agent of that session runs it in the shop: rc.
cli() {
  local s=$1
  shift
  rc=0
  (cd "$SHOP" && env -i HOME="$tmp/home" PATH="$tmp/bin:/usr/bin:/bin" ORGAMI_HOME="$tmp/orgami" ORGAMI_AUTOUPDATE=0 \
    CURL_LOG="$CURL_LOG" CANNED="$CANNED" ORGAMI_SESSION_ID="$s" "$root/bin/orgami" "$@" >/dev/null 2>&1) || rc=$?
}
bodies() { grep '^BODY ' "$CURL_LOG" | cut -d' ' -f2- | jq -c --arg k "$1" 'select(.kind == $k)'; }
count() { bodies "$1" | grep -c . || true; }
context() { jq -r '.hookSpecificOutput.additionalContext // empty' <<<"$out" 2>/dev/null; }

pre_bash() { ev PreToolUse "$1" Bash "$(jq -nc --arg c "$2" '{tool_input: {command: $c}}')"; }
ALL_EVENTS=("$(ev SessionStart "$S1")" "$(edit PostToolUse "$S1" "$SHOP/src/runtime.ts")"
  "$(bash_ev "$S1" 'git commit -m x')" "$(ev Stop "$S1")" "$(ev SessionEnd "$S1")" "$(edit PreToolUse "$S1" "$SHOP/src/runtime.ts")"
  "$(pre_bash "$S1" 'git commit -m x')")
NAMES=(SessionStart "PostToolUse Edit" "PostToolUse Bash" Stop SessionEnd "PreToolUse Edit" "PreToolUse Bash commit")

# --- no room: silent, no request, nothing left running, fast --------------------------------------

quiet_all() { # quiet_all <label>
  local i worst=0
  : >"$CURL_LOG"
  for i in "${!ALL_EVENTS[@]}"; do
    run_hook "${ALL_EVENTS[$i]}"
    [[ -z $out && $rc == 0 ]] || { echo "FAIL $1: ${NAMES[$i]} said '$out' (rc $rc)" >&2; fail=1; }
    ((ms > worst)) && worst=$ms
  done
  settle
  check "$1: no request" "$(cat "$CURL_LOG")" ""
  under "$1: every event" "$worst" 100
}
HOOK_HOME=$tmp/empty quiet_all "no orgami at all"
quiet_all "a room but no token"
printf '%s\n' "$TOKEN" >"$tmp/orgami/acme/room-token"
chmod 600 "$tmp/orgami/acme/room-token"
jq -n --arg u "$URL" '{url: $u, login: "alice"}' >"$tmp/orgami/acme/room.json"
saved_events=("${ALL_EVENTS[@]}") saved_names=("${NAMES[@]}")
ALL_EVENTS=("$(CWD=$OTHER ev SessionStart "$S1")" "$(CWD=$OTHER edit PostToolUse "$S1" "$OTHER/a.ts")" "$(CWD=$OTHER ev Stop "$S1")")
NAMES=(SessionStart "PostToolUse Edit" Stop)
quiet_all "another organization's repository"
ALL_EVENTS=("${saved_events[@]}") NAMES=("${saved_names[@]}")

SAFE=1 run_hook "$(ev SessionStart "$S1")"
check "safe mode: silent" "$out|$rc" "|0"
run_hook "not json at all"
check "garbage on stdin: silent" "$out|$rc" "|0"
run_hook ""
check "empty stdin: silent" "$out|$rc" "|0"
settle
check "safe mode and garbage: no request" "$(cat "$CURL_LOG")" ""

# --- SessionStart ---------------------------------------------------------------------------------

cat >"$CANNED/GET_api_state.json" <<'JSON'
{"seq": 120, "lanes": [{"agent": {"id": "bob/12345678"}, "live": true}, {"agent": {"id": "carol/1"}, "live": true},
                       {"agent": {"id": "dan/2"}, "live": false}], "threads": []}
JSON
echo '{"seq": 120, "events": []}' >"$CANNED/GET_api_inbox.json"
: >"$CURL_LOG"
run_hook "$(ev SessionStart "$S1")"
check "start: exit 0" "$rc" 0
HINT='Before you edit, say what this session is doing: `orgami room intent "<one line>"`. Run `orgami room watch` in the background (Bash, run_in_background) so a message from another session wakes you, and start it again after handling one.'
check "start: one line of context" "$(context)" "orgami room $URL: 2 lane(s) live; nothing unread for this session. $HINT"
has "start: the watch hint" "$(context)" 'Run `orgami room watch` in the background (Bash, run_in_background)'
hasnt "start: no hint is a decision" "$out" "permissionDecision"
check "start: as SessionStart context" "$(jq -r .hookSpecificOutput.hookEventName <<<"$out")" SessionStart
wait_for '"kind":"session.start"' || true
check "start: session.start, as alice/<8>" "$(bodies session.start | jq -c '{id: .agent.id, data}')" \
  '{"id":"alice/ee8c87c9","data":{"repo":"shop","branch":"main","cwd":"shop"}}'
wait_for "REQ GET /api/inbox" 2 || true
settle
check "start: the poster filled the inbox cache" "$(jq -r .agent "$tmp/orgami/acme/cache/room/inbox-ee8c87c9.json" 2>/dev/null)" "alice/ee8c87c9"
check "start: the cache is 600" "$(stat -c %a "$tmp/orgami/acme/cache/room/inbox-ee8c87c9.json" 2>/dev/null || stat -f %Lp "$tmp/orgami/acme/cache/room/inbox-ee8c87c9.json")" 600

# A damaged cache is started again by the next post, not left to block it.
echo 'not json' >"$tmp/orgami/acme/cache/room/inbox-ee8c87c9.json"
: >"$CURL_LOG"
run_hook "$(ev Stop "$S1")"
wait_for "REQ GET /api/inbox" || true
settle
check "a damaged cache: rebuilt" "$(jq -r .agent "$tmp/orgami/acme/cache/room/inbox-ee8c87c9.json" 2>/dev/null)" "alice/ee8c87c9"

# Something unread: counts and the subject, never a word of the message.
cat >"$CANNED/GET_api_inbox.json" <<'JSON'
{"seq": 130, "events": [
  {"seq": 121, "kind": "thread.open", "agent": null,
   "data": {"thread": "t7", "type": "collision", "subject": "bob/12345678 and alice/b0b0b0b0 both touch src/runtime.ts",
            "repo": "shop", "paths": ["src/runtime.ts"], "agents": ["bob/12345678", "alice/b0b0b0b0"]}},
  {"seq": 125, "kind": "msg", "agent": {"id": "bob/12345678"}, "data": {"thread": "t7", "text": "SECRET WORDS of bob"}}]}
JSON
: >"$CURL_LOG"
run_hook "$(ev SessionStart "$S2")"
check "start, unread: the counts and the subject" "$(context)" \
  "orgami room $URL: 2 lane(s) live; 2 unread for this session in 1 thread(s): \"bob/12345678 and alice/b0b0b0b0 both touch src/runtime.ts\" — \`orgami room inbox\` shows them. $HINT"
hasnt "start, unread: never the message" "$out" "SECRET WORDS"
wait_for "REQ GET /api/inbox" 2 || true
settle

# A room that does not answer: the start waits 1.5 s at most, and says so.
: >"$CURL_LOG"
CURL_SLEEP=5 run_hook "$(ev SessionStart "$S3")"
under "start, a silent room: bounded at 1.5 s" "$ms" 2500
check "start, a silent room: says so" "$(context)" "orgami room $URL: the room did not answer within 1.5 s. $HINT"
settle

# --- PreToolUse: the declare gate ---------------------------------------------------------------------

deny() { jq -r 'select(.hookSpecificOutput.permissionDecision == "deny") | .hookSpecificOutput.permissionDecisionReason' <<<"$out" 2>/dev/null; }
D=$tmp/orgami/acme/cache/room
rm -f "$D/down"
: >"$CURL_LOG"
run_hook "$(edit PreToolUse "$S2" "$SHOP/src/runtime.ts")"
check "gate: the first edit, denied as PreToolUse" "$(jq -c '.hookSpecificOutput | [.hookEventName, .permissionDecision]' <<<"$out")" '["PreToolUse","deny"]'
has "gate: the exact command" "$(deny)" 'Run: orgami room intent "<one line: what this session is doing>", then retry.'
has "gate: the watch, too" "$(deny)" "orgami room watch"
check "gate: exit 0" "$rc" 0
under "gate: from local state" "$ms" 100
for c in 'git commit -m "x"' 'git -C . push origin main' 'gh pr create --fill' 'make && git commit -am y'; do
  run_hook "$(pre_bash "$S2" "$c")"
  has "gate: denies $c" "$(deny)" "orgami room intent"
done
run_hook "$(pre_bash "$S2" 'git status && ls')"
check "gate: any other command, silent" "$out" ""
run_hook "$(edit PreToolUse "$S2" "$tmp/scratch.txt")"
check "gate: a file outside the checkout, silent" "$out" ""
run_hook "$(ev PreToolUse "$S2" Edit "$(jq -nc --arg f "$SHOP/src/other.ts" '{tool_input: {file_path: $f}, agent_id: "a1b2c3"}')")"
check "gate: a subagent, let through" "$out" ""
GATE=0 run_hook "$(edit PreToolUse "$S2" "$SHOP/src/other.ts")"
check "gate: ORGAMI_ROOM_GATE=0, let through" "$out" ""
cp "$tmp/orgami/acme/room.json" "$tmp/room.saved"
jq '.url = "https://another.example.test"' "$tmp/room.saved" >"$tmp/orgami/acme/room.json"
run_hook "$(edit PreToolUse "$S2" "$SHOP/src/other.ts")"
check "gate: a token of another room, let through" "$out" ""
cp "$tmp/room.saved" "$tmp/orgami/acme/room.json"
check "gate: never the network" "$(cat "$CURL_LOG")" ""

# The intent cannot reach the room: the next try goes through.
echo 503 >"$CANNED/POST_api_events.status"
cli "$S2" room intent "moving the tick to the runtime"
check "gate: an intent the room did not take fails" "$rc" 1
check "gate: and is not recorded" "$([[ -e $D/sessions/b0b0b0b0.intent ]] && echo yes || echo no)" no
run_hook "$(edit PreToolUse "$S2" "$SHOP/src/other.ts")"
check "gate: a room that did not take it, let through" "$out" ""
rm -f "$CANNED/POST_api_events.status"

# Sent: the gate opens for this session, and for this one only.
cli "$S2" room intent "moving the tick to the runtime"
check "gate: the intent sent" "$rc" 0
check "gate: a room that answers again is no longer down" "$([[ -e $D/down ]] && echo yes || echo no)" no
run_hook "$(edit PreToolUse "$S2" "$SHOP/src/other.ts")"
check "gate: after the intent, the edit goes through" "$out" ""
run_hook "$(pre_bash "$S2" 'git commit -m x')"
check "gate: after the intent, the commit goes through" "$out" ""
run_hook "$(edit PreToolUse "$S3" "$SHOP/src/other.ts")"
has "gate: another session still has to say" "$(deny)" "orgami room intent"

# A session start after the intent asks only for the watch.
: >"$CURL_LOG"
run_hook "$(ev SessionStart "$S2")"
has "start, declared: the watch hint" "$(context)" "Run \`orgami room watch\` in the background"
hasnt "start, declared: no intent asked" "$(context)" "Before you edit"
wait_for "REQ GET /api/inbox" 2 || true
settle
rm -f "$D/hints/"*

# --- PreToolUse: the collision reminder, from the cache only --------------------------------------------

: >"$CURL_LOG"
run_hook "$(edit PreToolUse "$S2" "$SHOP/src/runtime.ts")"
check "pre-edit: the thread and the other agent" "$(context)" \
  "orgami room: thread t7 with bob/12345678 lists src/runtime.ts and has unread items — \`orgami room inbox\` shows them."
check "pre-edit: as PreToolUse context, never a decision" "$(jq -c '[.hookSpecificOutput.hookEventName, ([.. | objects | select(has("permissionDecision"))] | length)]' <<<"$out")" '["PreToolUse",0]'
hasnt "pre-edit: never the message" "$out" "SECRET"
under "pre-edit: from the cache" "$ms" 100
run_hook "$(edit PreToolUse "$S2" "src/runtime.ts")"
check "pre-edit: once per thread per 10 minutes" "$out" ""
run_hook "$(edit PreToolUse "$S2" "$SHOP/src/other.ts")"
check "pre-edit: a file the thread does not list" "$out" ""
GATE=0 run_hook "$(edit PreToolUse "$S1" "$SHOP/src/runtime.ts")"
check "pre-edit: another session's cache is not this one's" "$out" ""
check "pre-edit: never the network" "$(cat "$CURL_LOG")" ""
# Read, the reminder stops.
(cd "$SHOP" && env -i HOME="$tmp/home" PATH="$tmp/bin:/usr/bin:/bin" ORGAMI_HOME="$tmp/orgami" ORGAMI_AUTOUPDATE=0 \
  CURL_LOG="$CURL_LOG" CANNED="$CANNED" ORGAMI_SESSION_ID="$S2" "$root/bin/orgami" room inbox >/dev/null 2>&1)
rm -f "$tmp/orgami/acme/cache/room/hints/"*
run_hook "$(edit PreToolUse "$S2" "$SHOP/src/runtime.ts")"
check "pre-edit: nothing once the inbox was read" "$out" ""
echo '{"seq": 130, "events": []}' >"$CANNED/GET_api_inbox.json"

# --- files: debounced, and the last set never lost -----------------------------------------------------

echo 'export const tick = 2' >"$SHOP/src/runtime.ts"
# Not the session's: a backup left in the checkout, and a chmod.
echo 'notes' >"$SHOP/notes.txt"
chmod +x "$SHOP/script/run.sh"
: >"$CURL_LOG"
run_hook "$(edit PostToolUse "$S3" "$SHOP/src/runtime.ts")"
check "edit: silent" "$out" ""
under "edit: the post is detached" "$ms" 100
wait_for '"kind":"files"' || true
check "edit: the whole set, from the root, without the untracked backup or the chmod" \
  "$(bodies files | jq -c '{id: .agent.id, data}')" \
  '{"id":"alice/c3c3c3c3","data":{"repo":"shop","branch":"main","paths":["src/runtime.ts"]}}'
echo 'more' >"$SHOP/src/new.ts"
run_hook "$(edit PostToolUse "$S3" "$SHOP/src/new.ts")"
settle
check "edit inside 20 s: no second post" "$(count files)" 1
check "edit inside 20 s: marked pending" "$([[ -f $tmp/orgami/acme/cache/room/sessions/c3c3c3c3.pending ]] && echo yes)" yes
run_hook "$(ev Stop "$S3")"
under "stop: detached" "$ms" 100
wait_for '"kind":"status"' || true
settle
check "stop: the pending set sent" "$(count files)" 2
check "stop: with the file the session wrote inside the window" "$(bodies files | tail -1 | jq -c .data.paths)" '["src/new.ts","src/runtime.ts"]'
check "stop: files first, then idle" "$(grep '^BODY ' "$CURL_LOG" | cut -d' ' -f2- | jq -r .kind | tail -2 | tr '\n' ' ')" "files status "
check "stop: status idle" "$(bodies status | jq -c .data)" '{"state":"idle"}'
check "stop: nothing pending any more" "$([[ -f $tmp/orgami/acme/cache/room/sessions/c3c3c3c3.pending ]] && echo yes || echo no)" no
: >"$CURL_LOG"
run_hook "$(ev Stop "$S3")"
wait_for '"kind":"status"' || true
settle
check "stop with nothing pending: idle only" "$(count files)" 0
# Past the window, the next save posts again; staged, the backup is in it.
git -C "$SHOP" add notes.txt
echo $(($(date +%s) - 30)) >"$tmp/orgami/acme/cache/room/sessions/c3c3c3c3.files-at"
run_hook "$(edit PostToolUse "$S3" "$SHOP/src/new.ts")"
wait_for '"kind":"files"' || true
settle
check "edit after 20 s: posts" "$(count files)" 1
check "edit after 20 s: an untracked file joins the set once staged" "$(bodies files | jq -c .data.paths)" \
  '["notes.txt","src/new.ts","src/runtime.ts"]'

# --- Bash: commit, push, pull request ------------------------------------------------------------------

git -C "$SHOP" add -A
git -C "$SHOP" commit -q -m "tick moves to the runtime"
sha=$(git -C "$SHOP" rev-parse HEAD)
: >"$CURL_LOG"
run_hook "$(bash_ev "$S3" 'git add -A && git commit -m "tick moves to the runtime"')"
under "commit: detached" "$ms" 100
wait_for '"kind":"commit"' || true
settle
# The commit holds the chmod of script/run.sh too: not a path of it.
check "commit: sha, subject and paths, not the mode change" "$(bodies commit | jq -c '.data')" \
  "{\"repo\":\"shop\",\"branch\":\"main\",\"sha\":\"$sha\",\"subject\":\"tick moves to the runtime\",\"paths\":[\"notes.txt\",\"src/new.ts\",\"src/runtime.ts\"]}"
check "commit: the set after it, now empty" "$(bodies files | jq -c .data.paths)" '[]'
run_hook "$(bash_ev "$S3" 'git commit --amend --no-edit || git commit -m again')"
settle
check "commit: the same HEAD is not sent twice" "$(count commit)" 1
: >"$CURL_LOG"
run_hook "$(bash_ev "$S3" 'ls -la && echo "git commit"x')"
settle
check "a command with no commit, push or PR: no request" "$(cat "$CURL_LOG")" ""

echo 'k' >"$SHOP/k.txt"
git -C "$SHOP" add -A
git -C "$SHOP" commit -q -m "set ghp_0123456789abcdefghijklmnopqrstuvwxyz0123 in ci"
: >"$CURL_LOG"
run_hook "$(bash_ev "$S3" 'git commit -am x')"
wait_for '"kind":"files"' || true
settle
check "commit with a credential in its subject: not sent" "$(count commit)" 0
has "commit with a credential: the reason in the poster's log" "$(cat "$tmp/orgami/acme/cache/room/worker.log")" "did not pass the screen"
hasnt "commit with a credential: not in the log either" "$(cat "$tmp/orgami/acme/cache/room/worker.log")" "abcdefghij"

git -C "$SHOP" update-ref refs/remotes/origin/main HEAD
git -C "$SHOP" branch -q -u origin/main
: >"$CURL_LOG"
run_hook "$(bash_ev "$S3" 'git push origin main')"
wait_for '"kind":"push"' || true
settle
check "push: the branch and the sha the upstream holds" "$(bodies push | jq -c .data)" \
  "{\"repo\":\"shop\",\"branch\":\"main\",\"sha\":\"$(git -C "$SHOP" rev-parse HEAD)\"}"
echo 'u' >"$SHOP/u.txt"
git -C "$SHOP" add -A
git -C "$SHOP" commit -q -m "not pushed"
: >"$CURL_LOG"
run_hook "$(bash_ev "$S3" 'git push')"
settle
check "a push that did not land: not sent" "$(count push)" 0

: >"$CURL_LOG"
run_hook "$(bash_ev "$S3" 'gh pr create --draft --title "Tick" --body x' $'Creating draft pull request\nhttps://github.com/acme/shop/pull/12\n')"
wait_for '"kind":"pr"' || true
settle
check "pr: from the URL gh printed, draft from the command" "$(bodies pr | jq -c .data)" \
  '{"repo":"shop","number":12,"url":"https://github.com/acme/shop/pull/12","title":"","draft":true}'

# --- SessionEnd -------------------------------------------------------------------------------------

: >"$CURL_LOG"
run_hook "$(ev SessionEnd "$S3")"
under "end: detached" "$ms" 100
wait_for '"kind":"session.end"' || true
settle
check "end: session.end" "$(bodies session.end | jq -c '{id: .agent.id, data}')" '{"id":"alice/c3c3c3c3","data":{}}'
check "end: the session's local state gone" "$(find "$tmp/orgami/acme/cache/room/sessions" -name 'c3c3c3c3.*' | wc -l | tr -d ' ')" 0

# --- a session that works in a worktree beside the checkout it started in --------------------------------

# The hook's cwd stays the start checkout (Claude Code moves the shell back to
# it); the edits and the commits name the worktree. The lane follows them.
S4=d4d4d4d4-aaaa-bbbb-cccc-000000000004
WT=$tmp/shop-wt
git -C "$SHOP" worktree add -q -b feat/tick "$WT"
run_hook "$(edit PreToolUse "$S4" "$WT/src/runtime.ts")"
has "worktree: the gate asks there too" "$(deny)" "orgami room intent"
: >"$D/sessions/d4d4d4d4.intent"
echo 'export const tick = 3' >"$WT/src/runtime.ts"
: >"$CURL_LOG"
run_hook "$(edit PostToolUse "$S4" "$WT/src/runtime.ts")"
wait_for '"kind":"files"' || true
settle
check "worktree: the files are the worktree's, on its branch" "$(bodies files | jq -c .data)" \
  '{"repo":"shop","branch":"feat/tick","paths":["src/runtime.ts"]}'
check "worktree: the session's checkout is the worktree" "$(cat "$D/sessions/d4d4d4d4.top")" "$WT"
run_hook "$(bash_ev "$S4" 'cd .. && ls')"
check "worktree: any other command does not move it back" "$(cat "$D/sessions/d4d4d4d4.top")" "$WT"
mkdir -p "$WT/src/deep"
run_hook "$(edit PostToolUse "$S4" "$WT/src/deep/new.ts")"
echo 'x' >"$WT/src/deep/new.ts"
run_hook "$(ev Stop "$S4")"
wait_for '"kind":"status"' || true
settle
check "worktree: the turn's end sends the worktree's pending set" "$(bodies files | tail -1 | jq -c .data)" \
  '{"repo":"shop","branch":"feat/tick","paths":["src/deep/new.ts","src/runtime.ts"]}'

git -C "$WT" add -A
git -C "$WT" commit -q -m "tick three on the branch"
: >"$CURL_LOG"
run_hook "$(bash_ev "$S4" "cd $WT && git add -A && git commit -m 'tick three on the branch'")"
wait_for '"kind":"commit"' || true
settle
check "worktree: a commit after cd, on the worktree's branch" "$(bodies commit | jq -c '.data | [.branch, .sha]')" \
  "[\"feat/tick\",\"$(git -C "$WT" rev-parse HEAD)\"]"
echo 'y' >"$WT/y.txt"
git -C "$WT" add -A
git -C "$WT" commit -q -m "y"
: >"$CURL_LOG"
run_hook "$(bash_ev "$S4" "git -C '$WT' commit -am y")"
wait_for '"kind":"commit"' || true
settle
check "worktree: a commit through git -C, quoted" "$(bodies commit | jq -r .data.sha)" "$(git -C "$WT" rev-parse HEAD)"
run_hook "$(edit PreToolUse "$S4" "$tmp/scratch/notes.md")"
check "worktree: a file in no repository, still silent" "$out" ""
run_hook "$(ev SessionEnd "$S4")"
wait_for '"kind":"session.end"' || true
settle

# --- a session that started outside every checkout -------------------------------------------------

# A cron run starts in a home directory, and its shell moves into the shop
# later: the hook never placed it, so its turn's end and its end open nothing.
S5=e5e5e5e5-aaaa-bbbb-cccc-000000000005
: >"$CURL_LOG"
CWD=$tmp/empty run_hook "$(CWD=$tmp/empty ev SessionStart "$S5")"
check "outside: the start, silent" "$out|$rc" "|0"
run_hook "$(ev Stop "$S5")"
run_hook "$(ev SessionEnd "$S5")"
settle
check "outside: no idle status and no end for a lane never opened" "$(cat "$CURL_LOG")" ""
check "outside: nothing kept for it" "$(find "$D/sessions" -name 'e5e5e5e5.*' | wc -l | tr -d ' ')" 0
# One that then edits in the shop has a lane from there, and ends it.
echo 'export const tick = 5' >"$SHOP/src/runtime.ts"
run_hook "$(edit PostToolUse "$S5" "$SHOP/src/runtime.ts")"
wait_for '"kind":"files"' || true
run_hook "$(ev SessionEnd "$S5")"
wait_for '"kind":"session.end"' || true
settle
check "outside, then an edit: files, then the end" \
  "$(grep '^BODY ' "$CURL_LOG" | cut -d' ' -f2- | jq -r '[.kind, .data.repo // "-"] | join(" ")' | tr '\n' ',')" \
  "files shop,session.end -,"
git -C "$SHOP" checkout -q -- src/runtime.ts

# --- timing, with a room configured ------------------------------------------------------------------

# Best of three, so a loaded machine's one slow fork does not decide it.
for i in "${!ALL_EVENTS[@]}"; do
  best=99999
  for _ in 1 2 3; do
    run_hook "${ALL_EVENTS[$i]}"
    ((ms < best)) && best=$ms
  done
  under "timing: ${NAMES[$i]}" "$best" 100
done
settle

# --- the token ---------------------------------------------------------------------------------------

hasnt "the token in no curl argument, ever" "$(grep '^ARGV ' "$CURL_LOG" || true)" "$TOKEN"
has "the token on curl's stdin" "$(grep '^CFG ' "$CURL_LOG" | head -1)" "Authorization: Bearer $TOKEN"
hasnt "the token in no log or cache file" "$(cat "$tmp/orgami/acme/cache/room/"*.json "$tmp/orgami/acme/cache/room/worker.log" 2>/dev/null || true)" "$TOKEN"
check "no stray input files" "$(find "$tmp/orgami/acme/cache/room" -name '.in.*' | wc -l | tr -d ' ')" 0

# --- plugin.json --------------------------------------------------------------------------------------

check "plugin.json: the room hook on every event it handles" \
  "$(jq -c '[.hooks | to_entries[] | .key as $k | .value[] | select(any(.hooks[]; .command | contains("room-hook.sh"))) | {($k): (.matcher // "")}] | add' .claude-plugin/plugin.json)" \
  '{"SessionStart":"","SessionEnd":"","PreToolUse":"Edit|Write|MultiEdit|NotebookEdit|Bash","PostToolUse":"Edit|Write|MultiEdit|NotebookEdit|Bash","Stop":""}'

exit "$fail"
