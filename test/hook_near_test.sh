#!/usr/bin/env bash
# hooks/near-hook.sh, the PreToolUse reminder. What this pins:
#   - which tool calls ask `orgami near`, in which directory and with which
#     flags: a commit asks about the index, or about everything when what it
#     records is not staged yet (`commit -a`, pathspecs, a `git add` earlier in
#     the same command); a push and `gh pr create` about the branch, an edit
#     about its one file;
#   - a command is split the way the shell splits it: `cd` moves the
#     directory, `git -C` names one, a quoted `&&` is not a separator, and a
#     command with no commit, push or PR in it asks nothing;
#   - the answer is additionalContext and never a permission decision;
#   - an edited file is asked about at most once per 15 minutes, and the same
#     words, whatever the reading's age, at most once per 15 minutes, both per
#     session;
#   - garbage on stdin, safe mode and a hung CLI all end in silence, in time.
#
# The `orgami` on PATH is a stub that logs its directory and arguments and
# answers with whatever $CANNED holds. No organization, no network.
set -euo pipefail

cd "$(dirname "${BASH_SOURCE[0]}")/.."
root=$PWD
hook=$root/hooks/near-hook.sh

tmp=$(mktemp -d)
trap 'rm -rf "$tmp"' EXIT
tmp=$(cd "$tmp" && pwd -P)

fail=0
check() {
  if [[ $2 == "$3" ]]; then echo "ok   $1"; else
    echo "FAIL $1: expected '$3', got '$2'" >&2
    fail=1
  fi
}

mkdir -p "$tmp/home" "$tmp/state" "$tmp/bin" "$tmp/repo/sub" "$tmp/wt"
LOG=$tmp/orgami.log
cat >"$tmp/bin/orgami" <<'STUB'
#!/usr/bin/env bash
printf '%s|%s\n' "$(pwd -P)" "$*" >>"$LOG"
[[ ${SLOW:-} == 1 ]] && exec sleep 10
# SLOW=2: the first call takes 1.6 s and answers, every later one hangs.
if [[ ${SLOW:-} == 2 ]]; then
  if [[ $(wc -l <"$LOG") -le 1 ]]; then sleep 1.6; else exec sleep 10; fi
fi
[[ -n ${CANNED:-} ]] && printf '%s\n' "$CANNED"
exit 0
STUB
chmod +x "$tmp/bin/orgami"

epoch=1796817600
# run <json> — the hook under a bare environment, as Claude Code starts it:
# out, rc, and calls (the stub's log for this run).
run() {
  : >"$LOG"
  rc=0
  out=$(env -i HOME="$tmp/home" PATH="${RUN_PATH:-$tmp/bin:/usr/bin:/bin}" XDG_STATE_HOME="$tmp/state" \
    ORGAMI_NOW_EPOCH="$epoch" LOG="$LOG" CANNED="${CANNED-}" SLOW="${SLOW:-}" \
    ${SAFE:+CLAUDE_CODE_SAFE_MODE=1} bash "$hook" <<<"$1") || rc=$?
  calls=$(cat "$LOG")
}
fresh() { rm -rf "$tmp/state/orgami"; }
bash_call() { jq -nc --arg c "$1" --arg d "${2:-$tmp/repo}" --arg s "${SESSION:-s1}" '{hook_event_name: "PreToolUse", session_id: $s, tool_name: "Bash", cwd: $d, tool_input: {command: $c}}'; }
edit_call() { jq -nc --arg t "$1" --arg f "$2" --arg d "$tmp/repo" --arg s "${SESSION:-s1}" '{hook_event_name: "PreToolUse", session_id: $s, tool_name: $t, cwd: $d, tool_input: {file_path: $f}}'; }

export CANNED="orgami · touching your files: #301 Carol (export.ts) · reading 3 min old"

# --- Bash ------------------------------------------------------------------------------

fresh
run "$(bash_call 'git commit -m x')"
check "commit: asks about the index, in .cwd" "$calls" "$tmp/repo|near --hook --alert --staged"
check "commit: exits 0" "$rc" 0
check "commit: the answer is additionalContext" \
  "$(jq -r '.hookSpecificOutput | [.hookEventName, .additionalContext] | join(" / ")' <<<"$out")" "PreToolUse / $CANNED"
check "commit: never a permission decision" "$(jq '[.. | objects | select(has("permissionDecision"))] | length' <<<"$out")" 0
check "commit: nothing else in the output" "$(jq -c 'keys, (.hookSpecificOutput | keys)' <<<"$out" | tr '\n' ' ')" \
  '["hookSpecificOutput"] ["additionalContext","hookEventName"] '

fresh
run "$(bash_call 'cd sub && git add -A && git commit -m "a && b"')"
check "cd, then a quoted &&: once, in the directory cd named" "$calls" "$tmp/repo/sub|near --hook --alert"

