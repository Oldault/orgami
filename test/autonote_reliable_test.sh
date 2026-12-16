#!/usr/bin/env bash
# A machine ran for five days, two people on it, and autonote wrote nothing and
# said nothing. What this pins, through bin/orgami so errexit and pipefail are
# on as they are in the field:
#   - a sweep survives a long transcript: reading its first cwd through
#     `| head -1` killed the sweep with SIGPIPE before anything was marked, and
#     every later sweep died on the same transcript;
#   - a checkout whose .claude/settings.json sets ORGAMI_AUTONOTE=0 is not read
#     by a sweep started elsewhere, and the skip is logged with the file;
#   - every reading leaves one line in cache/autonote.log: a model call that
#     exits non-zero, a missing claude, a draft folder that cannot be made,
#     and a run that dies before any outcome;
#   - a session held back by the cap or failed by the model call is queued and
#     read by a later sweep even once it is older than the sweep's window, a
#     session is never drafted twice, and three failed reads give it up.
#
# A stub `claude` answers; transcripts live under a scratch CLAUDE_CONFIG_DIR.
# No organization, no token, no network.
set -euo pipefail

cd "$(dirname "${BASH_SOURCE[0]}")/.."
ROOT=$PWD

tmp=$(mktemp -d)
trap 'rm -rf "$tmp"' EXIT

fail() { echo "autonote_reliable: $*" >&2; exit 1; }

export HOME="$tmp/home" ORGAMI_HOME="$tmp/orgami" ORGAMI_COMPANY=acme ORGAMI_AUTOUPDATE=0
export XDG_STATE_HOME="$tmp/state" XDG_CONFIG_HOME="$tmp/config" CLAUDE_CONFIG_DIR="$tmp/claude"
export GIT_CONFIG_GLOBAL=/dev/null GIT_CONFIG_NOSYSTEM=1 ORGAMI_AUTONOTE_CAP=50
unset CLAUDE_SESSION_ID ORGAMI_AUTONOTE
home="$ORGAMI_HOME/acme"
state="$XDG_STATE_HOME/orgami"
log="$home/cache/autonote.log"
mkdir -p "$HOME" "$home/notes" "$home/map" "$home/cache" "$tmp/bin" "$tmp/work"
echo '{"default":"acme","author":"tester"}' >"$ORGAMI_HOME/config.json"
echo '{"org":"acme"}' >"$home/config.json"
echo '[{"name":"api"}]' >"$home/map/repos.json"
git -C "$tmp/work" init --quiet
git -C "$tmp/work" remote add origin git@github.com:acme/api.git

# transcript <file> <records> — a session worth reading, quiet for an hour so
# the sweep counts it as over. Every record carries the cwd, as Claude Code's do.
transcript() {
  mkdir -p "$(dirname "$1")"
  jq -cn --arg cwd "$tmp/work" --argjson n "$2" '
    range($n) as $i
    | {type: (if $i % 2 == 0 then "user" else "assistant" end), isSidechain: false, cwd: $cwd,
       message: {content: [{type: "tool_use", name: "Bash"},
                           {type: "text", text: "The invoice export needs the VAT number, record \($i)."}]}}' >"$1"
  python3 -c 'import os, sys, time; t = time.time() - 3600; os.utime(sys.argv[1], (t, t))' "$1"
}

# answer <the model's whole answer> — what the stub claude prints.
answer() {
  printf '#!/usr/bin/env bash\n[[ ${1:-} == --help ]] && exit 0\ncat >/dev/null\ncat <<'"'OUT'"'\n%s\nOUT\n' "$1" >"$tmp/bin/claude"
  chmod +x "$tmp/bin/claude"
}
export PATH="$tmp/bin:$PATH"

sweep() { (cd "$tmp/work" && "$ROOT/bin/orgami" note-sweep </dev/null >/dev/null 2>&1); }

proj="$CLAUDE_CONFIG_DIR/projects/-work"

# --- a long transcript does not end the sweep ------------------------------------

# Three thousand records: far more cwd lines than a pipe holds, so jq is still
# writing when a `head -1` reading them would have gone.
transcript "$proj/long-session.jsonl" 3000
answer 'NONE'
sweep || fail "the sweep exited $? on a long transcript"
[[ -e $state/autonote-long-session ]] || fail "the long session should be marked as read"
grep -q ' long-session nothing durable$' "$log" ||
  fail "the long session should have been read, log: $(cat "$log" 2>/dev/null)"


# --- a checkout that turned autonote off stays off -------------------------------

mkdir -p "$tmp/work/.claude"
echo '{"env":{"ORGAMI_AUTONOTE":"0"}}' >"$tmp/work/.claude/settings.json"
transcript "$proj/off-session.jsonl" 60
answer $'REPO: api\nTAG: gotcha\nNOTE: should never be drafted.'
sweep || fail "the sweep exited $?"
[[ -z $(find "$home/notes" -name '*.md') ]] || fail "a session in an opted-out checkout was drafted"
grep -q " off-session skipped: ORGAMI_AUTONOTE=0 in $tmp/work/.claude/settings.json$" "$log" ||
  fail "the opt-out should be logged with its file, log: $(cat "$log")"
# The local file wins, as in Claude Code.
echo '{"env":{"ORGAMI_AUTONOTE":"1"}}' >"$tmp/work/.claude/settings.local.json"
(source "$ROOT/lib/autonote.sh"; ! autonote_off_in "$tmp/work") || fail "settings.local.json should win over settings.json"
rm -rf "$tmp/work/.claude"

# --- every reading leaves its line -------------------------------------------------

