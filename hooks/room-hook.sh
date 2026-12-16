#!/usr/bin/env bash
# Every Claude Code event the room hears about (docs/room.md): the session
# starting and ending, files changed, commits, pushes and pull requests, the
# turn ending, and, before an edit, a collision thread with something unread
# that lists the file. One script for all of them, told apart by the event
# name in its input.
#
# It also holds the one refusal: before this session's first edit, commit,
# push or pull request, it denies the call until the session has said what it
# is doing (`orgami room intent`). That gate fails open on anything it is not
# sure of: a subagent, a room that did not answer or refused this machine,
# ORGAMI_ROOM_GATE=0, or an error of its own.
#
# What it must never do is make a session wait. With no room configured or no
# token stored it leaves before reading anything but a glob. Every post runs
# detached, through `orgami room _hook`, and the only network read here is the
# session start's, bounded to 1.5 s; the edit reminder reads a local cache
# that the detached poster keeps. Whatever goes wrong, it exits 0 and says
# nothing.

# claude sets this under --safe-mode. A second guard, beside the flags
# model_call passes, against a model call orgami makes re-entering orgami.
[ "${CLAUDE_CODE_SAFE_MODE:-}" = 1 ] && exit 0

# Before anything else, and in bash 3.2 syntax: plugin.json runs this as
# `bash <file>`, which on macOS can be /bin/bash 3.2, and orgami needs 4.4.
# Find a newer bash and run under it. With none, say nothing.
if [ "${BASH_VERSINFO[0]:-0}" -lt 4 ] ||
  { [ "${BASH_VERSINFO[0]}" -eq 4 ] && [ "${BASH_VERSINFO[1]}" -lt 4 ]; }; then
  [ -z "${ORGAMI_HOOK_REEXEC:-}" ] || exit 0
  for b in /opt/homebrew/bin/bash /usr/local/bin/bash /home/linuxbrew/.linuxbrew/bin/bash \
    "$(command -v bash 2>/dev/null)"; do
    [ -x "$b" ] || continue
    "$b" -c '[ "${BASH_VERSINFO[0]}" -gt 4 ] || { [ "${BASH_VERSINFO[0]}" -eq 4 ] && [ "${BASH_VERSINFO[1]}" -ge 4 ]; }' 2>/dev/null || continue
    # Meant to end the loop: the first bash new enough replaces this one.
    # shellcheck disable=SC2093
    PATH="$(dirname "$b"):$PATH" ORGAMI_HOOK_REEXEC=1 exec "$b" "$0" "$@"
  done
  exit 0
fi

set -uo pipefail

# The tree this hook came with. Its lib and its CLI are used together: an
# older `orgami` on PATH would not know `room _hook`.
here=$(cd "$(dirname "${BASH_SOURCE[0]}")/.." 2>/dev/null && pwd) || exit 0
# room.sh finds lib/secrets.sh through ROOT, as it does under bin/orgami.
# shellcheck disable=SC2034
ROOT=$here
# shellcheck source=../lib/room.sh
source "$here/lib/room.sh" 2>/dev/null || exit 0

