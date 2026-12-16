#!/usr/bin/env bash
# Trunk CI (design §3.3): lib/now_ci.jq over synthetic histories, and
# now_collect_ci against a gh stub that serves one fixture per branch.
# Network-free: gh is a stub on PATH that logs its argv.
set -euo pipefail

cd "$(dirname "${BASH_SOURCE[0]}")/.."
root=$PWD
fix=$root/test/fixtures/now/ci

tmp=$(mktemp -d)
trap 'rm -rf "$tmp"' EXIT
fail=0
check() { [[ $2 == "$3" ]] || { echo "FAIL $1: expected '$3', got '$2'" >&2; fail=1; }; }

export HOME="$tmp/home" ORGAMI_HOME="$tmp/orgami" XDG_STATE_HOME="$tmp/state"
export ORGAMI_NOW_EPOCH=1796817600
mkdir -p "$HOME" "$ORGAMI_HOME" "$XDG_STATE_HOME" "$tmp/bin" "$tmp/serve"

sha() { printf '%s' "$1" | od -An -tx1 | tr -d ' \n' | awk '{printf "%s", substr($0 "0000000000000000000000000000000000000000", 1, 40)}'; }

# One fixture through the jq program → a compact summary to compare.
ci() {
  local f=$1 checks=${2:-[]} deploys=${3:-[]}
  jq --arg repo shop --arg branch main --argjson trunk_checks "$checks" \
    --argjson deploy_checks "$deploys" --argjson now "$ORGAMI_NOW_EPOCH" \
    -f lib/now_ci.jq "$fix/$f.json"
}
field() { jq -c "$1" <<<"$2"; }

# --- the jq program ------------------------------------------------------------

# Merge workflow: the merged branches' commits (a failed and a cancelled PR run)
# are in history() but not on the first-parent line.
r=$(ci merge)
check "merge state" "$(field .state "$r")" '"green"'
check "merge read" "$(field .read "$r")" 3
check "merge flips" "$(field .flips "$r")" 0
check "merge head" "$(field .head.sha "$r")" "\"$(sha m3)\""
check "merge last green" "$(field .last_green.sha "$r")" "\"$(sha m3)\""
check "merge shape" "$(field 'keys' "$r")" \
  '["branch","deploy","failing","first_red","flips","head","last_green","read","repo","state","unchecked_between"]'

r=$(ci squash)
check "squash state" "$(field .state "$r")" '"green"'
check "squash read" "$(field .read "$r")" 4

# Cancelled runs are superseded, never red, even when GitHub's rollup says FAILURE.
r=$(ci superseded)
check "superseded state" "$(field .state "$r")" '"green"'
check "superseded head is the cancelled one" "$(field .head.sha "$r")" "\"$(sha p2)\""
check "superseded last green" "$(field .last_green.sha "$r")" "\"$(sha p0)\""
check "superseded failing" "$(field .failing "$r")" '[]'

# A red run: first red, last green, two unchecked between, the failing names of
# the first red and of the head, the PR and its merger as evidence.
r=$(ci red)
check "red state" "$(field .state "$r")" '"red"'
check "red first red" "$(field .first_red.sha "$r")" "\"$(sha r4)\""
check "red first red pr" "$(field '[.first_red.pr, .first_red.pr_url, .first_red.merged_by]' "$r")" \
  '[3902,"https://github.com/acme/shop/pull/3902","bob"]'
check "red first red url" "$(field .first_red.url "$r")" "\"https://github.com/acme/shop/commit/$(sha r4)\""
check "red last green" "$(field .last_green "$r")" \
  "{\"sha\":\"$(sha r1)\",\"url\":\"https://github.com/acme/shop/commit/$(sha r1)\"}"
check "red unchecked between" "$(field .unchecked_between "$r")" 2
check "red failing" "$(field .failing "$r")" '["test-api","ci/lint"]'
check "red flips" "$(field .flips "$r")" 1
check "red read" "$(field .read "$r")" 7
check "red not deploy" "$(field .deploy "$(ci red '[]' '["deploy-*"]')")" false