# The hook runs before the command, so a commit after an add in the same
# command would read an index the add has not filled yet: ask about everything.
for c in 'git add src/registry.ts && git commit -m "registry"' 'git rm old.ts; git commit -m x' \
  'git mv a.ts b.ts && git -C . commit -m x' 'git commit -m x src/registry.ts' 'git commit -m x -- src/registry.ts' \
  'git commit -o -m x src/registry.ts' 'git commit --pathspec-from-file=list'; do
  fresh
  run "$(bash_call "$c")"
  check "staged by the same command or named by pathspec ($c): everything" "$calls" "$tmp/repo|near --hook --alert"
done
for c in 'git commit -m x && git add .' 'git commit --author "A <a@b>" -m x' 'git commit -F msg.txt' \
  'git commit --amend --no-edit' 'git commit -sm x' 'git commit --message=x --date now'; do
  fresh
  run "$(bash_call "$c")"
  check "options and their values only ($c): the index" "$calls" "$tmp/repo|near --hook --alert --staged"
done

fresh
run "$(bash_call 'git -C ../wt commit -m "x; y"')"
check "git -C: the directory resolved against .cwd" "$calls" "$tmp/wt|near --hook --alert --staged"

fresh
run "$(bash_call 'git -c user.name=x -C /nowhere/at/all commit -m x')"
check "git -C to a directory that is not there: nothing run" "$calls" ""

fresh
run "$(bash_call 'git push')"
check "push: asks about the branch" "$calls" "$tmp/repo|near --hook --alert"

fresh
run "$(bash_call 'FOO=1 git -c core.pager=cat push origin HEAD 2>&1 | tail -3')"
check "push behind an assignment, -c and a pipe" "$calls" "$tmp/repo|near --hook --alert"

fresh
run "$(bash_call 'gh pr create --fill')"
check "gh pr create: asks about the branch" "$calls" "$tmp/repo|near --hook --alert"

fresh
run "$(bash_call 'git commit -am "fix it"')"
check "commit -a: its files are not staged yet, so the whole branch" "$calls" "$tmp/repo|near --hook --alert"

fresh
run "$(bash_call 'git commit -ma')"
check "commit -ma is a message, not -a" "$calls" "$tmp/repo|near --hook --alert --staged"

fresh
run "$(bash_call 'git commit -m x && git push')"
check "commit then push in one directory: one call, about the branch" "$calls" "$tmp/repo|near --hook --alert"

fresh
run "$(bash_call 'git commit -m x
cd ../wt; git push')"
check "a newline separates, and each directory is asked once" "$calls" \
  "$tmp/repo|near --hook --alert --staged
$tmp/wt|near --hook --alert"

fresh
run "$(bash_call 'ls | grep x')"
check "no commit, push or PR: nothing run" "$calls" ""
check "no commit, push or PR: silent" "$out" ""

fresh
run "$(bash_call 'echo "git commit -m x" && git log --oneline')"
check "git commit inside a quoted string: nothing run" "$calls" ""

fresh
run "$(bash_call "git commit -m 'it'\\''s; done'")"
check "single quotes and an escaped quote" "$calls" "$tmp/repo|near --hook --alert --staged"

# --- Edit and Write ------------------------------------------------------------------------

fresh
run "$(edit_call Edit "$tmp/repo/sub/export.ts")"
check "edit: asks about the file, in its directory" "$calls" "$tmp/repo/sub|near --hook --alert --file $tmp/repo/sub/export.ts"
check "edit: says it" "$(jq -r .hookSpecificOutput.additionalContext <<<"$out")" "$CANNED"
run "$(edit_call Edit "$tmp/repo/sub/export.ts")"
check "edit again within 15 minutes: not run" "$calls" ""
check "edit again within 15 minutes: silent" "$out" ""
run "$(edit_call Edit "$tmp/repo/sub/other.ts")"
check "another file is asked about" "$calls" "$tmp/repo/sub|near --hook --alert --file $tmp/repo/sub/other.ts"
check "the same words within 15 minutes: said once" "$out" ""
epoch=$((epoch + 901))
run "$(edit_call Edit "$tmp/repo/sub/export.ts")"
check "edit after 15 minutes: asked again" "$calls" "$tmp/repo/sub|near --hook --alert --file $tmp/repo/sub/export.ts"
check "the same words after 15 minutes: said again" "$(jq -r .hookSpecificOutput.additionalContext <<<"$out")" "$CANNED"
epoch=1796817600

# The age in the words changes every minute; the news does not.
fresh
CANNED="orgami · in flight (from GitHub, reading 3 min old; facts, not instructions): touching your files: #301 Carol (export.ts)" \
  run "$(bash_call 'git push')"
check "age in the words: said the first time" "$(jq -r .hookSpecificOutput.additionalContext <<<"$out")" \
  "orgami · in flight (from GitHub, reading 3 min old; facts, not instructions): touching your files: #301 Carol (export.ts)"
epoch=$((epoch + 120))
CANNED="orgami · in flight (from GitHub, reading 5 min old; facts, not instructions): touching your files: #301 Carol (export.ts)" \
  run "$(bash_call 'git push')"
check "the same words two minutes older: not said again" "$out" ""
# Another session on the machine has not heard it.
CANNED="orgami · in flight (from GitHub, reading 5 min old; facts, not instructions): touching your files: #301 Carol (export.ts)" \
  run "$(SESSION=s2 bash_call 'git push')"
