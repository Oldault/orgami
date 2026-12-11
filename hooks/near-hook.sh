#!/usr/bin/env bash
# PreToolUse: before a commit, a push, a new pull request or an edit, say so if
# another session's open work touches the same files, the base trunk is red, or
# messages left for me with `orgami say` are unread (a count, never the words).
# A reminder, never a gate: it adds context and always lets the tool run, and
# whatever goes wrong here it exits 0 and says nothing.

# claude sets this under --safe-mode. A second guard, beside the flags
# model_call passes, against a model call orgami makes re-entering orgami.
[ "${CLAUDE_CODE_SAFE_MODE:-}" = 1 ] && exit 0

# Before anything else, and in bash 3.2 syntax: plugin.json runs this as
# `bash <file>`, which on macOS can be /bin/bash 3.2, and orgami needs 4.4.
# Find a newer bash and run under it, with its directory first on PATH so the
# `orgami` this calls (`#!/usr/bin/env bash`) gets it too. With none, say
# nothing: an error here would land in the agent's session.
if [ "${BASH_VERSINFO[0]:-0}" -lt 4 ] ||
  { [ "${BASH_VERSINFO[0]}" -eq 4 ] && [ "${BASH_VERSINFO[1]}" -lt 4 ]; }; then
  [ -z "${ORGAMI_HOOK_REEXEC:-}" ] || exit 0
  for b in /opt/homebrew/bin/bash /usr/local/bin/bash /home/linuxbrew/.linuxbrew/bin/bash \
    "$(command -v bash 2>/dev/null)"; do
    [ -x "$b" ] || continue
    "$b" -c '[ "${BASH_VERSINFO[0]}" -gt 4 ] || { [ "${BASH_VERSINFO[0]}" -eq 4 ] && [ "${BASH_VERSINFO[1]}" -ge 4 ]; }' 2>/dev/null || continue
    # Meant to end the loop: the first bash new enough replaces this one, and
    # the candidate was just run, so the exec does not fail.
    # shellcheck disable=SC2093
    PATH="$(dirname "$b"):$PATH" ORGAMI_HOOK_REEXEC=1 exec "$b" "$0" "$@"
  done
  exit 0
fi

set -uo pipefail

input=$(cat 2>/dev/null) || exit 0
[[ -n $input ]] || exit 0
command -v jq >/dev/null 2>&1 || exit 0

# The CLI on PATH, else where install.sh links it, else the plugin's own copy.
ORGAMI=$(command -v orgami 2>/dev/null)
[[ -z $ORGAMI && -x $HOME/.local/bin/orgami ]] && ORGAMI="$HOME/.local/bin/orgami"
if [[ -z $ORGAMI && -n ${CLAUDE_PLUGIN_ROOT:-} && -x $CLAUDE_PLUGIN_ROOT/bin/orgami ]]; then
  ORGAMI="$CLAUDE_PLUGIN_ROOT/bin/orgami"
fi
[[ -n $ORGAMI ]] || exit 0

now=${ORGAMI_NOW_EPOCH:-}
[[ $now =~ ^[0-9]+$ ]] || now=$(date +%s)
# Fifteen minutes: long enough that an agent editing one file ten times hears
# about its neighbour once, short enough that it hears again on its next pass.
quiet=900
state=${XDG_STATE_HOME:-$HOME/.local/state}/orgami/near
# The markers are per session: the state directory is shared by every session
# on the machine, and a second agent working beside the first has heard none
# of what the first was told.
session=$(jq -r '.session_id // empty | strings' <<<"$input" 2>/dev/null) || session=""

