#!/usr/bin/env bash
# The dispatcher's side of the present-tense commands: that bin/orgami routes
# now, near, where, declare and threads, that help shows their lines, and that
# the refusals a user meets first name the next step. The commands' own
# behaviour is covered by their own tests. No network, no gh on PATH.
set -euo pipefail

cd "$(dirname "${BASH_SOURCE[0]}")/.."
ROOT=$PWD

tmp=$(mktemp -d)
trap 'rm -rf "$tmp"' EXIT
fail() { echo "now_cli: $*" >&2; exit 1; }

export HOME="$tmp/home" ORGAMI_HOME="$tmp/orgami" XDG_STATE_HOME="$tmp/state" ORGAMI_AUTOUPDATE=0
export ORGAMI_NOW_EPOCH=1796817600 TZ=UTC
export GIT_CONFIG_NOSYSTEM=1 GIT_CONFIG_GLOBAL=/dev/null
unset ORGAMI_COMPANY GH_TOKEN GITHUB_TOKEN
mkdir -p "$HOME" "$ORGAMI_HOME/acme" "$tmp/elsewhere"
echo '{"default":"acme"}' >"$ORGAMI_HOME/config.json"
echo '{"org":"acme"}' >"$ORGAMI_HOME/acme/config.json"

for c in now near where declare threads; do
  out=$(./bin/orgami "$c" --help </dev/null 2>&1) || fail "$c --help exited non-zero"
  [[ $out == *"orgami $c"* ]] || fail "$c --help does not show its usage: $out"
done

all=$(./bin/orgami help --all)
for line in 'orgami now --refresh [--background]' 'orgami now --setup [--from FILE]' 'orgami now --off' \
  'orgami near [<path>' 'orgami where --gap <from> <to>' 'orgami declare "<intent>"' 'orgami threads [--since 7d]' \
  'orgami init <name> --org <github-org> --include'; do
  [[ $all == *"$line"* ]] || fail "help --all lacks: $line"
done
[[ $all == *"Work in flight"* ]] || fail "help --all lacks the Work in flight section"
for hook in --hook --alert --collect; do
  [[ $all != *"$hook"* ]] || fail "help --all shows the hook-only flag $hook"
done
# help_for slices the continuation lines too: the flags on the second line of
# a command are in its own --help.
[[ $(./bin/orgami now --help) == *"--timeout S"* ]] || fail "now --help lost its refresh flags"
[[ $(./bin/orgami where --help) == *"--since 30d"* ]] || fail "where --help lost --gap"
# Every flag a command's own refusals tell the user to pass is in its --help:
# where says "pass --repo", and --refresh is the one way to a new reading.
near_help=$(./bin/orgami near --help)
for f in --repo --refresh "--timeout S" --staged --brief; do
  [[ $near_help == *"$f"* ]] || fail "near --help lacks $f: $near_help"
done
[[ $(./bin/orgami where --help | grep -c -- '--repo R') == 2 ]] || fail "where --help lacks --repo on both forms"
[[ $(./bin/orgami where --help) == *"--gap <from> <to> [--repo R] [--since 30d] [--no-fetch] [--json]"* ]] ||
  fail "where --gap --help lacks its flags"
for c in declare threads; do
  [[ $(./bin/orgami "$c" --help) == *"--json"* ]] || fail "$c --help lacks --json"
done

# now without .now says what to run
if err=$(./bin/orgami now 2>&1 >/dev/null </dev/null); then fail "now without setup exited 0"; fi
[[ $err == *"orgami now --setup"* ]] || fail "now without setup does not name orgami now --setup: $err"

# a hook outside any repository says nothing and never fails
out=$(cd "$tmp/elsewhere" && "$ROOT/bin/orgami" near --hook </dev/null 2>"$tmp/err") || fail "near --hook exited non-zero outside a repo"
[[ -z $out && ! -s $tmp/err ]] || fail "near --hook outside a repo printed: $out $(cat "$tmp/err")"

# where with no argument dies with its usage
if err=$(./bin/orgami where 2>&1 >/dev/null </dev/null); then fail "where with no argument exited 0"; fi
[[ $err == *"usage: orgami where"* ]] || fail "where with no argument does not show its usage: $err"

echo "now_cli: ok"
