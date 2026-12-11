#!/usr/bin/env bash
# `orgami now`: setup, refresh and view. Setup is the only writer of `.now`,
# so its refusals (unknown team keys, a regex that does not compile, a repo
# GitHub does not know) are what keep a bad team file out of every later view.
# The refresh is what must never lose a good reading: one failing source is an
# errors[] entry, every source failing, a join that cannot be written or a run
# past its deadline leave the previous file exactly as it was.
#
# Network-free: gh is a stub serving test/fixtures/now/cmd, the commands are
# reached through the same shim the dispatcher's case arm will be, and the
# detached refresh goes to a logging stub so it can be asserted.
set -euo pipefail

cd "$(dirname "${BASH_SOURCE[0]}")/.."
ROOT=$PWD
fx=$ROOT/test/fixtures/now/cmd

tmp=$(mktemp -d)
sleeper=""
cleanup() {
  [[ -z $sleeper ]] || kill "$sleeper" 2>/dev/null || true
  chmod -R u+rwx "$tmp" 2>/dev/null || true
  rm -rf "$tmp"
}
trap cleanup EXIT

export HOME="$tmp/home" ORGAMI_HOME="$tmp/orgami" XDG_STATE_HOME="$tmp/state"
export ORGAMI_NOW_EPOCH=1796817600 TZ=UTC # 2026-12-09 12:00 UTC
export GIT_CONFIG_NOSYSTEM=1 GIT_CONFIG_GLOBAL=/dev/null
unset ORGAMI_COMPANY GH_TOKEN GITHUB_TOKEN
mkdir -p "$HOME" "$ORGAMI_HOME" "$XDG_STATE_HOME" "$tmp/bin" "$tmp/work"
export GH_LOG="$tmp/gh.log" BG_LOG="$tmp/bg.log" FX="$fx"
: >"$GH_LOG"

fail=0
check() {
  if [[ $2 == "$3" ]]; then echo "ok   $1"; else
    echo "FAIL $1: expected '$3', got '$2'" >&2
    fail=1
  fi
}
has() {
  if grep -qF -- "$3" <<<"$2"; then echo "ok   $1"; else
    echo "FAIL $1: '$3' not in:" >&2
    echo "$2" >&2
    fail=1
  fi
}
hasnt() {
  if grep -qF -- "$3" <<<"$2"; then
    echo "FAIL $1: '$3' should not be in:" >&2
    echo "$2" >&2
    fail=1
  else echo "ok   $1"; fi
}

# --- stubs -------------------------------------------------------------------------

cat >"$tmp/bin/gh" <<'STUB'
#!/usr/bin/env bash
set -euo pipefail
echo "gh $*" >>"$GH_LOG"
has() { local a; for a in "${@:2}"; do [[ $a == $1 ]] && return 0; done; return 1; }
[[ -z ${GH_SLOW-} ]] || sleep "$GH_SLOW"
[[ -z ${GH_FAIL_ALL-} ]] || { echo "gh: HTTP 502: Bad Gateway" >&2; exit 1; }

case "$1 ${2-}" in
  "auth status") echo "  - Token scopes: 'gist', 'read:org', 'repo'"; exit 0 ;;
  "api user") [[ -z ${GH_NO_USER-} ]] || { echo "gh: HTTP 401" >&2; exit 1; }; echo alice; exit 0 ;;
  "api orgs/acme") echo acme; exit 0 ;;
  "api users/acme") echo Organization; exit 0 ;;
esac