# trunk_checks: only `build` decides, and build passed on every settled commit.
r=$(ci red '["build"]')
check "trunk_checks state" "$(field .state "$r")" '"green"'
check "trunk_checks first red" "$(field .first_red "$r")" null
check "trunk_checks failing" "$(field .failing "$r")" '[]'
# A status context is matched by its context name.
check "trunk_checks status context" "$(field .state "$(ci red '["ci/lint"]')")" '"red"'

# Deploy red: every failing name matches a deploy_checks glob.
r=$(ci deploy '[]' '["deploy-*"]')
check "deploy state" "$(field .state "$r")" '"red"'
check "deploy flag" "$(field .deploy "$r")" true
check "deploy failing" "$(field .failing "$r")" '["deploy-staging"]'
check "deploy without globs" "$(field .deploy "$(ci deploy)")" false
check "deploy glob anchored" "$(field .deploy "$(ci deploy '[]' '["deploy"]')")" false

r=$(ci flaky)
check "flaky state" "$(field .state "$r")" '"green"'
check "flaky flips" "$(field .flips "$r")" 4
check "flaky read" "$(field .read "$r")" 5

r=$(ci running)
check "running state" "$(field .state "$r")" '"running"'
check "running head" "$(field .head.sha "$r")" "\"$(sha g1)\""
check "running first red" "$(field .first_red "$r")" null

r=$(ci unknown)
check "unknown state" "$(field .state "$r")" '"unknown"'
check "unknown read" "$(field .read "$r")" 3
check "unknown last green" "$(field .last_green "$r")" null
check "unknown text" "$(jq -r -L lib 'include "now"; _now_trunk_text(false)' <<<"$r")" \
  "unknown at $(sha u2 | cut -c1-7): no settled check in the 3 commits read"

# The same history with no check run and no status on any commit: the repo
# reports no CI to GitHub, which is said as such and not as unknown.
r=$(ci noci)
check "no-ci state" "$(field .state "$r")" '"no-ci"'
check "no-ci read" "$(field .read "$r")" 3
check "no-ci nothing red or green" "$(field '[.first_red, .last_green, .failing, .flips]' "$r")" '[null,null,[],0]'
check "no-ci text" "$(jq -r -L lib 'include "now"; _now_trunk_text(false)' <<<"$r")" \
  "no CI reported on GitHub: none of the 3 commits read carries a check or a status, so trunk health cannot be read"
# A check filter that matches nothing is still CI that ran: unknown, not no-ci.
check "a filter matching nothing stays unknown" "$(field .state "$(ci unknown '["nope"]')")" '"unknown"'

# A rollup that failed past the 30 checks read is red and says where.
r=$(ci beyond)
check "beyond state" "$(field .state "$r")" '"red"'
check "beyond failing" "$(field .failing "$r")" '["test-api","(beyond the first 30 checks)"]'
check "beyond no green" "$(field .last_green "$r")" null
check "beyond first red" "$(field .first_red.sha "$r")" "\"$(sha x0)\""
# …but not when a filter is set, which reads only the names it was given.
check "beyond filtered" "$(field .state "$(ci beyond '["build"]')")" '"green"'

# --- now_collect_ci against a gh stub ------------------------------------------

