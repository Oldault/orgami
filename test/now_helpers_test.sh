#!/usr/bin/env bash
# run_with_timeout, now_epoch, git_fetch_age, and pull_search's optional query
# file and page size. Network-free: gh is a stub that logs its argv.
set -euo pipefail

cd "$(dirname "${BASH_SOURCE[0]}")/.."
root=$PWD

tmp=$(mktemp -d)
trap 'pkill -f "^sleep 7123$" 2>/dev/null || true; rm -rf "$tmp"' EXIT
fail=0
check() { [[ $2 == "$3" ]] || { echo "FAIL $1: expected '$3', got '$2'" >&2; fail=1; }; }

export HOME="$tmp/home" ORGAMI_HOME="$tmp/orgami" XDG_STATE_HOME="$tmp/state"
mkdir -p "$HOME" "$ORGAMI_HOME" "$XDG_STATE_HOME"
export ROOT=$root
# shellcheck source=/dev/null
source lib/common.sh
# shellcheck source=/dev/null
source lib/pull.sh

# Passes status and output through, with and without timeout(1).
bin_nt="$tmp/bin-nt"
mkdir -p "$bin_nt"
for t in bash sh sleep true false date cat echo mktemp rm kill env head git stat jq dirname uname sort tr wc pgrep; do
  p=$(command -v "$t" 2>/dev/null || true)
  [[ -n $p && $p == /* ]] && ln -sf "$p" "$bin_nt/$t"
done

run_suite() {
  local label=$1 out st start dur
  out=$(run_with_timeout 5 bash -c 'echo out; echo err >&2; exit 3' 2>&1) && st=0 || st=$?
  check "$label status" "$st" 3
  check "$label output" "$(sort <<<"$out" | tr '\n' ' ')" "err out "
  run_with_timeout 5 true && st=0 || st=$?
  check "$label zero" "$st" 0
  start=$SECONDS
  run_with_timeout 1 sleep 7123 && st=0 || st=$?
  dur=$((SECONDS - start))
  check "$label timeout status" "$st" 124
  (( dur <= 3 )) || { echo "FAIL $label took ${dur}s" >&2; fail=1; }
  sleep 0.3
  check "$label stray sleep" "$(pgrep -f '^sleep 7123$' | wc -l | tr -d ' ')" 0
  # A fast command leaves no watchdog sleeping for its full period either.
  run_with_timeout 7124 true
  sleep 0.3
  check "$label stray watchdog" "$(pgrep -f '^sleep 7124$' | wc -l | tr -d ' ')" 0
}
run_suite "timeout"
(
  PATH="$bin_nt"
  hash -r
  if command -v timeout >/dev/null 2>&1; then echo "FAIL timeout still visible" >&2; exit 1; fi
  run_suite "watchdog"
) || fail=1

# now_epoch
check "now_epoch override" "$(ORGAMI_NOW_EPOCH=1700000000 now_epoch)" 1700000000
fallback=$(ORGAMI_NOW_EPOCH=abc now_epoch)
[[ $fallback =~ ^[0-9]+$ && $fallback -gt 1700000000 ]] || { echo "FAIL now_epoch fallback: $fallback" >&2; fail=1; }

# git_fetch_age from inside a linked worktree
repo="$tmp/repo"
git init -q "$repo"
git -C "$repo" -c user.name=t -c user.email=t@t commit -q --allow-empty -m init
git -C "$repo" worktree add -q "$tmp/wt" -b side
check "fetch age none" "$(git_fetch_age "$tmp/wt")" ""
touch -d @1700000000 "$repo/.git/FETCH_HEAD"
check "fetch age worktree" "$(ORGAMI_NOW_EPOCH=1700000090 git_fetch_age "$tmp/wt")" 90
check "fetch age main" "$(ORGAMI_NOW_EPOCH=1700000090 git_fetch_age "$repo")" 90
check "fetch age subdir" "$(mkdir -p "$repo/sub"; ORGAMI_NOW_EPOCH=1700000090 git_fetch_age "$repo/sub")" 90

# pull_search argv
stub="$tmp/stub"
mkdir -p "$stub"
cat >"$stub/gh" <<'STUB'
#!/usr/bin/env bash
echo "$*" >>"$GH_LOG"
echo '{"data":{"search":{"issueCount":0,"pageInfo":{"hasNextPage":false,"endCursor":null},"nodes":[]}}}'
STUB
chmod +x "$stub/gh"
export GH_LOG="$tmp/gh.log"
(
  PATH="$stub:$PATH"
  : >"$GH_LOG"
  pull_search "org:acme is:pr" >/dev/null
  check "default argv" "$(cat "$GH_LOG")" "api graphql -F query=@$root/lib/prs.graphql -f q=org:acme is:pr"
  : >"$GH_LOG"
  pull_search "org:acme is:pr" "$tmp/own.graphql" 25 >/dev/null
  check "custom argv" "$(cat "$GH_LOG")" "api graphql -F query=@$tmp/own.graphql -f q=org:acme is:pr -F first=25"
  : >"$GH_LOG"
  pull_page "org:acme" "cur" >/dev/null
  check "page after" "$(cat "$GH_LOG")" "api graphql -F query=@$root/lib/prs.graphql -f q=org:acme -f after=cur"
) || fail=1

(( fail == 0 )) && echo "now_helpers_test: ok"
exit "$fail"
