#!/usr/bin/env bash
# The Slack reader (phase 2): lib/slack.sh moves the bytes, lib/slack.jq reads
# the declarations out of them. Network-free: curl is a stub that serves
# test/fixtures/now/slack by Web API method and records how the token reached
# it; gh is a stub for the one pull request lookup. Every message is invented
# (org acme, repo shop, people alice/bob/carol, channel C000TEST).
#
# Asserts: markup decoding, the English labels and a team's own, negation
# clauses in the zone, branches from replies, strict PR URLs (a foreign one and
# a neighbour's joining nothing), redaction, done and stale by the fixed clock,
# people learned, the token on stdin only, the order tokens are looked for, the
# 120 s floor, a 429 that backs off without retrying, eight replies at most,
# and a declaration the reader writes joining work through lib/now.jq.
set -euo pipefail

cd "$(dirname "${BASH_SOURCE[0]}")/.."
root=$PWD
fx=$root/test/fixtures/now/slack

tmp=$(mktemp -d)
trap 'rm -rf "$tmp"' EXIT
export HOME="$tmp/home" ORGAMI_HOME="$tmp/orgami" XDG_STATE_HOME="$tmp/state"
export ORGAMI_NOW_EPOCH=1796817600 TZ=UTC # 2026-12-09 12:00 UTC
mkdir -p "$HOME" "$ORGAMI_HOME" "$XDG_STATE_HOME" "$tmp/bin" "$tmp/fx"

fail=0
check() {
  if [[ $2 == "$3" ]]; then echo "ok   $1"; else
    echo "FAIL $1: expected '$3', got '$2'" >&2
    fail=1
  fi
}
has() {
  if grep -qF -- "$3" <<<"$2"; then echo "ok   $1"; else
    echo "FAIL $1: '$3' not in: $2" >&2
    fail=1
  fi
}
hasnt() {
  if grep -qF -- "$3" <<<"$2"; then echo "FAIL $1: '$3' should not be in: $2" >&2; fail=1; else echo "ok   $1"; fi
}