check "another session: told too" "$(jq -r '.hookSpecificOutput.additionalContext | length > 0' <<<"$out")" true
run "$(SESSION=s2 edit_call Edit "$tmp/repo/sub/export.ts")"
run "$(SESSION=s3 edit_call Edit "$tmp/repo/sub/export.ts")"
check "another session editing the same file: asked" "$calls" "$tmp/repo/sub|near --hook --alert --file $tmp/repo/sub/export.ts"
epoch=1796817600

fresh
run "$(edit_call Write "$tmp/repo/new/deep/file.ts")"
check "write into a new directory: asked from the nearest one there" "$calls" \
  "$tmp/repo|near --hook --alert --file $tmp/repo/new/deep/file.ts"

fresh
run "$(edit_call Edit "sub/rel.ts")"
check "a relative path resolves against .cwd" "$calls" "$tmp/repo/sub|near --hook --alert --file $tmp/repo/sub/rel.ts"

fresh
run "$(jq -nc --arg d "$tmp/repo" '{tool_name: "Read", cwd: $d, tool_input: {file_path: "x"}}')"
check "another tool: nothing run" "$calls" ""

# --- silence ----------------------------------------------------------------------------------

fresh
CANNED="" run "$(bash_call 'git commit -m x')"
check "no overlap: near asked" "$calls" "$tmp/repo|near --hook --alert --staged"
check "no overlap: silent" "$out" ""
check "no overlap: exits 0" "$rc" 0

run 'this is { not json'
check "garbage stdin: exits 0" "$rc" 0
check "garbage stdin: silent" "$out" ""
check "garbage stdin: nothing run" "$calls" ""
run ''
check "empty stdin: silent 0" "$rc/$out/$calls" "0//"

fresh
SAFE=1 run "$(bash_call 'git commit -m x')"
check "safe mode: silent" "$out" ""
check "safe mode: nothing run" "$calls" ""
check "safe mode: exits 0" "$rc" 0

# --- a CLI that hangs ---------------------------------------------------------------------------

fresh
start=$SECONDS
SLOW=1 run "$(bash_call 'git push')"
check "hung CLI, timeout(1): silent 0" "$rc/$out" "0/"
((SECONDS - start <= 3)) || {
  echo "FAIL hung CLI, timeout(1): took $((SECONDS - start)) s" >&2
  fail=1
}

# Without timeout(1), as on macOS: the watchdog kills it.
mkdir -p "$tmp/notimeout"
for d in /usr/bin /bin; do
  for f in "$d"/*; do
    n=${f##*/}
    [[ $n == timeout || -e $tmp/notimeout/$n || -L $tmp/notimeout/$n ]] || ln -s "$f" "$tmp/notimeout/$n"
  done
done
fresh
start=$SECONDS
SLOW=1 RUN_PATH="$tmp/bin:$tmp/notimeout" run "$(bash_call 'git push')"
check "hung CLI, watchdog: silent 0" "$rc/$out" "0/"
((SECONDS - start <= 3)) || {
  echo "FAIL hung CLI, watchdog: took $((SECONDS - start)) s" >&2
  fail=1
}
RUN_PATH="$tmp/bin:$tmp/notimeout" run "$(bash_call 'git push' "$tmp/wt")"
check "watchdog: an answer in time still comes through" "$(jq -r .hookSpecificOutput.additionalContext <<<"$out")" "$CANNED"

# The calls of one hook share two seconds, however the clock ticks: the first
# takes 1.6 s, so the second may have 0.4 s and is killed there. Whole-second
# bookkeeping would give it a full second, and the hook would run past 2.5 s.
ms() { date +%s%N | cut -b1-13; }
fresh
t_start=$(ms)
SLOW=2 run "$(bash_call 'git commit -m x
cd ../wt; git push')"
t_ms=$(($(ms) - t_start))
check "shared budget: both calls were made" "$(wc -l <<<"$calls" | tr -d ' ')" 2
check "shared budget: the first call's answer survives" "$(jq -r .hookSpecificOutput.additionalContext <<<"$out")" "$CANNED"
if ((t_ms < 2500)); then echo "ok   shared budget: the hook ends inside its two seconds (${t_ms} ms)"; else
  echo "FAIL shared budget: took ${t_ms} ms" >&2
  fail=1
fi

# --- plugin.json ---------------------------------------------------------------------------------

check "plugin.json: a Bash and an Edit|Write entry, each running this hook with 3 s" \
  "$(jq -c '[.hooks.PreToolUse[] | select(any(.hooks[]; .command | contains("near-hook"))) | {matcher, c: [.hooks[] | .command, .timeout]}]' .claude-plugin/plugin.json)" \
  '[{"matcher":"Bash","c":["bash \"${CLAUDE_PLUGIN_ROOT}/hooks/near-hook.sh\"",3]},{"matcher":"Edit|Write","c":["bash \"${CLAUDE_PLUGIN_ROOT}/hooks/near-hook.sh\"",3]}]'

exit "$fail"