# Serves $tmp/serve/<branch>.json for `-f q=refs/heads/<branch>` (`_none` for
# no branch); <branch>.fail makes gh fail with that file's text on stderr.
cat >"$tmp/bin/gh" <<'EOF'
#!/usr/bin/env bash
printf '%s\n' "$*" >>"$GH_LOG"
[[ -z ${STUB_TMPDIR_LOG-} ]] || echo "${TMPDIR-}" >>"$STUB_TMPDIR_LOG"
for a in "$@"; do
  case $a in q=refs/heads/*) b=${a#q=refs/heads/} ;; esac
done
b=${b:-_none}
if [[ -f $SERVE/$b.fail ]]; then cat "$SERVE/$b.fail" >&2; exit "$(cat "$SERVE/$b.status" 2>/dev/null || echo 1)"; fi
[[ -f $SERVE/$b.json ]] || { echo "stub: nothing served for $b" >&2; exit 1; }
cat "$SERVE/$b.json"
EOF
chmod +x "$tmp/bin/gh"
export PATH="$tmp/bin:$PATH" GH_LOG="$tmp/gh.log" SERVE="$tmp/serve"
export ROOT=$root ORG=acme
# shellcheck source=/dev/null
source lib/common.sh
# shellcheck source=/dev/null
source lib/now_ci.sh

serve() { rm -f "$SERVE"/*; : >"$GH_LOG"; local p; for p in "$@"; do cp "$fix/${p#*=}.json" "$SERVE/${p%%=*}.json"; done; }

# Configured trunks that exist are read; one the repo lacks is skipped.
serve staging=red main=merge develop=missing
out="$tmp/ci.json"
now_collect_ci "$out" shop '["staging","main","develop"]' '[]' '[]' 2>"$tmp/err" && st=0 || st=$?
check "collect status" "$st" 0
check "collect quiet" "$(cat "$tmp/err")" ""
check "collect shape" "$(jq -c '[.ok, .repo, .used_default, .skipped]' "$out")" '[true,"shop",false,["develop"]]'
check "collect trunks" "$(jq -c '[.trunks[] | [.branch, .state, .repo]]' "$out")" \
  '[["staging","red","shop"],["main","green","shop"]]'
check "collect one call per trunk" "$(wc -l <"$GH_LOG" | tr -d ' ')" 3
check "collect argv" "$(head -1 "$GH_LOG")" \
  "api graphql -F query=@$root/lib/now_ci.graphql -f owner=acme -f name=shop -f q=refs/heads/staging"
check "collect no temp left" "$(find "$tmp" -maxdepth 1 -name 'ci.json.*' | wc -l | tr -d ' ')" 0

# trunk_checks and deploy_checks reach the program.
serve staging=red dev=deploy
now_collect_ci "$out" shop '["staging","dev"]' '["build"]' '["deploy-*"]'
check "collect filters" "$(jq -c '[.trunks[] | [.branch, .state, .deploy]]' "$out")" \
  '[["staging","green",false],["dev","green",false]]'
now_collect_ci "$out" shop '["staging","dev"]' '[]' '["deploy-*"]'
check "collect deploy" "$(jq -c '[.trunks[] | [.branch, .state, .deploy]]' "$out")" \
  '[["staging","red",false],["dev","red",true]]'

# No configured trunk exists: the default branch is read instead.
serve staging=missing develop=missing trunk=flaky
now_collect_ci "$out" shop '["staging","develop"]' '[]' '[]'
check "default used" "$(jq -c '[.used_default, .default_branch, .skipped, [.trunks[].branch]]' "$out")" \
  '[true,"trunk",["staging","develop"],["trunk"]]'
check "default flips" "$(jq -c '.trunks[0].flips' "$out")" 4

# No trunk configured at all: one call with no ref names the default branch.
serve _none=missing trunk=squash
now_collect_ci "$out" shop '[]' '[]' '[]'
check "no trunks" "$(jq -c '[.used_default, [.trunks[] | [.branch, .state]]]' "$out")" '[true,[["trunk","green"]]]'
check "no trunks call" "$(head -1 "$GH_LOG" | grep -c 'q=refs/heads/$')" 1

# An empty repository: no default branch, nothing to read, still ok.
serve staging=missing
jq '.data.repository.defaultBranchRef = null' "$fix/missing.json" >"$SERVE/staging.json"
now_collect_ci "$out" shop '["staging"]' '[]' '[]'
check "empty repo" "$(jq -c '[.ok, .default_branch, .trunks]' "$out")" '[true,null,[]]'

# A failing gh call: 1, one line saying why, and no file written.
rm -f "$out"
serve main=merge
printf 'HTTP 502: Bad Gateway\n' >"$SERVE/staging.fail"
now_collect_ci "$out" shop '["main","staging"]' '[]' '[]' 2>"$tmp/err" && st=0 || st=$?
check "gh failure status" "$st" 1
check "gh failure no file" "$([[ -e $out ]] && echo yes || echo no)" no
check "gh failure one line" "$(wc -l <"$tmp/err" | tr -d ' ')" 1
grep -q 'HTTP 502: Bad Gateway' "$tmp/err" || { echo "FAIL gh failure reason: $(cat "$tmp/err")" >&2; fail=1; }
check "gh failure no temp left" "$(find "$tmp" -maxdepth 1 -name 'ci.json*' | wc -l | tr -d ' ')" 0

# A timeout is named as one.
serve
printf 'killed\n' >"$SERVE/main.fail"
echo 124 >"$SERVE/main.status"
now_collect_ci "$out" shop '["main"]' '[]' '[]' 2>"$tmp/err" && st=0 || st=$?
check "timeout status" "$st" 1
grep -q 'no answer within 30 s' "$tmp/err" || { echo "FAIL timeout reason: $(cat "$tmp/err")" >&2; fail=1; }

# A repository the token cannot see: gh may exit 0 with a null repository.
serve main=norepo
now_collect_ci "$out" shop '["main"]' '[]' '[]' 2>"$tmp/err" && st=0 || st=$?
check "no repo status" "$st" 1
grep -q 'no such repository' "$tmp/err" || { echo "FAIL no repo reason: $(cat "$tmp/err")" >&2; fail=1; }

# An empty answer with status 0 is no answer: jq 1.6 lets `jq -e` pass on no
# input, which would read it as a repository with nothing to say.
serve
: >"$SERVE/main.json"
now_collect_ci "$out" shop '["main"]' '[]' '[]' 2>"$tmp/err" && st=0 || st=$?
check "empty answer status" "$st" 1
grep -q 'no such repository' "$tmp/err" || { echo "FAIL empty answer reason: $(cat "$tmp/err")" >&2; fail=1; }

# A spent budget makes no call, and says so.
serve main=merge
NOW_SOURCE_BUDGET=0 now_collect_ci "$out" shop '["main"]' '[]' '[]' 2>"$tmp/err" && st=0 || st=$?
check "spent budget" "$st:$(wc -l <"$GH_LOG" | tr -d ' ')" "1:0"
grep -q 'no time left' "$tmp/err" || { echo "FAIL spent budget reason: $(cat "$tmp/err")" >&2; fail=1; }

# Inside a refresh, scratch goes in its work dir, which its trap removes when
# the deadline kills the run.
serve main=merge
mkdir -p "$tmp/work"
(_NOW_WORK=$tmp/work; export STUB_TMPDIR_LOG=$tmp/tmpdirs; now_collect_ci "$out" shop '["main"]' '[]' '[]' 2>/dev/null)
check "scratch in the refresh work dir" "$(sort -u "$tmp/tmpdirs")" "$tmp/work"

# Bad config JSON is refused before any call.
serve main=merge
now_collect_ci "$out" shop 'main' '[]' '[]' 2>"$tmp/err" && st=0 || st=$?
check "bad trunks status" "$st" 1
check "bad trunks no call" "$(wc -l <"$GH_LOG" | tr -d ' ')" 0

# Nothing on stdout, ever.
serve main=red
check "stdout empty" "$(now_collect_ci "$out" shop '["main"]' '[]' '[]' 2>/dev/null)" ""

[[ $fail -eq 0 ]] && echo "now_ci: ok"
exit "$fail"
