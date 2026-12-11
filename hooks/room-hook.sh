#!/usr/bin/env bash
# Every Claude Code event the room hears about (docs/room.md): the session
# starting and ending, files changed, commits, pushes and pull requests, the
# turn ending, and, before an edit, a collision thread with something unread
# that lists the file. One script for all of them, told apart by the event
# name in its input.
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
IFS=$'\x1f' read -r event session cwd tool file kinds < <(jq -r '
  def kinds:
    (.tool_input.command // "" | strings) as $c
    | [ (if $c | test("(^|[;&|(\\s])git(\\s+-[Cc]\\s+\\S+)*\\s+commit(\\s|$)") then "commit" else empty end),
        (if $c | test("(^|[;&|(\\s])git(\\s+-[Cc]\\s+\\S+)*\\s+push(\\s|$)") then "push" else empty end),
        (if $c | test("(^|[;&|(\\s])gh\\s+pr\\s+create(\\s|$)") then "pr" else empty end) ]
    | join(" ");
  [(.hook_event_name // ""), (.session_id // ""), (.cwd // ""), (.tool_name // ""),
   (.tool_input.file_path // .tool_input.notebook_path // ""),
   (if .tool_name == "Bash" then kinds else "" end)]
  | map(tostring | gsub("[\n\u001f]"; " ")) | join("\u001f")' <<<"$input" 2>/dev/null) || exit 0

sid=$(room_sid "$session") || exit 0
[[ -n $cwd && -d $cwd ]] || cwd=${CLAUDE_PROJECT_DIR:-}
[[ -n $cwd && -d $cwd ]] || exit 0
slug=$(room_slug "$cwd") || exit 0
pick=$(room_pick "${slug%%/*}") || exit 0
company=${pick%%$'\t'*}
url=${pick#*$'\t'}
d=$home/$company
cache=$(room_cache "$d") || exit 0
top=$(git -C "$cwd" rev-parse --show-toplevel 2>/dev/null) || exit 0

# Which checkout each session works in, by when it was last heard from: how a
# command an agent runs without a session id in its environment finds its own.
printf '%s\n' "$top" >"$cache/sessions/$sid.top" 2>/dev/null || true

ORGAMI=$here/bin/orgami
[[ -x $ORGAMI ]] || exit 0
wlog=$cache/worker.log
# The poster's log is for whoever debugs it, not a record: kept small.
[[ $(wc -c <"$wlog" 2>/dev/null || echo 0) -lt 200000 ]] || : >"$wlog"

# spawn <worker event> [kinds] — the input to a 600 file, the poster detached.
spawn() {
  local f
  f=$(umask 077 && mktemp "$cache/.in.XXXXXX") || return 0
  printf '%s' "$input" >"$f"
  room_detach "$wlog" env ORGAMI_COMPANY="$company" "$ORGAMI" room _hook "$1" "$f" "${2:-}"
}

now=${EPOCHSECONDS:-$(date +%s)}

case $event in
  SessionStart)
    spawn SessionStart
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
    line=$(jq -nr -L "$here/lib" --arg u "$url" --argjson s "$state" --argjson i "$inbox" --argjson seen "$seen" '
      include "room";
      ($s | if type == "object" then room_threads_of_state else {} end) as $t0
      | ($i | if type == "object" then (.events // []) | room_fold_threads($t0) else $t0 end) as $th
      | room_start_line($u; $s; $i; $seen; $th)' 2>/dev/null) || exit 0
    [[ -n $line ]] || exit 0
    jq -n --arg c "$line" '{hookSpecificOutput: {hookEventName: "SessionStart", additionalContext: $c}}'
    ;;

  PostToolUse)
    case $tool in
      Edit | Write | MultiEdit | NotebookEdit)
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
    case $tool in Edit | Write | MultiEdit | NotebookEdit) ;; *) exit 0 ;; esac
    [[ -n $file ]] || exit 0
    [[ $file == /* ]] || file=$cwd/$file
    [[ $file == "$top"/* ]] || exit 0
    rel=${file#"$top"/}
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