# A token of the shape secrets.tsv knows, built here so no credential-shaped
# string is committed.
secret="ghp_$(printf 'AbCdEfGh1JkLmNoPqRsT%.0s' 1 2)"
token="xoxb-000-test-$(printf 'q%.0s' 1 2 3 4 5 6)"
cp "$fx"/*.json "$tmp/fx/"
jq --arg s "$secret" '.messages |= map(.text |= sub("SECRET_PLACEHOLDER"; $s))' \
  "$fx/history-1.json" >"$tmp/fx/history-1.json"

export STUB_FX=$tmp/fx STUB_LOG=$tmp/calls.log STUB_HDR=$tmp/headers.log
cat >"$tmp/bin/curl" <<'STUB'
#!/usr/bin/env bash
# One line per call: the argv as a JSON array. The header read from stdin goes
# to a second log, so the test can see where the token travelled.
set -euo pipefail
printf '%s\n' "$@" | jq -Rsc 'split("\n")[:-1]' >>"$STUB_LOG"
hdr="" out="" url="" stdin_hdr=false
while (($#)); do
  case $1 in
    -D) hdr=$2; shift 2 ;;
    -o) out=$2; shift 2 ;;
    -w | --max-time | --connect-timeout) shift 2 ;;
    -H) [[ $2 == @- ]] && stdin_hdr=true; shift 2 ;;
    -*) shift ;;
    *) url=$1; shift ;;
  esac
done
if [[ $stdin_hdr == true ]]; then cat >>"$STUB_HDR"; fi
method=${url#https://slack.com/api/}
method=${method%%\?*}
query=${url#*\?}
param() { tr '&' '\n' <<<"$query" | sed -n "s/^$1=//p" | head -1; }
if [[ ${STUB_429-} == "$method" ]]; then
  printf 'HTTP/2 429\r\nRetry-After: 30\r\n\r\n' >"$hdr"
  echo '{"ok":false,"error":"ratelimited"}' >"$out"
  printf 429
  exit 0
fi
printf 'HTTP/2 200\r\ncontent-type: application/json\r\n\r\n' >"$hdr"
if [[ -n ${STUB_ERR-} ]]; then
  jq -n --arg e "$STUB_ERR" '{ok: false, error: $e}' >"$out"
  printf 200
  exit 0
fi
case $method in
  auth.test) cat "$STUB_FX/auth.json" >"$out" ;;
  conversations.history)
    if [[ -n ${STUB_HISTORY-} ]]; then cat "$STUB_HISTORY" >"$out"
    elif [[ -n $(param cursor) ]]; then cat "$STUB_FX/history-2.json" >"$out"
    else cat "$STUB_FX/history-1.json" >"$out"; fi ;;
  conversations.replies)
    f=$STUB_FX/replies-$(param ts).json
    if [[ -f $f ]]; then cat "$f" >"$out"; else echo '{"ok": true, "messages": []}' >"$out"; fi ;;
  *) echo '{"ok": false, "error": "unknown_method"}' >"$out" ;;
esac
printf 200
STUB
cat >"$tmp/bin/gh" <<'STUB'
#!/usr/bin/env bash
printf '%s\n' "$@" | jq -Rsc 'split("\n")[:-1]' >>"$STUB_LOG"
cat "$STUB_FX/prs.json"
STUB
chmod +x "$tmp/bin/curl" "$tmp/bin/gh"
export PATH="$tmp/bin:$PATH"

# shellcheck source=/dev/null
source "$root/lib/common.sh"
# shellcheck source=/dev/null
source "$root/lib/slack.sh"
export ROOT=$root ORG=acme

# cfg <team json> — NOW_CFG as now_load builds it, defaults filled in.
cfg() { jq -c -L "$root/lib" 'include "now"; now_cfg(.)' <<<"$1"; }
base_team='{"repos": ["shop"], "aliases": {"shop-old": "shop"},
  "people": [{"name": "Alice", "login": "alice", "slack": "U000A"}],
  "slack": {"channel": "C000TEST", "token_env": "TEST_SLACK_TOKEN"}}'

# collect <name> — one reader run as the refresh runs it: in a subshell under
# set -e. Sets rc, out (the slack.json it wrote) and err.
collect() {
  local d=$tmp/run-$1
  mkdir -p "$d"
  rc=0
  (set -euo pipefail; now_collect_slack "$d") 2>"$d.err" || rc=$?
  err=$(cat "$d.err")
  out=$(cat "$d/slack.json" 2>/dev/null || echo null)
}
calls() { grep -c -- "$1" "$STUB_LOG" || true; }
decl() { jq -c --arg ts "$1" ".declarations[] | select(.ts == \$ts) | $2" <<<"$out"; }

NOW_DIR=$tmp/company/cache/now
mkdir -p "$NOW_DIR"
cp "$fx/reading.json" "$NOW_DIR/now.json"
NOW_CFG=$(cfg "$base_team")
export NOW_CFG NOW_DIR TEST_SLACK_TOKEN=$token

# --- a full read --------------------------------------------------------------------

collect full
check "read: exit 0" "$rc" 0
check "read: what the refresh accepts" \
  "$(jq -e 'type == "object" and (.declarations | type) == "array"' <<<"$out" >/dev/null && echo yes)" yes
check "read: envelope" "$(jq -c '[.ok, .channel, .workspace_url, .read_at, .partial, .backoff_until]' <<<"$out")" \
  '[true,"C000TEST","https://acme.slack.com","2026-12-09T12:00:00Z",false,null]'
check "read: calls (auth, two history pages, two threads)" "$(jq -c '.calls' <<<"$out")" 5
check "read: the cursor is uri-encoded" "$(grep -c 'cursor=dXNlcjpVMEc5V0ZYTlo%3D' "$STUB_LOG")" 1
check "read: the window is days back from the clock" "$(grep -c 'oldest=1796558400&' "$STUB_LOG")" 2
check "read: cached for the next read, 600" "$(stat -c %a "$NOW_DIR/slack.json" 2>/dev/null || stat -f %Lp "$NOW_DIR/slack.json")" 600
check "read: declarations newest first, chat and joins skipped, done left out" \
  "$(jq -c '[.declarations[].ts]' <<<"$out")" \
  '["1796813000.000600","1796812000.000500","1796810000.000100","1796700000.000300","1796690000.000700"]'
check "read: counts" "$(jq -c '.counts' <<<"$out")" '{"messages":8,"declarations":6,"open":3,"stale":2,"done":1}'

d1=1796810000.000100
check "markup: emoji, bullet, bold label and mention decoded" "$(decl $d1 '.quoted.agent_of')" '"@Alice"'
check "markup: entities and bold inside a field" "$(decl $d1 '.quoted.intent')" '"export <100 rows as CSV & keep the filters"'
check "markup: a link keeps its URL beside its text" "$(decl $d1 '.quoted.neighbours')" \
  '"bob'"'"'s #101 (https://github.com/acme/shop/pull/101) touches `api/app/sav/`"'
hasnt "markup: the tool's signature line dropped" "$(decl $d1 '.quoted.text')" "Sent using"
check "permalink" "$(decl $d1 '.url')" '"https://acme.slack.com/archives/C000TEST/p1796810000000100"'
check "quoted: author, date and url" "$(decl $d1 '.quoted | [.author, .date, .url]')" \
  '["Alice","2026-12-09T09:53:20Z","https://acme.slack.com/archives/C000TEST/p1796810000000100"]'
check "zone: backticked paths, the negated clause skipped" "$(decl $d1 '.zone_paths')" \
  '["api/app/sav/","api/tests/sav/","api/start/routes.ts"]'
check "zone: 'except' drops what follows it" "$(decl 1796690000.000700 '.zone_paths')" '["web/"]'
check "branches: its own, then one named in a reply" "$(decl $d1 '.branches')" '["feat/sav/export","feat/sav/export-2"]'
check "prs: from a reply, through the alias; the neighbour's PR is not its own" \
  "$(decl $d1 '[.prs[] | [.repo, .number, .url]]')" '[["shop",102,"https://github.com/acme/shop/pull/102"]]'
check "prs: another org and an unknown repo join nothing" "$(decl 1796700000.000300 '.prs')" '[]'
check "status: a thread spoken in today is open" "$(decl $d1 '.status')" '"open"'
check "status: quiet for over 24 h is stale" "$(decl 1796700000.000300 '[.status, .stale_reason]')" '["stale","quiet"]'
check "status: its PR merged without the done reaction is stale" "$(decl 1796813000.000600 '[.status, .stale_reason]')" '["stale","merged"]'
check "two labels without 'agent of' make a declaration" "$(decl 1796690000.000700 '.branches')" '["fix/sav/csv"]'
check "unicode emoji before the label" "$(decl 1796700000.000300 '.quoted.agent_of')" '"Dan"'
check "a bot's post: named by its profile, no Slack id" "$(decl 1796812000.000500 '[.quoted.author, .slack_user, .quoted.from]')" \
  '["Agent Bot",null,"codex"]'
t=$(decl 1796812000.000500 '.quoted.text')
has "redaction: replaced" "$t" "[redacted]"
hasnt "redaction: the credential is gone" "$t" "$secret"
hasnt "redaction: not in the cache either" "$(cat "$NOW_DIR/slack.json")" "$secret"
check "people: learned from a merged PR's author and a branch in the last reading; bots never" \
  "$(jq -c '[.people_learned[] | [.login, .slack, .name]] | sort' <<<"$out")" \
  '[["alice","U000A","Alice Doe"],["bob","U000B","Bob Doe"],["carol","U000C","Carol Doe"]]'

# Where the token went: in the header read from stdin, never in an argument.
hasnt "token: in no argv, curl's or gh's" "$(cat "$STUB_LOG")" "$token"
check "token: sent as a header on stdin, every call" "$(grep -c "^Authorization: Bearer $token\$" "$STUB_HDR")" 5
check "gh: one lookup, names and numbers as variables" \
  "$(grep -c '"api","graphql"' "$STUB_LOG")/$(grep '"api","graphql"' "$STUB_LOG" | jq -c '[.[] | select(test("^[rn][0-9]="))]')" \
  '1/["r0=shop","n0=90","r1=shop","n1=102","r2=shop","n2=104"]'

# The declarations join the work they name, through lib/now.jq.
joined=$(jq -c -L "$root/lib" --slurpfile s "$NOW_DIR/slack.json" \
  'include "now"; .declarations = $s[0].declarations | now_join_declarations("acme"; ["shop"])' "$fx/reading.json")
check "join: by declared branch and by a reply's PR" \
  "$(jq -c --arg id "slack:C000TEST:$d1" '[.work[] | select(any(.declarations[]; . == $id)) | .id]' <<<"$joined")" \
  '["branch:shop:feat/sav/export","pr:shop#102"]'
check "join: a PR body linking the permalink" \
  "$(jq -c '[.work[] | select(.id == "pr:shop#103") | .declarations[]]' <<<"$joined")" '["slack:C000TEST:1796700000.000300"]'

# --- the floor, and replies not read twice --------------------------------------------

: >"$STUB_LOG"
ORGAMI_NOW_EPOCH=1796817660 collect floor
check "floor: exit 0" "$rc" 0
check "floor: no call within 120 s" "$(calls slack.com)" 0
has "floor: the last reading stands in, saying why" "$(jq -r '.reused' <<<"$out")" "one read per 120 s"
check "floor: with its declarations" "$(jq '.declarations | length' <<<"$out")" 5

: >"$STUB_LOG"
ORGAMI_NOW_EPOCH=1796817800 collect again
check "again: exit 0" "$rc" 0
check "again: no auth.test once the workspace is known" "$(calls auth.test)" 0
check "again: a thread with no new reply is not read again" "$(calls conversations.replies)" 0
check "again: what its replies said is kept" "$(decl $d1 '.branches')" '["feat/sav/export","feat/sav/export-2"]'
check "again: not marked reused" "$(jq -c 'has("reused")' <<<"$out")" false

# --- 429: back off, never retry ------------------------------------------------------

: >"$STUB_LOG"
ORGAMI_NOW_EPOCH=1796818000 STUB_429=conversations.history collect limited
check "429: exit 0 on the last reading" "$rc" 0
check "429: one history call, not retried" "$(calls conversations.history)" 1
has "429: said" "$(jq -r '.reused' <<<"$out")" "rate limited by Slack for 30 s"
check "429: backoff kept for the machine" "$(jq -c '.backoff_until' "$XDG_STATE_HOME/orgami/slack-read.json")" 1796818030
: >"$STUB_LOG"
ORGAMI_NOW_EPOCH=1796818010 collect waiting
check "backoff: no call before it ends" "$(calls slack.com)" 0
has "backoff: said" "$(jq -r '.reused' <<<"$out")" "rate limited by Slack until"

rm -f "$NOW_DIR/slack.json" "$XDG_STATE_HOME/orgami/slack-read.json"
ORGAMI_NOW_EPOCH=1796819000 STUB_429=conversations.history collect limited-cold
check "429 with nothing cached: status 1" "$rc" 1
has "429 with nothing cached: the reason" "$err" "rate limited by Slack"

# --- Slack's own errors -----------------------------------------------------------------

rm -f "$XDG_STATE_HOME/orgami/slack-read.json"
ORGAMI_NOW_EPOCH=1796820000 STUB_ERR=channel_not_found collect notfound
check "error: status 1" "$rc" 1
has "error: Slack's word and the fix" "$err" "channel_not_found — check now.slack.channel"
rm -f "$XDG_STATE_HOME/orgami/slack-read.json"
ORGAMI_NOW_EPOCH=1796821000 STUB_ERR=invalid_auth collect badauth
has "error: a refused token names where tokens come from" "$err" "invalid_auth — the token was refused"

# --- where the token comes from --------------------------------------------------------

tok() { (set -euo pipefail; _slack_token && printf '%s' "$_SLACK_T") 2>"$tmp/tok.err" || echo "status $?"; }
check "token order: ORGAMI_SLACK_TOKEN first" "$(ORGAMI_SLACK_TOKEN=first tok)" first
check "token order: then the variable token_env names" "$(tok)" "$token"
printf '%s\n' "from-file" >"$tmp/token"
chmod 644 "$tmp/token"
NOW_CFG=$(cfg '{"slack": {"channel": "C000TEST", "token_env": "UNSET_SLACK_VAR", "token_file": "~/../token"}}')
check "token_file: refused when others can read it" "$(tok)" "status 1"
has "token_file: with the chmod to run" "$(cat "$tmp/tok.err")" "chmod 600"
chmod 600 "$tmp/token"
check "token_file: read at mode 600, ~ expanded" "$(tok)" from-file
NOW_CFG=$(cfg '{"slack": {"channel": "C000TEST"}}')
check "no token: status 1" "$(tok)" "status 1"
has "no token: says where one goes" "$(cat "$tmp/tok.err")" "ORGAMI_SLACK_TOKEN"
NOW_CFG=$(cfg '{"slack": {"channel": "general", "token_env": "TEST_SLACK_TOKEN"}}')
rm -f "$XDG_STATE_HOME/orgami/slack-read.json"
collect badchannel
has "a channel name is not an id" "$err" "must be a channel id"

# --- eight threads at most --------------------------------------------------------------

jq -n '{ok: true, has_more: false, messages: [range(0; 10) as $i
  | {type: "message", user: "U000B", ts: "\(1796816000 + $i).000100", reply_count: 1,
     latest_reply: "\(1796816500 + $i).000100", text: "agent of Bob\nbranch: `feat/many/\($i)`"}]}' >"$tmp/many.json"
NOW_CFG=$(cfg "$base_team")
rm -f "$NOW_DIR/slack.json" "$XDG_STATE_HOME/orgami/slack-read.json"
: >"$STUB_LOG"
STUB_HISTORY=$tmp/many.json collect many
check "replies: eight threads read, newest first" \
  "$(calls conversations.replies)/$(grep -o 'ts=17968160[0-9][0-9]' "$STUB_LOG" | head -1)" "8/ts=1796816009"
check "replies: the two left unread are said to be" \
  "$(jq -c '[.declarations[] | select(.replies_read.unread) | .ts]' <<<"$out")" '["1796816001.000100","1796816000.000100"]'

# --- a team's own labels ------------------------------------------------------------------

NOW_CFG=$(cfg "$(cat "$fx/team-labels.json")")
rm -f "$NOW_DIR/slack.json" "$XDG_STATE_HOME/orgami/slack-read.json"
STUB_HISTORY=$fx/history-labels.json collect labels
check "labels: exit 0" "$rc" 0
check "labels: the team's words replace the English ones" "$(jq -c '[.declarations[].ts]' <<<"$out")" '["1796816000.000100"]'
check "labels: ticket id and emoji ignored, spaced colon read" "$(decl 1796816000.000100 '.branches')" '["feat/labels/custom"]'
check "labels: the team's negation words" "$(decl 1796816000.000100 '.zone_paths')" '["lib/a/","lib/c/"]'
check "labels: the team's signature dropped" "$(decl 1796816000.000100 '.quoted.text | test("signed by")')" false
check "labels: the team's done reaction, skin tone and all" "$(jq -c '.counts.done' <<<"$out")" 1

# --- the setup check ---------------------------------------------------------------------

NOW_CFG=$(cfg "$base_team")
rm -f "$XDG_STATE_HOME/orgami/slack-read.json"
rc=0
msg=$( (set -euo pipefail; now_slack_check) 2>&1) || rc=$?
check "check: exit 0" "$rc" 0
has "check: names the workspace" "$msg" "token accepted for https://acme.slack.com/"
has "check: the channel read" "$msg" "C000TEST readable"
rc=0
msg=$( (set -euo pipefail; STUB_ERR=not_in_channel now_slack_check) 2>&1) || rc=$?
check "check: status 1 when Slack refuses" "$rc" 1
has "check: with the fix" "$msg" "invite the app"
hasnt "check: the token never printed" "$msg" "$token"

exit $fail