if [[ $1 == api && $2 == repos/acme/* && $2 != */activity* && $2 != */compare/* ]]; then
  case ${2#repos/acme/} in
    shop | Shop | shop-old) echo shop ;;
    web) echo web ;;
    *) echo "gh: Not Found (HTTP 404)" >&2; exit 1 ;;
  esac
  exit 0
fi

if [[ $1 == api && $2 == graphql ]] && has 'query=@*/now.graphql' "$@"; then
  [[ -z ${BUDGET_LOG-} ]] || echo "${NOW_SOURCE_BUDGET-unset}" >>"$BUDGET_LOG"
  [[ -z ${GH_FAIL_PRS-} ]] || { echo "gh: HTTP 502: Bad Gateway" >&2; exit 1; }
  if [[ -n ${GH_PRS_UNREAD-} && "$*" == *"repo:acme/$GH_PRS_UNREAD"* ]]; then
    echo "gh: The listed users and repositories cannot be searched either because the resources do not exist or you do not have permission to view them." >&2
    exit 1
  fi
  jq --argjson n "${GH_PRS_COUNT:-3}" '.data.search.issueCount = $n' "$FX/search.json"
  exit 0
fi

if [[ $1 == api && $2 == graphql ]] && has 'query=@*/now_ci.graphql' "$@"; then
  [[ -z ${GH_LOCK_DIR-} ]] || chmod 500 "$GH_LOCK_DIR"
  [[ -z ${GH_FAIL_CI-} ]] || { echo "gh: HTTP 502: Bad Gateway" >&2; exit 1; }
  if has 'q=refs/heads/staging' "$@"; then cat "$FX/ci-staging.json"
  else echo '{"data": {"repository": {"defaultBranchRef": {"name": "main"}, "ref": null}}}'; fi
  exit 0
fi

# The branch probe: every branch exists with no pull request, and is 2, 3, 4
# commits ahead of trunks t0, t1, t2, so its base is the first trunk.
if [[ $1 == api && $2 == graphql ]]; then
  args=("$@") vars='{}'
  for ((i = 0; i < ${#args[@]}; i++)); do
    [[ ${args[i]} == -f ]] || continue
    kv=${args[i + 1]}
    [[ ${kv%%=*} != query ]] || continue
    vars=$(jq -c --arg k "${kv%%=*}" --arg v "${kv#*=}" '. + {($k): $v}' <<<"$vars")
  done
  jq -n --argjson v "$vars" '
    [$v | keys[] | select(test("^b[0-9]+$"))] as $bs
    | [$v | keys[] | select(test("^t[0-9]+$"))] as $ts
    | {data: {repository: ([$bs[] as $b
        | {key: $b, value: {target: {oid: "abc"}, associatedPullRequests: {nodes: []}}},
          ($ts[] as $t | {key: "\($b)_\($t)",
                          value: {compare: {aheadBy: (($t | ltrimstr("t") | tonumber) + 2), behindBy: 1, status: "DIVERGED"}}})]
        | from_entries)}}'
  exit 0
fi

if [[ $1 == api && $2 == -i ]]; then
  [[ -z ${GH_FAIL_BRANCHES-} ]] || { echo "gh: Not Found (HTTP 404)" >&2; exit 1; }
  printf 'HTTP/2.0 200 OK\r\nContent-Type: application/json\r\n\r\n'
  cat "$FX/activity.json"
  exit 0
fi

if [[ $1 == api && $2 == repos/acme/*/compare/* ]]; then
  cat "$FX/compare.json"
  exit 0
fi

echo "gh stub: unexpected call: $*" >&2
exit 1
STUB

# The shim is the dispatcher's case arm. ORGAMI_BIN_STUB stands in for the
# dispatcher where a detached refresh is only to be seen, not run; TEST_ROOT
# points at a copy of the tree that has a Slack reader.
cat >"$tmp/bin/orgami" <<EOF
#!/usr/bin/env bash
set -euo pipefail
ROOT=\${TEST_ROOT:-$ROOT} ORGAMI_BIN=\${ORGAMI_BIN_STUB:-\$0}
source "\$ROOT/lib/common.sh"
c=\$1; shift; source "\$ROOT/lib/\$c.sh"; "cmd_\$c" "\$@"
EOF
cat >"$tmp/bin/orgami-bg" <<'EOF'
#!/usr/bin/env bash
echo "${ORGAMI_COMPANY-} $*" >>"$BG_LOG"
EOF
chmod +x "$tmp/bin/gh" "$tmp/bin/orgami" "$tmp/bin/orgami-bg"
export PATH="$tmp/bin:$PATH"

# run <args...> — out (stdout), err (stderr), rc. From a directory with no git
# remote, so the company is the default one.
run() {
  rc=0
  out=$(cd "$tmp/work" && orgami "$@" 2>"$tmp/err") || rc=$?
  err=$(cat "$tmp/err")
}

mode() { stat -c %a "$1" 2>/dev/null || stat -f %Lp "$1"; }

bg_lines() { if [[ -f $BG_LOG ]]; then wc -l <"$BG_LOG" | tr -d ' '; else echo 0; fi; }
# wait_bg <n> — until the logging stub has n lines, at most 5 s: detach returns
# before the detached command has run.
wait_bg() {
  local i
  for ((i = 0; i < 50; i++)); do
    [[ $(bg_lines) -ge $1 ]] && return 0
    sleep 0.1
  done
  return 1
}

company() {
  mkdir -p "$ORGAMI_HOME/$1"
  jq -n --arg c "$1" --arg o "$2" '{company: $c, org: $o}' >"$ORGAMI_HOME/$1/config.json"
}
company acme acme
echo '{"default": "acme"}' >"$ORGAMI_HOME/config.json"
cfg_of() { jq -c "$1" "$ORGAMI_HOME/${2:-acme}/config.json"; }
NOW=$ORGAMI_HOME/acme/cache/now

# --- not set up --------------------------------------------------------------------

run now
check "not set up: exits 1" "$rc" 1
has "not set up: names the setup command" "$err" "orgami now is not set up for acme — run: orgami now --setup --repos <repo>"
run now --refresh
check "not set up: refresh exits 1" "$rc" 1
has "not set up: refresh names the setup command" "$err" "orgami now --setup --repos <repo>"

run now --repos shop
check "a setup flag without --setup is refused" "$rc" 1
has "it names the flag" "$err" "--repos goes with --setup"

# --- setup with flags ----------------------------------------------------------------

mkdir -p "$HOME/code/shop"
run now --setup --repos shop-old --trunks staging,main --checkout 'shop=~/code/shop' --window-hours 24
check "setup: exits 0" "$rc" 0
check "setup: repo stored under its canonical name" "$(cfg_of '.now.repos')" '["shop"]'
check "setup: the typed name becomes an alias" "$(cfg_of '.now.aliases')" '{"shop-old":"shop"}'
check "setup: trunks" "$(cfg_of '.now.trunks')" '["staging","main"]'
check "setup: window" "$(cfg_of '.now.window_hours')" 24
check "setup: checkout kept with ~" "$(cfg_of '.now.checkouts.shop')" '"~/code/shop"'
check "setup: me from gh api user" "$(cfg_of '.now.me')" '"alice"'
has "setup: resolved through gh api repos" "$(cat "$GH_LOG")" "gh api repos/acme/shop-old --jq .name"
has "setup: prints the next command" "$out" "next: orgami now --refresh"
has "setup: prints the Codex line" "$out" "codex mcp add orgami -- orgami mcp"
has "setup: summary names the alias" "$out" "shop-old → shop"

check "checkout: ~ expanded" "$(ORGAMI_COMPANY=acme bash -c "ROOT=$ROOT; source lib/common.sh; source lib/now.sh; now_load; now_checkout shop")" "$HOME/code/shop"
check "canonical repo through an alias" "$(ORGAMI_COMPANY=acme bash -c "ROOT=$ROOT; source lib/common.sh; source lib/now.sh; now_load; now_canonical_repo SHOP-OLD")" "shop"
check "canonical repo: unknown is status 1" "$(ORGAMI_COMPANY=acme bash -c "ROOT=$ROOT; source lib/common.sh; source lib/now.sh; now_load; now_canonical_repo nope || echo 1")" "1"

: >"$GH_LOG"
run now --setup --me bob
check "setup again: stored repo not resolved again" "$(grep -c 'repos/acme' "$GH_LOG" || true)" 0
check "setup again: --me" "$(cfg_of '.now.me')" '"bob"'
check "setup again: trunks kept" "$(cfg_of '.now.trunks')" '["staging","main"]'

run now --setup --repos nope
check "setup: a repo GitHub does not know is refused" "$rc" 1
has "setup: with gh's reason" "$err" "cannot read acme/nope on GitHub (Not Found (HTTP 404))"
check "setup: refused leaves the config" "$(cfg_of '.now.repos')" '["shop"]'

run now --setup --checkout 'web=/tmp'
check "setup: checkout of an unwatched repo refused" "$rc" 1
has "setup: says so, and how to add it" "$err" "not a watched repository — add it with --repos web"
run now --setup --checkout "shop=$tmp/nowhere"
check "setup: checkout of a missing dir refused" "$rc" 1

# --- setup from a team file ----------------------------------------------------------

bad() {
  printf '%s' "$2" >"$tmp/team-bad.json"
  run now --setup --from "$tmp/team-bad.json"
  check "--from refuses $1: exit" "$rc" 1
  has "--from refuses $1: names it" "$err" "$3"
}
before=$(cfg_of '.now')
bad "an unknown key" '{"repos": ["shop"], "colour": "red"}' 'unknown key "colour"'
bad "a bad branch regex" '{"zone_from_branch": "(["}' "zone_from_branch is not a regular expression"
bad "a bad kind regex" '{"kinds": {"port": ["*port"]}}' 'kinds.port: "*port" is not a regular expression'
bad "an unknown kind" '{"kinds": {"hotfix": ["^hf/"]}}' "unknown key kinds.hotfix"
bad "a machine key" '{"me": "alice"}' "me is set per machine"
bad "a checkouts key" '{"checkouts": {"shop": "/x"}}' "checkouts is set per machine"
bad "a token" '{"slack": {"channel": "C000TEST", "token": "xoxb-1"}}' "a token never goes in the team file"
bad "a token pasted as token_env" '{"slack": {"channel": "C000TEST", "token_env": "xoxb-1-SLACK"}}' \
  "a token never goes in the team file"
bad "a token pasted as token_file" '{"slack": {"channel": "C000TEST", "token_file": "xoxp-2-slack"}}' \
  "a token never goes in the team file"
bad "a token under any key" '{"labels": {"agent": ["xoxe-3"]}}' "a token never goes in the team file"
bad "a bad repo name" '{"repos": ["shop; rm"]}' "'shop; rm' is not a GitHub repository name"
bad "a bad alias" '{"aliases": {"old shop": "shop"}}' "'old shop' is not a GitHub repository name"
bad "a wrong type" '{"window_hours": "48"}' "window_hours must be a whole number"
bad "not an object" '["shop"]' "not a JSON object"
bad "an empty trunk list" '{"trunks": []}' "trunks must be a list of at least one branch name"
bad "a token variable that is not Slack's" '{"slack": {"channel": "C000TEST", "token_env": "GITHUB_TOKEN"}}' \
  "slack.token_env must name a variable with SLACK in its name"
bad "a token file that is not Slack's" '{"slack": {"channel": "C000TEST", "token_file": "~/.config/gh/hosts.yml"}}' \
  "slack.token_file must name a file with slack in its name"
check "--from: a refused file leaves the config" "$(cfg_of '.now')" "$before"

run now --setup --from "$fx/team.json"
check "--from: exits 0" "$rc" 0
check "--from: repos resolved" "$(cfg_of '.now.repos')" '["shop"]'
check "--from: aliases from the canonical name" "$(cfg_of '.now.aliases')" '{"shop-old":"shop"}'
check "--from: team keys replaced" "$(cfg_of '.now.trunks')" '["staging","main","dev"]'
check "--from: machine keys kept (me)" "$(cfg_of '.now.me')" '"bob"'
check "--from: machine keys kept (checkouts)" "$(cfg_of '.now.checkouts')" '{"shop":"~/code/shop"}'
check "--from: zones imported" "$(cfg_of '.now.zones[0].name')" '"rbac registry"'

jq '.trunks = ["main"] | del(.zones)' "$fx/team.json" >"$tmp/team2.json"
# now.publish has no flag; whoever set it by hand keeps it through a re-import.
jq '.now.publish = true' "$ORGAMI_HOME/acme/config.json" >"$tmp/cfg.json" && mv "$tmp/cfg.json" "$ORGAMI_HOME/acme/config.json"
run now --setup --from "$tmp/team2.json" --me alice
check "re-import: publish kept" "$(cfg_of '.now.publish')" true
check "re-import: trunks replaced" "$(cfg_of '.now.trunks')" '["main"]'
check "re-import: a key the file dropped is gone" "$(cfg_of '.now.zones')" null
check "re-import: checkouts kept" "$(cfg_of '.now.checkouts.shop')" '"~/code/shop"'
check "re-import: --me applied" "$(cfg_of '.now.me')" '"alice"'
run now --setup --from "$fx/team.json"
check "back to the full team file" "$rc" 0

# --- empty repos ----------------------------------------------------------------------

company two acme
mkdir -p "$ORGAMI_HOME/two/map"
echo '[{"name": "shop"}, {"name": "web"}]' >"$ORGAMI_HOME/two/map/repos.json"
rc=0
out=$(cd "$tmp/work" && ORGAMI_COMPANY=two orgami now --setup --me alice 2>"$tmp/err") || rc=$?
check "empty repos, two mapped: exit 1" "$rc" 1
has "empty repos, two mapped: names --repos" "$(cat "$tmp/err")" "now.repos is empty — run: orgami now --setup --repos <repo,…>"

company one acme
mkdir -p "$ORGAMI_HOME/one/map"
echo '[{"name": "shop"}]' >"$ORGAMI_HOME/one/map/repos.json"
rc=0
out=$(cd "$tmp/work" && ORGAMI_COMPANY=one orgami now --setup --me alice 2>"$tmp/err") || rc=$?
check "empty repos, one mapped: exit 0" "$rc" 0
check "empty repos, one mapped: the map's repo is used" \
  "$(ORGAMI_COMPANY=one bash -c "ROOT=$ROOT; source lib/common.sh; source lib/now.sh; now_load; now_repos")" '["shop"]'
rc=0
out=$(cd "$tmp/work" && ORGAMI_COMPANY=one orgami now --setup --checkout "shop=$HOME/code/shop" 2>"$tmp/err") || rc=$?
check "empty repos, one mapped: --checkout of the map's repo accepted" "$rc" 0
check "empty repos, one mapped: the checkout stored" "$(cfg_of '.now.checkouts.shop' one)" "\"$HOME/code/shop\""
check "empty repos, one mapped: repos still unset" "$(cfg_of '.now.repos' one)" null
rc=0
out=$(cd "$tmp/work" && ORGAMI_COMPANY=one orgami now --setup --checkout "web=$HOME/code/shop" 2>"$tmp/err") || rc=$?
check "empty repos, one mapped: another repo's checkout refused" "$rc" 1

# --mine with no login: refused, never an empty "nothing found".
company solo acme
mkdir -p "$ORGAMI_HOME/solo/map"
echo '[{"name": "shop"}]' >"$ORGAMI_HOME/solo/map/repos.json"
rc=0
out=$(cd "$tmp/work" && GH_NO_USER=1 ORGAMI_COMPANY=solo orgami now --setup 2>"$tmp/err") || rc=$?
check "no login: setup still exits 0" "$rc" 0
check "no login: me unset" "$(cfg_of '.now.me' solo)" null
rc=0
out=$(cd "$tmp/work" && ORGAMI_COMPANY=solo orgami now --mine 2>"$tmp/err") || rc=$?
check "--mine with no login: exit 1" "$rc" 1
has "--mine with no login: names the setup flag" "$(cat "$tmp/err")" "--mine needs your GitHub login — run: orgami now --setup --me <login>"
hasnt "--mine with no login: no nothing-found line" "$out" "nothing found"

# --- picking the company -----------------------------------------------------------------

pick() { bash -c "ROOT=$ROOT; source lib/common.sh; source lib/now.sh; unset ORGAMI_COMPANY; now_pick_company $1 $2 && echo \$ORGAMI_COMPANY"; }
check "pick: the company watching the repo wins" "$(pick shop-old acme)" "acme"
check "pick: else the one whose map holds it" "$(pick web acme)" "two"
check "pick: else the first with that org" "$(pick other acme)" "acme"
check "pick: no company with that org" "$(pick shop nobody || echo none)" "none"

# --- refresh ----------------------------------------------------------------------------

run now
check "no reading: exit 1" "$rc" 1
has "no reading: names --refresh" "$err" "no reading yet — run: orgami now --refresh"

: >"$GH_LOG"
run now --refresh
check "refresh: exits 0" "$rc" 0
check "refresh: cache dir is 700" "$(mode "$NOW")" 700
check "refresh: now.json is 600" "$(mode "$NOW/now.json")" 600
check "refresh: generated_epoch is the clock" "$(jq .generated_epoch "$NOW/now.json")" "$ORGAMI_NOW_EPOCH"
check "refresh: window since" "$(jq -r .window.since "$NOW/now.json")" "2026-12-07T12:00:00Z"
check "refresh: PRs and the pushed branch" "$(jq -c '[.work[].id] | sort' "$NOW/now.json")" \
  '["branch:shop:fix/sav/csv","pr:shop#101","pr:shop#102","pr:shop#103"]'
check "refresh: the branch compared against staging" "$(jq -r '.work[] | select(.type == "branch") | .base' "$NOW/now.json")" staging
check "refresh: the trunk CI" "$(jq -c '[.trunks[] | [.branch, .state]]' "$NOW/now.json")" '[["staging","green"]]'
check "refresh: no errors" "$(jq -c .errors "$NOW/now.json")" '[]'
check "refresh: sources ok" "$(jq -c '[.sources.prs.ok, .sources.branches.ok, .sources.ci.ok]' "$NOW/now.json")" '[true,true,true]'
check "refresh: no lock left" "$([[ -e $NOW/.lock ]] && echo held || echo free)" free
check "refresh: no work dir left" "$(find "$NOW" -maxdepth 1 -name '.collect.*' | wc -l | tr -d ' ')" 0
has "refresh: prints the view" "$out" "shop: 3 open PRs, 1 branch pushed since 7 Dec 12:00 with no PR"
has "refresh: groups by branch zone" "$out" "sav  (3 in flight"
has "refresh: the trunk line" "$out" "staging  green at 4d5e6f7"
has "refresh: display names from people" "$out" "Bob"

run now --refresh --quiet
check "refresh --quiet: prints nothing" "$out" ""

cp "$NOW/now.json" "$tmp/good.json"

# One failing source: an errors[] entry, the rest of the reading written.
GH_FAIL_CI=1 run now --refresh
check "one failing source: exit 0" "$rc" 0
check "one failing source: errors[]" "$(jq -c '[.errors[] | .source]' "$NOW/now.json")" '["ci shop"]'
has "one failing source: the reason kept" "$(jq -r '.errors[0].message' "$NOW/now.json")" "HTTP 502"
check "one failing source: ci not ok" "$(jq .sources.ci.ok "$NOW/now.json")" false
check "one failing source: the PRs still there" "$(jq '[.work[] | select(.type == "pr")] | length' "$NOW/now.json")" 3
has "one failing source: said in the view" "$out" "not read this time: ci shop:"

GH_FAIL_PRS=1 run now --refresh --quiet
check "PR search failing: errors[] names prs" "$(jq -c '[.errors[] | .source]' "$NOW/now.json")" '["prs"]'
check "PR search failing: prs not ok" "$(jq .sources.prs.ok "$NOW/now.json")" false

# A repository GitHub refuses to search is unread on its own: an errors[]
# entry naming it, its count unknown, the other repository's PRs kept.
cp "$ORGAMI_HOME/acme/config.json" "$tmp/cfg-before.json"
jq '.now.repos += ["web"]' "$tmp/cfg-before.json" >"$ORGAMI_HOME/acme/config.json"
GH_PRS_UNREAD=web run now --refresh --json
check "unsearchable repo: exit 0" "$rc" 0
check "unsearchable repo: errors[] names it" "$(jq -c '[.errors[] | select(.source | startswith("prs")) | .source]' "$NOW/now.json")" '["prs web"]'
has "unsearchable repo: with what to check" "$(jq -r '.errors[] | select(.source == "prs web") | .message' "$NOW/now.json")" \
  "GitHub cannot search acme/web (deleted, renamed or SSO) — check now.repos"
check "unsearchable repo: listed in sources.prs" "$(jq -c '.sources.prs | [.ok, .unreadable]' "$NOW/now.json")" '[true,["web"]]'
check "unsearchable repo: only its count is unknown" "$(jq -c '[.header.repos[] | [.repo, .prs]]' <<<"$out")" '[["shop",3],["web",null]]'
cp "$tmp/cfg-before.json" "$ORGAMI_HOME/acme/config.json"

GH_PRS_COUNT=1500 run now --refresh
check "PR search cut: sources.prs.truncated" "$(jq .sources.prs.truncated "$NOW/now.json")" true
has "PR search cut: said in the view" "$out" "The open-PR search matched more than GitHub returns; some open PRs are missing."
run now --refresh
check "PR search whole: not truncated" "$(jq .sources.prs.truncated "$NOW/now.json")" false
hasnt "PR search whole: nothing said" "$out" "open-PR search matched"

# Each source's budget is the refresh's --timeout less 15 s, never under 10.
export BUDGET_LOG=$tmp/budget.log
: >"$BUDGET_LOG"
run now --refresh --quiet --timeout 30
run now --refresh --quiet --timeout 12
run now --refresh --quiet
check "source budget: from --timeout, floor 10, default 45" "$(tr '\n' ' ' <"$BUDGET_LOG")" "15 10 45 "
unset BUDGET_LOG
run now --setup --timeout 5
check "--timeout with --setup: refused" "$rc" 1
has "--timeout with --setup: names both" "$err" "--timeout does not go with --setup"

# Every source failing: nothing newer than the cache, so the cache stays.
cp "$tmp/good.json" "$NOW/now.json"
GH_FAIL_ALL=1 run now --refresh
check "all failing: exit 1" "$rc" 1
has "all failing: says the previous reading stays" "$err" "the previous reading stays"
has "all failing: with the reasons" "$err" "ci shop:"
check "all failing: the previous file is untouched" "$(cmp -s "$tmp/good.json" "$NOW/now.json" && echo same)" same

# The join cannot be written (the cache dir turns read-only under it): the
# previous file stays. Root writes anywhere, so there it proves nothing.
if [[ $(id -u) != 0 ]]; then
  GH_LOCK_DIR=$NOW run now --refresh
  chmod 700 "$NOW"
  check "failed join: exit 1" "$rc" 1
  has "failed join: says the previous reading stays" "$err" "the previous reading stays"
  check "failed join: the previous file is untouched" "$(cmp -s "$tmp/good.json" "$NOW/now.json" && echo same)" same
  # The read-only dir also kept the deadline flag from being removed.
  rm -rf "$NOW"/.collect.* "$NOW"/.deadline.* "$NOW/.lock"
fi

# The deadline: the collection is killed, the reading stays, the lock goes.
start=$(date +%s)
GH_SLOW=7 run now --refresh --timeout 1
check "timeout: exit 1" "$rc" 1
has "timeout: says so" "$err" "refresh timed out after 1 s — the previous reading stays"
check "timeout: the previous file is untouched" "$(cmp -s "$tmp/good.json" "$NOW/now.json" && echo same)" same
check "timeout: no lock left" "$([[ -e $NOW/.lock ]] && echo held || echo free)" free
check "timeout: returned within the deadline" "$((($(date +%s) - start) < 6))" 1
sleep 0.5
check "timeout: no work dir left" "$(find "$NOW" -maxdepth 1 -name '.collect.*' | wc -l | tr -d ' ')" 0
check "timeout: no stub still sleeping" "$(pgrep -f '^sleep 7$' >/dev/null && echo yes || echo no)" no

# A refresh stopped by TERM ends its deadline's watchdog too: no sleep left
# running to the deadline, no flag file, no lock. Odd durations, so a
# sleep of another test running at the same time is never counted.
GH_SLOW=13 bash -c 'cd "$1" && exec orgami now --refresh --timeout 29' _ "$tmp/work" >/dev/null 2>&1 &
victim=$!
for ((i = 0; i < 50; i++)); do
  [[ -d $NOW/.lock ]] && pgrep -f '^sleep 13$' >/dev/null && break
  sleep 0.1
done
kill -TERM "$victim" 2>/dev/null || true
wait "$victim" 2>/dev/null || true
sleep 0.5
check "aborted refresh: no watchdog sleep left" "$(pgrep -f '^sleep 29$' >/dev/null && echo yes || echo no)" no
check "aborted refresh: no collection left" "$(pgrep -f '^sleep 13$' >/dev/null && echo yes || echo no)" no
check "aborted refresh: no deadline flag left" "$(find "$NOW" -maxdepth 1 -name '.deadline.*' | wc -l | tr -d ' ')" 0
check "aborted refresh: no lock left" "$([[ -e $NOW/.lock ]] && echo held || echo free)" free
check "aborted refresh: the previous file is untouched" "$(cmp -s "$tmp/good.json" "$NOW/now.json" && echo same)" same
rm -rf "$NOW"/.collect.*

# --- lock ------------------------------------------------------------------------------

sleep 300 &
sleeper=$!
mkdir "$NOW/.lock"
echo "$sleeper" >"$NOW/.lock/pid"
echo "$ORGAMI_NOW_EPOCH" >"$NOW/.lock/started"
start=$(date +%s)
: >"$GH_LOG"
run now --refresh --timeout 2
check "lock held: exit 1 once the timeout passes" "$rc" 1
has "lock held: says it waited" "$err" "a refresh is still running for acme after 2 s — the previous reading stays"
check "lock held: waited for it" "$((($(date +%s) - start) >= 2))" 1
check "lock held: kept" "$(cat "$NOW/.lock/pid")" "$sleeper"
check "lock held: collected nothing itself" "$(grep -c 'graphql' "$GH_LOG" || true)" 0

# The other refresh lets go while this one waits, having written a reading:
# that reading is the answer.
(sleep 1.5 && cp "$tmp/good.json" "$NOW/.landed" && mv "$NOW/.landed" "$NOW/now.json" && rm -rf "$NOW/.lock") &
waiter=$!
run now --refresh --timeout 20
wait "$waiter" || true
check "lock let go: exit 0" "$rc" 0
has "lock let go: prints the reading" "$out" "reading"
has "lock let go: said it waited" "$err" "waiting up to 20 s for its reading"
check "lock let go: collected nothing itself" "$(grep -c 'graphql' "$GH_LOG" || true)" 0

# Letting go with nothing written is a refresh that failed, not an answer.
mkdir "$NOW/.lock"
sleep 300 &
sleeper2=$!
echo "$sleeper2" >"$NOW/.lock/pid"
echo "$ORGAMI_NOW_EPOCH" >"$NOW/.lock/started"
(sleep 1.5 && rm -rf "$NOW/.lock") &
waiter=$!
run now --refresh --timeout 20
wait "$waiter" || true
kill "$sleeper2" 2>/dev/null || true
check "lock let go, nothing written: exit 1" "$rc" 1
has "lock let go, nothing written: says so" "$err" "ended without writing a reading"
mkdir "$NOW/.lock"
echo "$sleeper" >"$NOW/.lock/pid"
echo "$ORGAMI_NOW_EPOCH" >"$NOW/.lock/started"

echo $((ORGAMI_NOW_EPOCH - 200)) >"$NOW/.lock/started"
run now --refresh --quiet
check "lock over 120 s old: taken over" "$rc" 0
check "lock over 120 s old: released after" "$([[ -e $NOW/.lock ]] && echo held || echo free)" free

# A lock that records its deadline is held until then, however old: a refresh
# under --timeout 300 is still working at 200 s.
mkdir "$NOW/.lock"
echo "$sleeper" >"$NOW/.lock/pid"
echo $((ORGAMI_NOW_EPOCH - 200)) >"$NOW/.lock/started"
echo $((ORGAMI_NOW_EPOCH + 130)) >"$NOW/.lock/until"
run now --refresh --quiet --timeout 1
check "lock with a deadline ahead: held past 120 s" "$rc" 1
has "lock with a deadline ahead: says a refresh is running" "$err" "a refresh is still running"
echo $((ORGAMI_NOW_EPOCH - 1)) >"$NOW/.lock/until"
run now --refresh --quiet
check "lock past its deadline: taken over" "$rc" 0

check "lock written with its deadline" "$(ORGAMI_COMPANY=acme bash -c "ROOT=$ROOT; source lib/common.sh; source lib/now.sh; now_load; rm -rf \$NOW_DIR/.lock; _now_lock_take 300; cat \$NOW_DIR/.lock/until; rm -rf \$NOW_DIR/.lock")" $((ORGAMI_NOW_EPOCH + 330))
rm -rf "$NOW/.lock"

kill "$sleeper" 2>/dev/null || true
wait "$sleeper" 2>/dev/null || true
mkdir "$NOW/.lock"
echo "$sleeper" >"$NOW/.lock/pid"
echo "$ORGAMI_NOW_EPOCH" >"$NOW/.lock/started"
sleeper=""
run now --refresh --quiet
check "lock of a dead pid: taken over" "$rc" 0

# --- background ------------------------------------------------------------------------

export ORGAMI_BIN_STUB=$tmp/bin/orgami-bg
rm -f "$NOW/last-refresh" "$BG_LOG"
run now --refresh --background
check "background: returns 0" "$rc" 0
check "background: returns at once with nothing on stdout" "$out" ""
wait_bg 1 || true
check "background: one detached refresh" "$(bg_lines)" 1
check "background: the refresh it starts" "$(cat "$BG_LOG")" "acme now --refresh --quiet"
check "background: stamp written" "$(cat "$NOW/last-refresh")" "$ORGAMI_NOW_EPOCH"
check "background: refresh.log is 600" "$(mode "$NOW/refresh.log")" 600

run now --refresh --background
sleep 0.3
check "background: a second within 60 s starts nothing" "$(bg_lines)" 1
ORGAMI_NOW_EPOCH=$((ORGAMI_NOW_EPOCH + 59)) run now --refresh --background
sleep 0.3
check "background: still nothing at 59 s" "$(bg_lines)" 1

sleep 300 &
sleeper=$!
mkdir "$NOW/.lock"
echo "$sleeper" >"$NOW/.lock/pid"
echo $((ORGAMI_NOW_EPOCH + 61)) >"$NOW/.lock/started"
ORGAMI_NOW_EPOCH=$((ORGAMI_NOW_EPOCH + 61)) run now --refresh --background
sleep 0.3
check "background: nothing while the lock is held" "$(bg_lines)" 1
kill "$sleeper" 2>/dev/null || true
wait "$sleeper" 2>/dev/null || true
sleeper=""
rm -rf "$NOW/.lock"

ORGAMI_NOW_EPOCH=$((ORGAMI_NOW_EPOCH + 61)) run now --refresh --background
wait_bg 2 || true
check "background: again after 60 s" "$(bg_lines)" 2

# --- view -------------------------------------------------------------------------------

rm -f "$NOW/last-refresh" "$BG_LOG"
cp "$tmp/good.json" "$NOW/now.json"
run now
check "view: exit 0" "$rc" 0
has "view: age first" "$(head -2 <<<"$out")" "reading under a minute old, from GitHub."
has "view: says what it cannot see" "$out" "Work that was never pushed is not visible."
sleep 0.3
check "view: a fresh reading starts no refresh" "$(bg_lines)" 0

ORGAMI_NOW_EPOCH=$((ORGAMI_NOW_EPOCH + 3600)) run now
check "stale view: exit 0" "$rc" 0
has "stale view: prints its age" "$out" "reading 1 h old (older than 10 min)"
has "stale view: still prints the reading" "$out" "staging  green at 4d5e6f7"
wait_bg 1 || true
check "stale view: starts a background refresh" "$(bg_lines)" 1

run now --json
check "--json: valid JSON with text" "$(jq -r '.text | type' <<<"$out")" string
has "--json: text is the text view" "$(jq -r .text <<<"$out")" "shop: 3 open PRs"
check "--json: groups" "$(jq -r '[.groups[].zone] | join(",")' <<<"$out")" "sav,store"

run now --mine --json
check "--mine: only my own work" "$(jq -c '[.groups[].work[].number, .others[][].number]' <<<"$out")" '[103]'
run now --zone store --json
check "--zone: filters" "$(jq -c '.header.filters.zone' <<<"$out")" '"store"'
run now --repo shop-old --json
check "--repo: resolved through the alias" "$(jq -r '.header.filters.repo' <<<"$out")" shop
run now --repo nope
check "--repo: unknown refused" "$rc" 1

# Learned people (the Slack reader's) name work the config does not.
echo '[{"login": "carol", "name": "Carol C", "slack": "U000C"}]' >"$NOW/people.json"
run now
has "people: learned names used" "$out" "Carol C"

unset ORGAMI_BIN_STUB

# --- commit log from a checkout ---------------------------------------------------------

co=$HOME/code/shop
(
  cd "$co"
  git init -q .
  export GIT_AUTHOR_NAME=a GIT_AUTHOR_EMAIL=alice@example.com GIT_COMMITTER_NAME=a GIT_COMMITTER_EMAIL=alice@example.com
  for n in 1 2 3; do
    echo "$n" >"f$n.txt"
    git add "f$n.txt"
    GIT_AUTHOR_DATE="@$((ORGAMI_NOW_EPOCH - 3600 * n)) +0000" GIT_COMMITTER_DATE="@$((ORGAMI_NOW_EPOCH - 3600 * n)) +0000" \
      git commit -q -m "c$n"
  done
  git update-ref refs/remotes/origin/staging HEAD
)
# A log temp a killed refresh left behind is swept; a young one is not.
: >"$NOW/.log.stale1"
touch -t 202001010000 "$NOW/.log.stale1"
: >"$NOW/.log.young1"
# git, wrapped to record the TMPDIR each call sees: the commit log's scratch
# files must land in the work dir the collection's traps remove, or a deadline
# firing mid-log leaves a git log dump in the system temp dir.
mkdir -p "$tmp/gitwrap"
printf '#!/usr/bin/env bash\n[[ " $* " != *" log "* ]] || echo "${TMPDIR-}" >>"%s"\nexec %q "$@"\n' \
  "$tmp/tmpdirs.log" "$(command -v git)" >"$tmp/gitwrap/git"
chmod +x "$tmp/gitwrap/git"
PATH="$tmp/gitwrap:$PATH" run now --refresh --quiet
check "log: refresh exits 0" "$rc" 0
check "log: git log ran during the refresh" "$([[ -s $tmp/tmpdirs.log ]] && echo yes)" yes
check "log: every temp file goes in the work dir the traps remove" \
  "$(grep -cv "^$NOW/\.collect\." "$tmp/tmpdirs.log" || true)" 0
check "log: an old .log temp swept" "$([[ -e $NOW/.log.stale1 ]] && echo kept || echo gone)" gone
check "log: a young .log temp kept" "$([[ -e $NOW/.log.young1 ]] && echo kept || echo gone)" kept
rm -f "$NOW/.log.young1"
check "log: the trunk log written" "$([[ -s $NOW/log-shop-staging.tsv ]] && echo yes)" yes
check "log: its span in the reading" "$(jq -c '.sources.log.shop.staging.commits' "$NOW/now.json")" 3
check "log: hot set in the reading" "$(jq -c '.hot.shop' "$NOW/now.json")" '[]'
check "log: files 600" "$(mode "$NOW/log-shop-staging.tsv")" 600

# --- Slack seam (phase 2) ---------------------------------------------------------------

mkdir -p "$tmp/root"
cp -R "$ROOT/lib" "$ROOT/bin" "$tmp/root/"
cat >"$tmp/root/lib/slack.sh" <<'EOF'
# shellcheck shell=bash
now_slack_check() { echo "slack check" >>"$GH_LOG"; }
now_collect_slack() {
  [[ -z ${SLACK_FAIL-} ]] || { echo "slack: channel_not_found — check now.slack.channel" >&2; return 1; }
  [[ -z ${SLACK_EMPTY-} ]] || { : >"$1/slack.json"; return 0; }
  if [[ -n ${SLACK_REUSED-} ]]; then
    jq -n --argjson e "$((ORGAMI_NOW_EPOCH - SLACK_REUSED))" '{ok: true, reused: true, read_epoch: $e, channel: "C000TEST",
      declarations: [], people_learned: []}' >"$1/slack.json"
    return 0
  fi
  if [[ -n ${SLACK_PEOPLE-} ]]; then
    jq -n --argjson p "$SLACK_PEOPLE" '{ok: true, channel: "C000TEST", declarations: [], people_learned: $p}' >"$1/slack.json"
    return 0
  fi
  jq -n '{ok: true, read_at: "2026-12-09T11:59:00Z", channel: "C000TEST", calls: 1, backoff_until: null,
          declarations: [{id: "d1", url: "https://acme.slack.com/archives/C000TEST/p1796800000000100",
                          epoch: 1796800000, branches: ["fix/sav/csv"],
                          quoted: {author: "carol", date: "2026-12-09T07:06:40Z", text: "on the csv export"}}],
          people_learned: [{login: "carol", slack: "U000C"}]}' >"$1/slack.json"
}
EOF
jq '.slack = {channel: "C000TEST", token_env: "TEST_SLACK_TOKEN"}' "$fx/team.json" >"$tmp/team-slack.json"
: >"$GH_LOG"
TEST_ROOT=$tmp/root run now --setup --from "$tmp/team-slack.json"
check "slack: setup exits 0" "$rc" 0
check "slack: setup calls now_slack_check" "$(grep -c 'slack check' "$GH_LOG")" 1
check "slack: block stored" "$(cfg_of '.now.slack.channel')" '"C000TEST"'
has "slack: setup says which variable is sent to Slack" "$out" '$TEST_SLACK_TOKEN, sent to slack.com'

rm -f "$NOW/people.json"
TEST_ROOT=$tmp/root run now --refresh --quiet
check "slack: refresh exits 0" "$rc" 0
check "slack: declarations merged" "$(jq -c '[.declarations[].id]' "$NOW/now.json")" '["d1"]'
check "slack: sources.slack" "$(jq -c '.sources.slack | [.ok, .channel, has("declarations")]' "$NOW/now.json")" '[true,"C000TEST",false]'
check "slack: people learned" "$(jq -c '[.[] | [.login, .slack]]' "$NOW/people.json")" '[["carol","U000C"]]'
check "slack: people.json is 600" "$(mode "$NOW/people.json")" 600
run now --json
check "slack: the declaration joins the branch" \
  "$(jq -c '[.groups[].work[] | select(.branch == "fix/sav/csv") | .declarations] | .[0]' <<<"$out")" '["d1"]'

SLACK_FAIL=1 TEST_ROOT=$tmp/root run now --refresh --quiet
check "slack failing: the rest is written" "$rc" 0
check "slack failing: errors[] names slack" "$(jq -c '[.errors[].source]' "$NOW/now.json")" '["slack"]'
has "slack failing: with its reason" "$(jq -r '.errors[0].message' "$NOW/now.json")" "channel_not_found"

# A read reused from an earlier refresh is not an error: the view says how
# old it is instead.
SLACK_REUSED=300 TEST_ROOT=$tmp/root run now --refresh
check "slack reused: exit 0" "$rc" 0
check "slack reused: no errors[] entry" "$(jq -c '.errors' "$NOW/now.json")" '[]'
check "slack reused: carried in sources.slack" "$(jq -c '.sources.slack | [.reused, .read_epoch]' "$NOW/now.json")" "[true,$((ORGAMI_NOW_EPOCH - 300))]"
has "slack reused: the view says how old" "$out" "Slack read 5 min ago."
hasnt "slack reused: not called unread" "$out" "not read this time"
TEST_ROOT=$tmp/root run now --json
check "slack reused: in the JSON limits" "$(jq -c '[.limits[] | select(startswith("Slack"))]' <<<"$out")" '["Slack read 5 min ago."]'

# An empty file is not a reading, on jq 1.6 as on 1.7.
SLACK_EMPTY=1 TEST_ROOT=$tmp/root run now --refresh --quiet
check "slack empty: errors[] names slack" "$(jq -c '[.errors[] | [.source, .message]]' "$NOW/now.json")" '[["slack","finished without a readable result"]]'

# One Slack id learned for two logins, in two runs: neither is kept.
echo '[{"login": "carol", "slack": "U000C"}, {"login": "erin", "slack": "U000E"}]' >"$NOW/people.json"
SLACK_PEOPLE='[{"login": "dave", "slack": "U000C"}]' TEST_ROOT=$tmp/root run now --refresh --quiet
check "slack id under two logins: dropped" "$(jq -c '[.[] | [.login, .slack]]' "$NOW/people.json")" '[["erin","U000E"]]'
SLACK_PEOPLE='[{"login": "Erin", "slack": "U000E"}]' TEST_ROOT=$tmp/root run now --refresh --quiet
check "same login, other case: kept" "$(jq -c '[.[] | .slack]' "$NOW/people.json")" '["U000E"]'

run now --refresh --quiet
check "no slack.sh: the channel is ignored" "$(jq -c '[.declarations, .sources.slack]' "$NOW/now.json")" '[[],null]'

# --- off ----------------------------------------------------------------------------------

run now --off
check "off: exit 0" "$rc" 0
check "off: flag set" "$(cfg_of '.now.off')" true
run now
check "off: view refused" "$rc" 1
has "off: says how to turn it back on" "$err" "orgami now is off for acme"
run now --setup
check "setup turns it back on" "$(cfg_of '.now.off')" null

# --- init --include -------------------------------------------------------------------------

rc=0
out=$(cd "$tmp/work" && orgami init inc --org acme --no-docs --include ' shop , web ,' 2>"$tmp/err") || rc=$?
check "init --include: exit 0" "$rc" 0
check "init --include: stored trimmed" "$(cfg_of '.include' inc)" '["shop","web"]'
rc=0
out=$(cd "$tmp/work" && orgami init inc2 --org acme --no-docs --include 'shop,bad name' 2>"$tmp/err") || rc=$?
check "init --include: a bad name refused" "$rc" 1
has "init --include: names it" "$(cat "$tmp/err")" "--include 'bad name' is not a repository name"
check "init --include: nothing written" "$([[ -e $ORGAMI_HOME/inc2/config.json ]] && echo written || echo none)" none
rc=0
out=$(cd "$tmp/work" && orgami init inc3 --org acme --no-docs 2>"$tmp/err") || rc=$?
check "init without --include: empty list" "$(cfg_of '.include' inc3)" '[]'
has "init usage names --include" "$(cd "$tmp/work" && orgami init --help)" "--include <repo,...>"

exit "$fail"