auto() { (cd "$tmp/work" && "$ROOT/bin/orgami" note-auto "$1" "$tmp/work" </dev/null >/dev/null 2>&1); }
transcript "$proj/s1.jsonl" 60
last() { tail -1 "$log"; }

printf '#!/usr/bin/env bash\n[[ ${1:-} == --help ]] && exit 0\ncat >/dev/null\necho "rate limited, try later" >&2\nexit 1\n' >"$tmp/bin/claude"
auto "$proj/s1.jsonl" || true
last | grep -qF ' s1 failed: the model call failed (exit 1): rate limited, try later (try 1 of 3' ||
  fail "a failing model call should be logged with what it said, got: $(last)"

mv "$tmp/bin/claude" "$tmp/claude.off"
PATH="$tmp/bin:/usr/bin:/bin" auto "$proj/s1.jsonl" || true
last | grep -qF ' s1 failed: claude is not on PATH (try 2 of 3' || fail "a missing claude should be logged, got: $(last)"
mv "$tmp/claude.off" "$tmp/bin/claude"

answer $'REPO: api\nTAG: gotcha\nNOTE: The export needs the VAT number.'
: >"$home/notes/draft"
auto "$proj/s1.jsonl" || true
last | grep -q ' s1 dropped: .*notes/draft could not be created$' || fail "an unwritable draft folder should be logged, got: $(last)"
rm -f "$home/notes/draft"

# A run that dies before any outcome, here at the cap.
(
  cd "$tmp/work"
  source "$ROOT/lib/common.sh"
  source "$ROOT/lib/notes.sh"
  source "$ROOT/lib/autonote.sh"
  autonote_cap_reached() { die "boom"; }
  cmd_note_auto "$proj/s1.jsonl" "$tmp/work"
) >/dev/null 2>&1 || true
last | grep -qF ' s1 failed: stopped before an outcome (exit 1) (try 1 of 3' || fail "a run that died should be logged, got: $(last)"

# --- not read now, read later, and only once ------------------------------------------

pending() { [[ -f $state/autonote-$1.pending ]]; }
old() { python3 -c 'import os, sys, time; t = time.time() - 3 * 86400; os.utime(sys.argv[1], (t, t))' "$1"; }
drafts() { find "$home/notes/draft" -name '*.md' 2>/dev/null | wc -l; }
rm -f "$state"/autonote-*.pending "$home"/notes/draft/*.md
# s1 was read by hand above; the sweeps below should see only their own sessions.
: >"$state/autonote-s1"

# A failed model call: status 3, queued, and the queue outlives the window.
printf '#!/usr/bin/env bash\n[[ ${1:-} == --help ]] && exit 0\ncat >/dev/null\necho "API Error: Overloaded"\n' >"$tmp/bin/claude"
chmod +x "$tmp/bin/claude"
transcript "$proj/s2.jsonl" 60
rc=0
auto "$proj/s2.jsonl" || rc=$?
[[ $rc == 3 ]] || fail "a failed model call should exit 3, got $rc"
pending s2 || fail "a failed model call should queue the session"
old "$proj/s2.jsonl"
answer $'REPO: api\nTAG: gotcha\nNOTE: The export needs the VAT number.'
sweep || fail "the sweep exited $?"
! pending s2 || fail "a session read should leave the queue"
[[ -e $state/autonote-s2 ]] || fail "a session read from the queue should be marked"
last | grep -q ' s2 drafted notes/draft/' || fail "the queued session should be drafted, got: $(last)"
[[ $(drafts) == 1 ]] || fail "one draft expected, got $(drafts)"

# Never twice: note-auto again on the same session writes nothing.
auto "$proj/s2.jsonl" || fail "note-auto on a drafted session exited $?"
last | grep -q ' s2 skipped: already drafted$' || fail "a second read should be skipped, got: $(last)"
[[ $(drafts) == 1 ]] || fail "a session was drafted twice"

# The cap: queued without spending a try, read by the first sweep under it.
day="$home/cache/autonote-$(date -u +%Y-%m-%d).count"
echo 99 >"$day"
transcript "$proj/s3.jsonl" 60
rc=0
auto "$proj/s3.jsonl" || rc=$?
[[ $rc == 3 ]] && pending s3 || fail "a session over the cap should be queued with status 3, got $rc"
jq -e '.tries == 0' "$state/autonote-s3.pending" >/dev/null || fail "the cap should not count as a failed try"
old "$proj/s3.jsonl"
sweep || fail "the sweep exited $?"
pending s3 && [[ ! -e $state/autonote-s3 ]] || fail "still over the cap: queued, and the marker off"
rm -f "$day"
sweep || fail "the sweep exited $?"
! pending s3 && last | grep -q ' s3 drafted ' || fail "the capped session should be read once the cap allows, got: $(last)"
[[ $(drafts) == 2 ]] || fail "two drafts expected, got $(drafts)"

# Three failed reads give the session up.
printf '#!/usr/bin/env bash\n[[ ${1:-} == --help ]] && exit 0\ncat >/dev/null\nexit 1\n' >"$tmp/bin/claude"
transcript "$proj/s4.jsonl" 60
for _ in 1 2 3; do auto "$proj/s4.jsonl" || true; done
last | grep -q ' s4 gave up: failed: the model call failed (exit 1) — 3 failed reads$' || fail "three failures should give up, got: $(last)"
! pending s4 || fail "a session given up should leave the queue"

echo "autonote_reliable: a long transcript is read, not the end of the sweep; an opted-out checkout stays unread, every reading logged, a failed or capped session read later and once"