# The cheapest possible "is there a room at all": a stored token under any
# company, or the development stand-in. Nothing else is read before this.
home=$(room_home)
creds=("$home"/*/room-token)
[[ -e ${creds[0]} || -n ${ORGAMI_ROOM_DEV_LOGIN:-} ]] || { cat >/dev/null 2>&1; exit 0; }

input=$(cat 2>/dev/null) || exit 0
[[ -n $input ]] || exit 0
command -v jq >/dev/null 2>&1 || exit 0

# Fields apart by the unit separator, not a tab: a tab is whitespace to read,
# and two in a row (an empty field) would collapse into one.
IFS=$'\x1f' read -r event session cwd tool file kinds subagent command < <(jq -r '
  def kinds:
    (.tool_input.command // "" | strings) as $c
    | [ (if $c | test("(^|[;&|(\\s])git(\\s+-[Cc]\\s+\\S+)*\\s+commit(\\s|$)") then "commit" else empty end),
        (if $c | test("(^|[;&|(\\s])git(\\s+-[Cc]\\s+\\S+)*\\s+push(\\s|$)") then "push" else empty end),
        (if $c | test("(^|[;&|(\\s])gh\\s+pr\\s+create(\\s|$)") then "pr" else empty end) ]
    | join(" ");
  [(.hook_event_name // ""), (.session_id // ""), (.cwd // ""), (.tool_name // ""),
   (.tool_input.file_path // .tool_input.notebook_path // ""),
   (if .tool_name == "Bash" then kinds else "" end),
   (.agent_id // ""),
   (if .tool_name == "Bash" then (.tool_input.command // "" | strings) else "" end)]
  | map(tostring | gsub("[\n\u001f]"; " ")) | join("\u001f")' <<<"$input" 2>/dev/null) || exit 0

# Of a shell command, only a commit, a push or a pull request is the room's
# business, and this runs before and after every command the session starts.
# Any other says nothing about where the session works either: a `cd` back to
# the start checkout must not move the session's record of it.
[[ $tool == Bash && -z $kinds ]] && exit 0

sid=$(room_sid "$session") || exit 0
[[ -n $cwd && -d $cwd ]] || cwd=${CLAUDE_PROJECT_DIR:-}
[[ -n $cwd && -d $cwd ]] || exit 0
# The checkout this call works in, which is not always the one the session
# started in (room_work_dir): an edit and a commit, push or pull request name
# theirs. A file in no repository is nothing the room tracks.
work="" prefix=""
case $tool in
  Edit | Write | MultiEdit | NotebookEdit) [[ -z $file ]] || work=$(room_work_dir "$cwd" "$file" "") ;;
  Bash) [[ -z $kinds ]] || work=$(room_work_dir "$cwd" "" "$command") ;;
esac
{ read -r top && read -r prefix; } < <(git -C "${work:-$cwd}" rev-parse --show-toplevel --show-prefix 2>/dev/null) || exit 0
[[ -n $top ]] || exit 0
# An edited file relative to the root of its checkout, through git's own
# prefix, so a symlinked path still matches what threads list.
rel=""
if [[ -n $work ]] && [[ $tool != Bash ]]; then
  [[ $file == /* ]] || file=$cwd/$file
  rel=$prefix${file#"$work"/}
fi
slug=$(room_slug "$top") || exit 0
pick=$(room_pick "${slug%%/*}") || exit 0
company=${pick%%$'\t'*}
url=${pick#*$'\t'}
d=$home/$company
cache=$(room_cache "$d") || exit 0

# Which checkout each session works in, by when it was last heard from. A call
# that names none (the turn's end, the session's end, any other command) is
# about the one the session last worked in, not the one it started in: that
# is where the pending files are. A new session starts over, and a commit or
# push with no `cd` or `-C` ran in the shell's own directory, the hook's cwd.
if [[ -z $work && $tool != Bash && $event != SessionStart ]]; then
  saved=$(cat "$cache/sessions/$sid.top" 2>/dev/null) || saved=""
  [[ -n $saved && -d $saved ]] && top=$saved
fi
# The turn's end and the session's end only close what something else
# opened. A session the hook never placed in a checkout of the organization
# (a cron run started in a home directory whose shell later moved into one)
# has no lane: its idle status or its end would open one that names no
# repository and lists nothing.
if [[ $event == Stop || $event == SessionEnd ]] && [[ ! -e $cache/sessions/$sid.top ]]; then
  exit 0
fi
printf '%s\n' "$top" >"$cache/sessions/$sid.top" 2>/dev/null || true

ORGAMI=$here/bin/orgami
[[ -x $ORGAMI ]] || exit 0
wlog=$cache/worker.log
# The poster's log is for whoever debugs it, not a record: kept small.
[[ ! -f $wlog || $(wc -c <"$wlog") -lt 200000 ]] || : >"$wlog"

# spawn <worker event> [kinds] — the input to a 600 file, the poster detached.
spawn() {
  local f
  f=$(umask 077 && mktemp "$cache/.in.XXXXXX") || return 0
  printf '%s' "$input" >"$f"
  room_detach "$wlog" env ORGAMI_COMPANY="$company" "$ORGAMI" room _hook "$1" "$f" "${2:-}" "$top"
}

now=${EPOCHSECONDS:-$(date +%s)}

# declare_first — status 0 when this call must wait for the session to say
# what it is doing. Getting here already means a room, a credential for it,
# and a checkout of its organization; each test below is a reason to let the
# call through instead, because a session stopped by a gate it cannot satisfy
# is worse than one that edits undeclared.
declare_first() {
  local issued
  [[ ${ORGAMI_ROOM_GATE:-1} != 0 ]] || return 1
  # A subagent shares its session's id: the session declares for it.
  [[ -z $subagent ]] || return 1
  [[ ! -e $cache/sessions/$sid.intent ]] || return 1
  # The room did not take the last request (no answer, a 5xx, a refused
  # token): `orgami room intent` would fail the same way.
  [[ ! -e $cache/down ]] || return 1
  # A token issued by another room is never sent to this one, so no intent
  # could reach it (room_auth_cfg). The development stand-in needs no token.
  if [[ -z ${ORGAMI_ROOM_DEV_LOGIN:-} ]] || ! room_url_local "$url"; then
    issued=$(jq -r '.url // empty | strings' "$d/room.json" 2>/dev/null) || return 1
    [[ -n $issued && ${issued%/} == "${url%/}" ]] || return 1
  fi
  return 0
}

case $event in
  SessionStart)
    spawn SessionStart
    # The whole board (`orgami room board`), when the last full post is older
    # than ROOM_BOARD_EVERY: it catches up what a scan, a reading or a note did
    # not get to the room. Stamped before the post, so sessions that start
    # together send it once, and detached like every other post.
    b=$(cat "$cache/board-at" 2>/dev/null) || b=0
    [[ $b =~ ^[0-9]+$ ]] || b=0
    if ((now - b >= ROOM_BOARD_EVERY)); then
      printf '%s\n' "$now" >"$cache/board-at" 2>/dev/null || true
      room_detach "$wlog" env ORGAMI_COMPANY="$company" "$ORGAMI" room board all --quiet
    fi
    # The one line for the session's context: the room, how many lanes are
    # live, and what is unread for this session (counts and thread subjects,
    # never a word of a message). Both reads at once, each cut at 1.5 s.
    login=$(jq -r '.login // empty | strings' "$d/room.json" 2>/dev/null) || login=""
    [[ -n $login ]] || login=${ORGAMI_ROOM_DEV_LOGIN:-}
    agent=$login/$sid
    seen=$(jq -r --arg a "$agent" '.[$a] // 0 | numbers | floor' "$cache/seen.json" 2>/dev/null) || seen=0
    [[ $seen =~ ^[0-9]+$ ]] || seen=0
    so=$(mktemp) io=$(mktemp)
    trap 'rm -f "$so" "$io" "$so.code" "$io.code"' EXIT
    room_curl "$d" "$url" GET /api/state 1.5 "$so" >"$so.code" 2>/dev/null &
    sp=$!
    if [[ -n $login ]]; then
      enc=$(jq -rn --arg v "$agent" '$v | @uri')
      room_curl "$d" "$url" GET "/api/inbox?agent=$enc&after=$seen" 1.5 "$io" >"$io.code" 2>/dev/null &
      ip=$!
      wait "$ip" 2>/dev/null || true
    fi
    wait "$sp" 2>/dev/null || true
    state=null inbox=null
    [[ $(cat "$so.code" 2>/dev/null) == 2?? ]] && jq -e 'type == "object"' "$so" >/dev/null 2>&1 && state=$(cat "$so")
    [[ $(cat "$io.code" 2>/dev/null) == 2?? ]] && jq -e 'type == "object"' "$io" >/dev/null 2>&1 && inbox=$(cat "$io")
    declared=false
    [[ -e $cache/sessions/$sid.intent ]] && declared=true
    line=$(jq -nr -L "$here/lib" --arg u "$url" --argjson s "$state" --argjson i "$inbox" --argjson seen "$seen" \
      --argjson declared "$declared" '
      include "room";
      ($s | if type == "object" then room_threads_of_state else {} end) as $t0
      | ($i | if type == "object" then (.events // []) | room_fold_threads($t0) else $t0 end) as $th
      | room_start_line($u; $s; $i; $seen; $th) + " " + room_start_hint($declared)' 2>/dev/null) || exit 0
    [[ -n $line ]] || exit 0
    jq -n --arg c "$line" '{hookSpecificOutput: {hookEventName: "SessionStart", additionalContext: $c}}'
    ;;

  PostToolUse)
    case $tool in
      Edit | Write | MultiEdit | NotebookEdit)
        # The files this session wrote, which are the only untracked files
        # its set lists (room_files). Kept on every save, the debounced ones
        # included.
        if [[ -n $rel ]]; then
          w=$cache/sessions/$sid.wrote
          grep -qxF -- "$top"$'\t'"$rel" "$w" 2>/dev/null || printf '%s\t%s\n' "$top" "$rel" >>"$w" 2>/dev/null || true
        fi
        # At most one `files` post per session per ROOM_DEBOUNCE seconds. A
        # save inside the window leaves a flag the next post, the turn's end
        # (Stop) or the session's end sends, so the last set is never lost.
        at=$(cat "$cache/sessions/$sid.files-at" 2>/dev/null) || at=0
        [[ $at =~ ^[0-9]+$ ]] || at=0
        if ((now - at < ROOM_DEBOUNCE)); then
          : >"$cache/sessions/$sid.pending"
          exit 0
        fi
        printf '%s\n' "$now" >"$cache/sessions/$sid.files-at"
        spawn files
        ;;
      Bash)
        [[ -n $kinds ]] && spawn bash "$kinds"
        ;;
    esac
    ;;

  Stop | SessionEnd)
    spawn "$event"
    ;;

  PreToolUse)
    case $tool in
      Edit | Write | MultiEdit | NotebookEdit)
        # A file in no checkout of the organization (a scratch file, the
        # agent's own memory) left above: nothing to declare.
        [[ -n $work ]] || exit 0
        ;;
      Bash) ;;
      *) exit 0 ;;
    esac
    if declare_first; then
      reason='orgami room: say what this session is doing before it changes anything. Run: orgami room intent "<one line: what this session is doing>", then retry. Also start `orgami room watch` in the background (Bash, run_in_background) so a message from another session wakes you. If the intent cannot reach the room, retry anyway: the call goes through.'
      jq -n --arg r "$reason" '{hookSpecificOutput: {hookEventName: "PreToolUse", permissionDecision: "deny", permissionDecisionReason: $r}}'
      exit 0
    fi
    [[ $tool != Bash ]] || exit 0
    [[ -f $cache/inbox-$sid.json ]] || exit 0
    seen=$(cat "$cache/seen.json" 2>/dev/null) || seen=""
    jq -e 'type == "object"' <<<"$seen" >/dev/null 2>&1 || seen='{}'
    hits=$(jq -r -L "$here/lib" --arg rel "$rel" --arg repo "${slug#*/}" --argjson seenmap "$seen" '
      include "room";
      (.agent // "") as $me
      | ($seenmap | if type == "object" then (.[$me] // 0) else 0 end) as $seen
      | room_hits($rel; $repo; $seen; $me)[] | [.thread, .other] | @tsv' "$cache/inbox-$sid.json" 2>/dev/null) || exit 0
    [[ -n $hits ]] || exit 0
    said=""
    while IFS=$'\t' read -r thread other; do
      [[ $thread =~ ^[A-Za-z0-9_.:-]{1,64}$ ]] || continue
      # Once per thread per ten minutes: the reminder is that something is
      # waiting, and repeating it on every edit makes it noise.
      mark=$cache/hints/$sid.$thread
      m=$(cat "$mark" 2>/dev/null) || m=0
      [[ $m =~ ^[0-9]+$ ]] && ((now - m < 600)) && continue
      printf '%s\n' "$now" >"$mark" 2>/dev/null || true
      other=$(tr -cd 'A-Za-z0-9/_-' <<<"$other")
      said+="${said:+$'\n'}orgami room: thread $thread with ${other:-another session} lists $rel and has unread items — \`orgami room inbox\` shows them."
    done <<<"$hits"
    [[ -n $said ]] || exit 0
    jq -n --arg c "$said" '{hookSpecificOutput: {hookEventName: "PreToolUse", additionalContext: $c}}'
    ;;
esac
exit 0
