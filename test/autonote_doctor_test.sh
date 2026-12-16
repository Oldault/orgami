#!/usr/bin/env bash
# `orgami doctor` says whether sessions are being read back. What this pins:
#   - sessions in the company's checkouts this week and no autonote.log line
#     is a warning that says so, with the command to run;
#   - with a log, the last outcome and its date, the week's outcomes counted by
#     kind, sessions waiting for a retry and drafts waiting for review;
#   - a week where every reading failed is a warning;
#   - a checkout whose .claude/settings.json sets ORGAMI_AUTONOTE=0 is named,
#     with the file;
#   - doctor still writes nothing.
# Scratch HOME, no gh on PATH, no network.
set -euo pipefail
cd "$(dirname "${BASH_SOURCE[0]}")/.."
ROOT=$PWD

tmp=$(mktemp -d)
trap 'rm -rf "$tmp"' EXIT
fail() { echo "autonote_doctor: $*" >&2; exit 1; }

unset XDG_CONFIG_HOME XDG_DATA_HOME XDG_STATE_HOME ORGAMI_COMPANY CLAUDE_PLUGIN_ROOT ORGAMI_AUTONOTE
export HOME="$tmp/home" ORGAMI_HOME="$tmp/orgami" CLAUDE_CONFIG_DIR="$tmp/claude" ORGAMI_AUTOUPDATE=0
export PATH="/usr/local/bin:/usr/bin:/bin"
home="$ORGAMI_HOME/acme"
work="$tmp/work/api"
mkdir -p "$HOME" "$home/cache" "$home/notes/draft" "$work"
echo '{"default":"acme","author":"tester"}' >"$ORGAMI_HOME/config.json"
jq -n --arg w "$work" '{org: "acme", now: {checkouts: {api: $w}}}' >"$home/config.json"

# A session Claude Code kept for the checkout, yesterday.
proj="$CLAUDE_CONFIG_DIR/projects/$(printf '%s' "$work" | tr -c 'A-Za-z0-9' '-')"
mkdir -p "$proj"
echo '{}' >"$proj/s1.jsonl"

check() { "$ROOT/bin/orgami" doctor --json 2>/dev/null | jq -c '[.checks[] | select(.name == "autonote")]' || true; }

# --- sessions, nothing read ----------------------------------------------------------
snap() { (cd "$tmp" && find . | LC_ALL=C sort); }
before=$(snap)
out=$(check)
[[ $(snap) == "$before" ]] || fail "doctor wrote: $(diff <(echo "$before") <(snap))"
jq -e 'length == 1 and .[0].ok == false and (.[0].detail | test("1 session\\(s\\) .* none read back"))
  and (.[0].fix | test("orgami note-sweep"))' <<<"$out" >/dev/null ||
  fail "sessions with nothing read should warn, got: $out"

# --- a log: last outcome, the week counted, the queue and the drafts -----------------
now=$(date -u +%Y-%m-%dT%H:%M:%SZ)
{
  echo "2020-01-01T00:00:00Z s0 drafted notes/draft/old.md"
  echo "$now s1 drafted notes/draft/a.md"
  echo "$now s2 nothing durable"
  echo "$now s3 failed: the model call failed (exit 1) (try 1 of 3, read again at the next sweep)"
} >"$home/cache/autonote.log"
mkdir -p "$HOME/.local/state/orgami"
echo '{}' >"$HOME/.local/state/orgami/autonote-s3.pending"
: >"$home/notes/draft/a.md"
out=$(check)
jq -e '.[0].ok == true' <<<"$out" >/dev/null || fail "a week with readings should be fine, got: $out"
detail=$(jq -r '.[0].detail' <<<"$out")
grep -qF "last ${now:0:10}: failed: the model call failed" <<<"$detail" || fail "the last outcome and its date, got: $detail"
grep -qF "7 days: 1 drafted, 1 nothing durable, 1 failed" <<<"$detail" || fail "the week by kind, old lines left out, got: $detail"
grep -qF "1 waiting for a retry" <<<"$detail" || fail "the queue should be counted, got: $detail"
grep -qF "1 draft(s) wait: orgami drafts" <<<"$detail" || fail "waiting drafts should be named, got: $detail"

# --- every reading failed ------------------------------------------------------------
echo "$now s4 failed: claude is not on PATH (try 1 of 3, read again at the next sweep)" >"$home/cache/autonote.log"
out=$(check)
jq -e '.[0].ok == false and (.[0].detail | test("no reading finished"))' <<<"$out" >/dev/null ||
  fail "a week of failures should warn, got: $out"

# --- a checkout that turned it off ----------------------------------------------------
mkdir -p "$work/.claude"
echo '{"env":{"ORGAMI_AUTONOTE":"0"}}' >"$work/.claude/settings.json"
out=$(check)
jq -e --arg f "$work/.claude/settings.json" 'any(.[]; .ok == false and (.detail | contains("ORGAMI_AUTONOTE=0 in " + $f)))' \
  <<<"$out" >/dev/null || fail "an opted-out checkout should be named with its file, got: $out"

echo "autonote_doctor: last outcome, the week by kind, silence and failure warned, an opted-out checkout named"