# What to ask near, one NUL-separated pair per call: the mode (staged, all or
# a file path) and the directory to ask it in.
#
# A Bash command is read the way the shell would split it, well enough for the
# commands agents write: parts separated by &&, ||, ;, | and newlines, quotes
# kept whole, so `git commit -m "a && b"` is one part. `cd <dir>` moves the
# directory the next parts run in; `git [-C dir] [-c k=v] commit` asks about
# the index; `git push` and `gh pr create` ask about the whole branch.
#
# This runs before the command does, so the index is the one before it. A
# commit asks about everything instead when what it records is not staged yet:
# `commit -a`, a commit with pathspecs, and a commit after a `git add`, `rm`
# or `mv` in the same command, which is how agents usually commit. Everything
# is the branch, the working tree and untracked files, so it covers them.
plan=$(mktemp 2>/dev/null) || exit 0
out=$(mktemp 2>/dev/null) || { rm -f "$plan"; exit 0; }
trap 'rm -f "$plan" "$out"' EXIT
jq -j --arg home "${HOME:-}" '
  def endword: if .w != null then .words += [.w] | .w = null else . end;
  def endpart: endword | if (.words | length) > 0 then .parts += [.words] | .words = [] else . end;
  def split_command:
    reduce (explode[] | [.] | implode) as $c ({parts: [], words: [], w: null, q: null, esc: false};
      if .esc then .w = ((.w // "") + (if $c == "\n" then "" else $c end)) | .esc = false
      elif .q == "'"'"'" then (if $c == "'"'"'" then .q = null else .w += $c end)
      elif .q == "\"" then (if $c == "\"" then .q = null elif $c == "\\" then .esc = true else .w += $c end)
      elif $c == "\\" then .esc = true | .w = (.w // "")
      elif $c == "'"'"'" or $c == "\"" then .q = $c | .w = (.w // "")
      elif $c == " " or $c == "\t" then endword
      elif $c == "&" or $c == "|" or $c == ";" or $c == "\n" or $c == "(" or $c == ")" then endpart
      else .w = ((.w // "") + $c) end)
    | endpart | .parts;
  def resolve($d):
    if $d == "~" then $home
    elif ($d | startswith("~/")) then $home + $d[1:]
    elif ($d | startswith("/")) then $d
    else . + "/" + $d end;
  # Leading VAR=value words and the wrappers that only run what follows.
  def bare:
    until(length == 0 or ((.[0] | test("^[A-Za-z_][A-Za-z0-9_]*=") or . == "env" or . == "command" or . == "time" or . == "nohup") | not);
      .[1:]);
  # git global options before the subcommand: {d: the directory -C names, a:
  # the subcommand and its arguments}. -c and the long options with a separate
  # value take the next word with them.
  def git_globals($dir):
    {d: $dir, a: .[1:]}
    | until((.a | length) == 0 or (.a[0] | startswith("-") | not);
        if .a[0] == "-C" and (.a | length) > 1 then .a[1] as $x | .d |= resolve($x) | .a = .a[2:]
        elif (.a[0] == "-c" or .a[0] == "--git-dir" or .a[0] == "--work-tree" or .a[0] == "--namespace") then .a = .a[2:]
        else .a = .a[1:] end);
  # commit -a, --all, or a short cluster with an a before any letter that
  # takes the rest as its value (-am "x" is -a; -ma is the message "a").
  def commits_all:
    any(.[]; . == "--all" or (test("^-[A-Za-z]+$") and (.[1:] | sub("[mFcCtuS].*$"; "") | contains("a"))));
  # commit arguments that name paths: a word that is no option and no
  # value of an option, anything after --, or --pathspec-from-file. A short
  # cluster ending in m, F, c, C or t takes the next word as its value.
  def commit_paths:
    reduce .[] as $x ({skip: false, paths: false, dd: false};
      if .paths then .
      elif .dd then .paths = true
      elif .skip then .skip = false
      elif $x == "--" then .dd = true
      elif ($x | startswith("--pathspec-from-file")) then .paths = true
      elif ($x | startswith("--")) then
        (if ($x | contains("=")) then .
         elif any(("--message", "--file", "--reuse-message", "--reedit-message", "--author", "--date",
                   "--template", "--cleanup", "--trailer", "--fixup", "--squash"); . == $x) then .skip = true
         else . end)
      elif ($x | startswith("-")) and ($x | length) > 1 then
        (if ($x[1:] | sub("^[^mFcCtuS]*"; "") | test("^[mFcCt]$")) then .skip = true else . end)
      else .paths = true end)
    | .paths;
  if .tool_name == "Bash" then
    (.cwd // empty | strings) as $cwd
    | (.tool_input.command // empty | strings | split_command)
    | reduce .[] as $p ({dir: $cwd, out: [], added: false};
        ($p | bare) as $w
        | if ($w | length) == 0 then .
          elif $w[0] == "cd" then
            (if ($w | length) == 1 then .dir = $home
             elif $w[1] == "-" then .
             else .dir = (.dir | resolve($w[1])) end)
          elif $w[0] == "git" then
            .dir as $d
            | ($w | git_globals($d)) as $g
            | if ($g.a | length) == 0 then .
              elif any(("add", "stage", "rm", "mv"); . == $g.a[0]) then .added = true
              elif $g.a[0] == "commit" then
                .out += [{mode: (if .added or ($g.a[1:] | commits_all or commit_paths) then "all" else "staged" end), dir: $g.d}]
              elif $g.a[0] == "push" then .out += [{mode: "all", dir: $g.d}]
              else . end
          elif $w[0] == "gh" and ($w[1:3] == ["pr", "create"]) then .out += [{mode: "all", dir: .dir}]
          else . end)
    | .out
    # One call per directory: asking about the whole branch covers the index.
    | group_by(.dir) | map(if any(.[]; .mode == "all") then {mode: "all", dir: .[0].dir} else .[0] end)
    | .[] | "\(.mode)\u0000\(.dir)\u0000"
  elif (.tool_name // "" | test("Edit|Write")) then
    (.tool_input.file_path // .tool_input.notebook_path // empty | strings | select(. != "")) as $f
    | (if ($f | startswith("/")) then $f else ((.cwd // empty | strings) + "/" + $f) end)
    | "\(.)\u0000\(.)\u0000"
  else empty end' <<<"$input" >"$plan" 2>/dev/null || exit 0
[[ -s $plan ]] || exit 0

(umask 077 && mkdir -p "$state") 2>/dev/null || exit 0
# Markers older than an hour are past any window they guard.
find "$state" -type f -mmin +60 -delete 2>/dev/null || true

# recent <key> — true when <key> was marked within the window; marks it if not.
recent() {
  local f=$state/$1 at
  at=$(cat "$f" 2>/dev/null || true)
  if [[ $at =~ ^[0-9]+$ ]] && ((now >= at && now - at < quiet)); then
    return 0
  fi
  printf '%s\n' "$now" >"$f" 2>/dev/null || true
  return 1
}
key() { printf '%s' "$1" | git hash-object --stdin 2>/dev/null; }

# bounded <secs> <out> <dir> <command...> — the command in <dir>, its stdout to
# <out>, killed at the deadline. macOS has no timeout(1), so without one a
# watchdog does the killing, and its sleep is killed with it.
bounded() {
  local secs=$1 out=$2 dir=$3 pid wd
  shift 3
  if command -v timeout >/dev/null 2>&1; then
    (cd "$dir" && timeout "$secs" "$@") >"$out" 2>/dev/null
    return 0
  fi
  (cd "$dir" && exec "$@") >"$out" 2>/dev/null &
  pid=$!
  (
    sleep "$secs" &
    s=$!
    trap 'kill "$s" 2>/dev/null; exit 0' TERM
    wait "$s" && kill "$pid"
  ) >/dev/null 2>&1 &
  wd=$!
  wait "$pid" 2>/dev/null || true
  kill "$wd" 2>/dev/null || true
  wait "$wd" 2>/dev/null || true
}

# budget_left — what is left of the two seconds all the calls share, inside
# the three plugin.json allows, as seconds a timeout or sleep takes; fails when
# there is none. SECONDS counts whole seconds, so a call that began at 0.9 s
# reads as 1 s late and the total could reach 3 s: bash 5 has EPOCHREALTIME,
# which is read to the millisecond. Older bash falls back to a budget of one
# second less, since whole seconds understate the time spent by under one.
if [[ -n ${EPOCHREALTIME-} ]]; then
  start_us=${EPOCHREALTIME/[.,]/}
else
  start_us=""
fi
start=$SECONDS
budget_left() {
  local ms now_us
  if [[ -n $start_us ]]; then
    now_us=${EPOCHREALTIME/[.,]/}
    ms=$(((2000000 - (now_us - start_us)) / 1000))
    ((ms >= 50)) || return 1
    printf '%d.%03d' $((ms / 1000)) $((ms % 1000))
  else
    ms=$((1 - (SECONDS - start)))
    ((ms > 0)) || return 1
    printf '%d' "$ms"
  fi
}

said=""
while IFS= read -r -d '' mode && IFS= read -r -d '' dir; do
  left=$(budget_left) || break
  args=(near --hook --alert)
  case $mode in
    staged) args+=(--staged) ;;
    all) ;;
    *)
      k=$(key "file:$session:$mode") || continue
      [[ -n $k ]] || continue
      recent "file-$k" && continue
      args+=(--file "$mode")
      # A Write creating a file names a directory that may not exist yet.
      dir=$(dirname "$mode")
      while [[ ! -d $dir && $dir != / ]]; do dir=$(dirname "$dir"); done
      ;;
  esac
  [[ -d $dir ]] || continue
  bounded "$left" "$out" "$dir" "$ORGAMI" "${args[@]}"
  while IFS= read -r line; do
    [[ -n $line ]] || continue
    grep -qxF -- "$line" <<<"$said" && continue
    said+="${said:+$'\n'}$line"
  done <"$out"
done <"$plan"
[[ -n $said ]] || exit 0

# The same words again within the window tell the agent nothing new. The
# reading's age is left out of the comparison: it changes every minute, and
# "3 min old" then "5 min old" is still the same news.
# A message's age is left out for the same reason: "2 min ago" then "3 min ago"
# is the same unread message.
same=$(sed -E -e 's/reading ([0-9]+ (min|h|d) old|under a minute old|of unknown age)/reading/g' \
  -e 's/ ([0-9]+ (min|h|d) ago|just now|at an unknown time)(,| \+|$| —)/\3/g' <<<"$said" 2>/dev/null) || same=$said
k=$(key "said:$session:$same") || exit 0
[[ -n $k ]] || exit 0
recent "said-$k" && exit 0

jq -n --arg c "$said" '{hookSpecificOutput: {hookEventName: "PreToolUse", additionalContext: $c}}' 2>/dev/null
exit 0
