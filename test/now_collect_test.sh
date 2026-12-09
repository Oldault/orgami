#!/usr/bin/env bash
# The GitHub collectors of `orgami now --refresh`: open pull requests, and the
# branches pushed in the window with no pull request. Network-free: gh is a
# stub that logs its argv and answers from test/fixtures/now/collect, the
# branch probe and the compares from a small world of branches.
set -euo pipefail

cd "$(dirname "${BASH_SOURCE[0]}")/.."
root=$PWD
fix=$root/test/fixtures/now/collect

tmp=$(mktemp -d)
trap 'rm -rf "$tmp"' EXIT
fail=0
check() { [[ $2 == "$3" ]] || { echo "FAIL $1: expected '$3', got '$2'" >&2; fail=1; }; }
ok() { [[ $2 == true ]] || { echo "FAIL $1" >&2; fail=1; }; }

export HOME="$tmp/home" ORGAMI_HOME="$tmp/orgami" XDG_STATE_HOME="$tmp/state"
mkdir -p "$HOME" "$ORGAMI_HOME" "$XDG_STATE_HOME" "$tmp/bin" "$tmp/out"
export ROOT=$root ORG=acme
# 2026-12-09T12:00:00Z
export ORGAMI_NOW_EPOCH=1796817600
export STUB_LOG="$tmp/gh.log" STUB_FIX="$fix" ACT_DIR="$fix/activity"

cat >"$tmp/bin/gh" <<'STUB'
#!/usr/bin/env bash
# One line per call: the argv as a JSON array (no argument holds a newline).
set -euo pipefail
printf '%s\n' "$@" | jq -Rsc 'split("\n")[:-1]' >>"$STUB_LOG"
has() { local a; for a in "${@:2}"; do [[ $a == $1 ]] && return 0; done; return 1; }

if [[ $1 == api && $2 == users/* ]]; then
  echo Organization
  exit 0
fi

[[ -z ${STUB_TMPDIR_LOG-} ]] || echo "${TMPDIR-}" >>"$STUB_TMPDIR_LOG"

if [[ $1 == api && $2 == graphql ]] && has 'query=@*/now.graphql' "$@"; then
  [[ -z ${GH_FAIL_SEARCH-} ]] || { echo "gh: HTTP 502: Bad Gateway" >&2; exit 1; }
  [[ -z ${GH_SLOW_SEARCH-} ]] || exec sleep 5
  if [[ -n ${GH_UNSEARCHABLE-} ]] && has "q=*repo:acme/$GH_UNSEARCHABLE*" "$@"; then
    echo "gh: The listed users and repositories cannot be searched either because the resources do not exist or you do not have permission to view them." >&2
    exit 1
  fi
  if has 'after=c1' "$@"; then f=$STUB_FIX/search-2.json; else f=$STUB_FIX/search-1.json; fi
  jq --argjson n "${GH_ISSUE_COUNT:-4}" '.data.search.issueCount = $n' "$f"
  exit 0
fi

if [[ $1 == api && $2 == graphql ]] && has 'query=*compare(headRef*' "$@"; then
  # A GitHub timeout: gh exits 1 with nothing on stdout.
  [[ -z ${GH_FAIL_PROBE-} ]] || { echo "gh: Something went wrong while executing your query." >&2; exit 1; }
  vars='{}'
  args=("$@")
  for ((i = 0; i < ${#args[@]}; i++)); do
    [[ ${args[i]} == -f ]] || continue
    kv=${args[i + 1]}
    [[ ${kv%%=*} != query ]] || continue
    vars=$(jq -c --arg k "${kv%%=*}" --arg v "${kv#*=}" '. + {($k): $v}' <<<"$vars")
  done
  resp=$(jq -n --argjson v "$vars" --slurpfile w "$STUB_FIX/world.json" '
    $w[0] as $w
    | def br($q): $w.branches[$q | ltrimstr("refs/heads/")];
    [$v | to_entries[] | select(.key | test("^b[0-9]+$"))] as $bs
    | [$v | to_entries[] | select(.key | test("^t[0-9]+$"))] as $ts
    | {data: {repository: (
        [$bs[] | . as $b | br($b.value) as $e
         | {key: $b.key, value: (if $e == null then null
             else {target: {oid: "0000"}, associatedPullRequests: {nodes: $e.prs}} end)},
           ($ts[] | . as $t | ($t.value | ltrimstr("refs/heads/")) as $tn
            | {key: "\($b.key)_\($t.key)",
               value: (if any($w.trunks[]; . == $tn) | not then null
                       elif $e == null or $e.cmp[$tn] == null then {compare: null}
                       else {compare: {aheadBy: $e.cmp[$tn][0], behindBy: $e.cmp[$tn][1], status: "DIVERGED"}} end)})]
        | from_entries)}}
    # An orphan branch has no compare: GitHub answers the rest and errors on it.
    | ([$bs[] | select(br(.value).orphan == true) | .key as $b | $ts[] | {message: "No common ancestor", path: ["repository", "\($b)_\(.key)", "compare"]}]) as $errs
    | if ($errs | length) > 0 then . + {errors: $errs} else . end')
  printf '%s\n' "$resp"
  if jq -e 'has("errors")' <<<"$resp" >/dev/null; then echo "gh: No common ancestor" >&2; exit 1; fi
  exit 0
fi

if [[ $1 == api && $2 == -i ]]; then
  [[ -z ${GH_FAIL_ACTIVITY-} ]] || { echo "gh: Not Found (HTTP 404)" >&2; exit 1; }
  n=1
  [[ $3 =~ after=p([0-9]+) ]] && n=${BASH_REMATCH[1]}
  printf 'HTTP/2.0 200 OK\r\nContent-Type: application/json; charset=utf-8\r\n'
  if [[ -f $ACT_DIR/activity-$((n + 1)).json ]]; then
    printf 'Link: <https://api.github.com/repositories/1/activity?time_period=week&per_page=100&before=x>; rel="prev", <https://api.github.com/repositories/1/activity?time_period=week&per_page=100&after=p%d>; rel="next"\r\n' $((n + 1))
  fi
  printf '\r\n'
  cat "$ACT_DIR/activity-$n.json"
  exit 0
fi

if [[ $1 == api && $2 == repos/*/compare/* ]]; then
  [[ -z ${GH_SLOW_COMPARE-} ]] || sleep 1
  [[ -z ${GH_EMPTY_COMPARE-} ]] || exit 0
  bh=${2#*/compare/}
  bh=${bh%%\?*}
  dec() { printf '%b' "$(sed 's/%\([0-9A-Fa-f][0-9A-Fa-f]\)/\\x\1/g' <<<"$1")"; }
  base=$(dec "${bh%%...*}")
  head=$(dec "${bh#*...}")
  jq -e --arg h "$head" '.branches[$h] | . != null and (.compare_fail | not)' "$STUB_FIX/world.json" >/dev/null ||
    { echo "gh: Not Found (HTTP 404)" >&2; exit 1; }
  jq --arg h "$head" --arg b "$base" '.branches[$h] as $e
    | {ahead_by: $e.cmp[$b][0], behind_by: $e.cmp[$b][1], merge_base_commit: {sha: $e.merge_base},
       files: (if $e.files_count then [range(0; $e.files_count) | {filename: "gen/f\(.).ts"}]
               else [$e.files[] | {filename: .}] end)}' "$STUB_FIX/world.json"
  exit 0
fi

echo "gh stub: unexpected call: $*" >&2
exit 1
STUB
chmod +x "$tmp/bin/gh"
export PATH="$tmp/bin:$PATH"

# shellcheck source=/dev/null
source lib/common.sh
# shellcheck source=/dev/null
source lib/now_collect.sh

calls() { jq -s -c --arg p "$1" '[.[] | select(any(.[]; test($p)))] | length' "$STUB_LOG"; }

# --- open pull requests ----------------------------------------------------------------

: >"$STUB_LOG"
out=$tmp/out/prs.json
stdout=$(now_collect_prs "$out" '["shop"]' 2>"$tmp/err") && st=0 || st=$?
check "prs status" "$st" 0
check "prs stdout" "$stdout" ""
check "prs query" "$(jq -r .query "$out")" "is:pr is:open sort:updated-desc repo:acme/shop"
check "prs search argv" "$(jq -s -c '[.[] | select(.[1] == "graphql")][0] | [.[] | select(startswith("query=") or startswith("first=") or startswith("q="))]' "$STUB_LOG")" \
  "[\"query=@$root/lib/now.graphql\",\"q=is:pr is:open sort:updated-desc repo:acme/shop\",\"first=25\"]"
check "prs pages" "$(calls '^after=c1$')" 1
check "prs count" "$(jq -c '[.ok, .count, [.items[].id]]' "$out")" '[true,3,["pr:Shop#104","pr:shop#101","pr:shop#102"]]'
check "prs not cut" "$(jq -c '[.truncated, .unreadable]' "$out")" '[false,[]]'
p101=$(jq -c '.items[] | select(.number == 101)' "$out")
check "pr id" "$(jq -r .id <<<"$p101")" "pr:shop#101"
check "pr fields" "$(jq -c '[.type, .repo, .branch, .base, .author, .draft, .created, .updated, .checks]' <<<"$p101")" \
  '["pr","shop","feat/sav/csv-export","staging","alice",false,"2026-12-08T09:00:00Z","2026-12-09T10:00:00Z","SUCCESS"]'
check "pr files truncated" "$(jq -c '[(.files | length), .files_total, .files_truncated]' <<<"$p101")" '[3,284,true]'
check "pr port marker, any case" "$(jq .port_marker <<<"$p101")" true
check "pr refs: unique, own number and entities out" "$(jq -c .refs <<<"$p101")" '[12,99]'
check "pr slack link, found past the cut" "$(jq -c .slack_links <<<"$p101")" \
  '["https://acme.slack.com/archives/C000TEST/p1796800000000100"]'
ok "pr body redacted" "$(jq '.quoted.body | contains("[redacted]") and (contains("ghp_") | not)' <<<"$p101")"
check "pr body cut" "$(jq '.quoted.body | length' <<<"$p101")" 600
ok "pr body is cut after the derived fields" "$(jq '.quoted.body | contains("slack.com") | not' <<<"$p101")"
check "pr quoted" "$(jq -c '.quoted | [.author, .date, .url, .title]' <<<"$p101")" \
  '["alice","2026-12-08T09:00:00Z","https://github.com/acme/shop/pull/101","Add the csv export (see #12)"]'
p102=$(jq -c '.items[] | select(.number == 102)' "$out")
check "pr ghost, draft, failing checks" "$(jq -c '[.author, .quoted.author, .draft, .checks, .port_marker, .refs, .slack_links, .files_truncated]' <<<"$p102")" \
  '["ghost","ghost",true,"FAILURE",false,[],[],false]'
ok "pr title redacted" "$(jq '.quoted.title | contains("[redacted]") and (contains("sk-ant-") | not)' <<<"$p102")"
# A fork's PR is marked, so declare never pushes to a branch it does not hold.
check "pr from a fork: cross_repo" "$(jq .cross_repo <<<"$p102")" true
check "pr from this repository: not cross_repo" "$(jq .cross_repo <<<"$p101")" false
check "the PR query asks GitHub for it" "$(grep -c '^ *isCrossRepository$' lib/now.graphql)" 1
p104=$(jq -c '.items[] | select(.number == 104)' "$out")
check "pr no rollup, own ref" "$(jq -c '[.checks, .refs]' <<<"$p104")" '[null,[]]'
check "prs file mode" "$(stat -c %a "$out" 2>/dev/null || stat -f %Lp "$out")" 600

# More than five repositories: searches of five named repositories each, never
# an org: search, whose 1000-result cap stale PRs in unwatched repos could fill.
: >"$STUB_LOG"
now_collect_prs "$out" '["shop","a","b","c","d","e"]' 2>/dev/null
check "prs batched queries" "$(jq -r .query "$out")" \
  "is:pr is:open sort:updated-desc repo:acme/shop repo:acme/a repo:acme/b repo:acme/c repo:acme/d; is:pr is:open sort:updated-desc repo:acme/e"
check "prs no org search" "$(calls '^q=.*org:')" 0
check "prs batch filter" "$(jq -c '[.items[].repo] | unique' "$out")" '["Shop","shop"]'
now_collect_prs "$out" '["shop","other","a","b","c","d"]' 2>/dev/null
check "prs batch filter keeps listed" "$(jq -c '[.items[].number] | sort' "$out")" '[101,102,103,104]'

# A search that matched more than it read was cut, and says so.
GH_ISSUE_COUNT=1200 now_collect_prs "$out" '["shop"]' 2>/dev/null
check "prs truncated" "$(jq -c '[.ok, .truncated, .count]' "$out")" '[true,true,3]'

# One watched repo GitHub will not search (deleted, renamed, SSO): the batch is
# searched again a repo at a time, and only that one is set aside.
: >"$STUB_LOG"
GH_UNSEARCHABLE=gone now_collect_prs "$out" '["shop","gone"]' 2>"$tmp/err" && st=0 || st=$?
check "prs unsearchable status" "$st:$(cat "$tmp/err")" "0:"
check "prs unsearchable kept the rest" "$(jq -c '[.ok, .count, .unreadable]' "$out")" '[true,3,["gone"]]'
check "prs unsearchable retried alone" "$(jq -s -c '[.[] | .[] | select(startswith("q=")) | select(test("after") | not)] | unique' "$STUB_LOG")" \
  '["q=is:pr is:open sort:updated-desc repo:acme/gone","q=is:pr is:open sort:updated-desc repo:acme/shop","q=is:pr is:open sort:updated-desc repo:acme/shop repo:acme/gone"]'
before=$(cat "$out")
GH_UNSEARCHABLE=gone now_collect_prs "$out" '["gone"]' 2>"$tmp/err" && st=0 || st=$?
check "prs nothing searchable" "$st:$(wc -l <"$tmp/err" | tr -d ' ')" "1:1"
ok "prs nothing searchable says which" "$(grep -q 'cannot search any watched repository (gone)' "$tmp/err" && echo true || echo false)"
check "prs nothing searchable keeps the file" "$(cat "$out")" "$before"

# The search has a deadline of its own: the source's budget, at most 30 s.
start=$SECONDS
NOW_SOURCE_BUDGET=1 GH_SLOW_SEARCH=1 now_collect_prs "$out" '["shop"]' 2>"$tmp/err" && st=0 || st=$?
check "prs slow search status" "$st" 1
ok "prs slow search says why" "$(grep -q 'no answer within 1 s' "$tmp/err" && echo true || echo false)"
ok "prs slow search stops in time" "$( ((SECONDS - start < 5)) && echo true || echo false)"
check "prs slow search keeps the file" "$(cat "$out")" "$before"

# A failed search: 1, one line, the previous reading untouched.
before=$(cat "$out")
stdout=$(GH_FAIL_SEARCH=1 now_collect_prs "$out" '["shop"]' 2>"$tmp/err") && st=0 || st=$?
check "prs failure status" "$st" 1
check "prs failure stdout" "$stdout" ""
check "prs failure one line" "$(wc -l <"$tmp/err" | tr -d ' ')" 1
ok "prs failure says why" "$(grep -q 'GitHub search failed.*502' "$tmp/err" && echo true || echo false)"
check "prs failure keeps the file" "$(cat "$out")" "$before"
GH_FAIL_SEARCH=1 now_collect_prs "$tmp/out/never.json" '["shop"]' 2>/dev/null && st=0 || st=$?
check "prs failure writes nothing" "$st:$([[ -e $tmp/out/never.json ]] && echo written || echo none)" "1:none"
now_collect_prs "$out" '[]' 2>"$tmp/err" && st=0 || st=$?
check "prs no repos" "$st:$(wc -l <"$tmp/err" | tr -d ' ')" "1:1"

# --- branches ----------------------------------------------------------------------------

: >"$STUB_LOG"
out=$tmp/out/branches.json
stdout=$(now_collect_branches "$out" shop '["staging","main","dev"]' 48 30 100 2>"$tmp/err") && st=0 || st=$?
check "branches status" "$st" 0
check "branches stdout" "$stdout" ""
check "branches stderr" "$(cat "$tmp/err")" ""
check "activity period" "$(jq -s -r '[.[] | select(.[1] == "-i")][0][2]' "$STUB_LOG")" \
  "repos/acme/shop/activity?time_period=week&per_page=100"
check "activity follows next, not prev" "$(jq -s -r '[.[] | select(.[1] == "-i")][1][2]' "$STUB_LOG")" \
  "repositories/1/activity?time_period=week&per_page=100&after=p2"
check "activity stops at the window" "$(calls 'after=p3')" 0
check "branch counts" "$(jq -c '[.ok, .events, .candidates, .compared, .skipped, .truncated]' "$out")" '[true,19,13,5,0,false]'
check "branch drops" "$(jq -c .dropped "$out")" '{"deleted":1,"open_pr":1,"merged_pr":1,"closed_pr":1,"in_trunk":1}'
check "branch items newest first" "$(jq -c '[.items[].branch]' "$out")" \
  '["feat/a b#c","feat/sav/csv","wip/odd","feat/basetie","feat/cmpfail","docs/orphan","feat/many","feat/old2"]'
csv=$(jq -c '.items[] | select(.branch == "feat/sav/csv")' "$out")
check "branch item" "$(jq -c '[.id, .type, .repo, .base, .ahead, .behind, .merge_base, .author, .pushed_at, .updated, .files, .files_total, .files_truncated, .refs, .slack_links, .quoted]' <<<"$csv")" \
  '["branch:shop:feat/sav/csv","branch","shop","staging",2,3,"m2","carol","2026-12-09T11:00:00.123Z","2026-12-09T11:00:00.123Z",["api/sav/csv.ts","api/sav/index.ts"],2,false,[],[],null]'
check "branch url" "$(jq -r .url <<<"$csv")" "https://github.com/acme/shop/compare/staging...feat%2Fsav%2Fcsv"
check "branch name encoded" "$(jq -r '.items[] | select(.branch == "feat/a b#c") | .url' "$out")" \
  "https://github.com/acme/shop/compare/staging...feat%2Fa%20b%23c"
check "compare call encoded" "$(calls '^repos/acme/shop/compare/staging\.\.\.feat%2Fa%20b%23c\?per_page=100$')" 1
check "base tie to fewest behind" "$(jq -c '.items[] | select(.branch == "feat/basetie") | [.base, .ahead, .behind]' "$out")" '["main",3,2]'
check "unrelated" "$(jq -c '.items[] | select(.branch == "wip/odd") | [.unrelated, .base, .files, .files_total, .url, has("ahead")]' "$out")" \
  '[true,null,[],0,"https://github.com/acme/shop/tree/wip%2Fodd",false]'
check "unrelated not compared" "$(calls 'wip%2Fodd')" 0
check "orphan: a compare error in the probe is no trunk, not a failure" \
  "$(jq -c '.items[] | select(.branch == "docs/orphan") | [.unrelated, .base, .author]' "$out")" '[true,null,"carol"]'
check "compare error kept" "$(jq -c '.items[] | select(.branch == "feat/cmpfail") | [.compare_error, .files, .base, .ahead]' "$out")" \
  '[true,[],"staging",1]'
check "300 files is truncated" "$(jq -c '.items[] | select(.branch == "feat/many") | [.files_total, .files_truncated]' "$out")" '[300,true]'
check "compares newest first" "$(jq -s -r '[.[] | select(.[1] | test("/compare/")) | .[1] | sub("\\?.*"; "") | sub(".*\\.\\.\\."; "")] | join(" ")' "$STUB_LOG")" \
  "feat%2Fa%20b%23c feat%2Fsav%2Fcsv feat%2Fbasetie feat%2Fcmpfail feat%2Fmany feat%2Fold2"

# The probe: names travel as variables, never as query text.
probe=$(jq -s -c '[.[] | select(any(.[]; test("compare\\(headRef")))][0]' "$STUB_LOG")
qtext=$(jq -r '.[] | select(startswith("query=")) | ltrimstr("query=")' <<<"$probe")
ok "probe query holds no branch or trunk name" "$(jq -n --arg q "$qtext" '$q | test("feat|wip|staging|main|dev|refs/") | not')"
check "probe aliases" "$(grep -o 'b11_t2: ref(qualifiedName: \$t2) { compare(headRef: \$b11)' <<<"$qtext")" \
  'b11_t2: ref(qualifiedName: $t2) { compare(headRef: $b11)'
check "probe variables" "$(jq -c '[.[] | select(test("^(b0|b11|t0|t2|owner|name)="))]' <<<"$probe")" \
  '["owner=acme","name=shop","b0=refs/heads/feat/a b#c","b11=refs/heads/feat/many","t0=refs/heads/staging","t2=refs/heads/dev"]'
check "one probe for thirteen" "$(calls 'compare\(headRef')" 1

# max_branches: the rest are counted, not listed.
now_collect_branches "$out" shop '["staging","main","dev"]' 48 3 100 2>/dev/null
check "max_branches" "$(jq -c '[.compared, .skipped, [.items[].branch]]' "$out")" \
  '[3,3,["feat/a b#c","feat/sav/csv","wip/odd","feat/basetie","docs/orphan"]]'

# The clock fixes the window: a day later with a 24 h window, one page, and the
# day period.
: >"$STUB_LOG"
ORGAMI_NOW_EPOCH=1796882400 now_collect_branches "$out" shop '["staging","main"]' 24 30 100 2>/dev/null
check "day period" "$(jq -s -r '[.[] | select(.[1] == "-i")] | [length, .[0][2]] | @tsv' "$STUB_LOG")" \
  "$(printf '1\trepos/acme/shop/activity?time_period=day&per_page=100')"
check "day window candidates" "$(jq .candidates "$out")" 8

# The page cap: ten pages read, the rest left, truncated said.
act=$tmp/act
mkdir -p "$act"
for p in $(seq 1 12); do
  jq -n --argjson p "$p" '[range(0; 5) as $j | {id: ($p * 10 + $j), activity_type: "push",
    ref: "refs/heads/gen/p\($p)-\($j)", timestamp: "2026-12-09T10:00:00Z", actor: {login: "bob"}}]' >"$act/activity-$p.json"
done
: >"$STUB_LOG"
ACT_DIR=$act now_collect_branches "$out" shop '["staging","main"]' 48 30 100 2>/dev/null
check "page cap" "$(jq -c '[.events, .candidates, .truncated, .dropped.deleted, (.items | length)]' "$out")" '[50,50,true,50,0]'
check "page cap calls" "$(calls '/activity\?')" 10
check "probe chunks of 40" "$(jq -s -c '[.[] | select(any(.[]; test("compare\\(headRef"))) | [.[] | select(test("^b[0-9]+="))] | length]' "$STUB_LOG")" '[40,10]'

# Failures: 1, one line, nothing on stdout, the previous reading untouched.
before=$(cat "$out")
for f in GH_FAIL_ACTIVITY GH_FAIL_PROBE; do
  stdout=$(env "$f=1" bash -c 'source lib/common.sh; source lib/now_collect.sh; now_collect_branches "$@"' _ \
    "$out" shop '["staging","main"]' 48 30 100 2>"$tmp/err") && st=0 || st=$?
  check "$f status" "$st" 1
  check "$f stdout" "$stdout" ""
  check "$f one line" "$(wc -l <"$tmp/err" | tr -d ' ')" 1
  check "$f keeps the file" "$(cat "$out")" "$before"
  cp "$tmp/err" "$tmp/err.$f"
done
check "activity failure says why" "$(cat "$tmp/err.GH_FAIL_ACTIVITY")" \
  "branches shop: activity page 1 failed: Not Found (HTTP 404)"
check "probe failure says why" "$(cat "$tmp/err.GH_FAIL_PROBE")" \
  "branches shop: branch probe failed: Something went wrong while executing your query."
now_collect_branches "$out" shop '"staging"' 48 30 100 2>"$tmp/err" && st=0 || st=$?
check "bad trunks" "$st:$(wc -l <"$tmp/err" | tr -d ' ')" "1:1"
check "no stray temp files" "$(find "$tmp/out" -name '*.json.*' | wc -l | tr -d ' ')" 0

# An empty answer is never a good one. jq 1.6 lets `jq -e` pass on no input,
# so a compare that answered nothing must still read as a failed compare.
GH_EMPTY_COMPARE=1 now_collect_branches "$out" shop '["staging","main","dev"]' 48 30 100 2>/dev/null
check "empty compare is a compare error" \
  "$(jq -c '[.compared, .skipped, ([.items[] | select(.unrelated | not) | .compare_error] | unique)]' "$out")" '[0,0,[true]]'

# A merged or closed pull request ends the branch's work only up to its end:
# a branch kept after a squash-merge and pushed to again is new work.
ok "probe asks when a PR ended" "$(jq -n -r -L lib 'include "now_collect"; nc_probe_query(1; 1) | test("mergedAt closedAt")')"
drops=$(jq -n -c -L lib 'include "now_collect";
  def c($b; $e; $pr): {branch: $b, epoch: $e, pushed_at: "x", author: "a",
    ref: {associatedPullRequests: {nodes: [$pr + {headRefName: $b}]}}, cmp: [{trunk: "dev", ahead: 2, behind: 0}]};
  [c("reused"; 1796817600; {state: "MERGED", mergedAt: "2026-12-08T12:00:00Z", closedAt: "2026-12-08T12:00:00Z"}),
   c("merged"; 1796731230; {state: "MERGED", mergedAt: "2026-12-08T12:00:00Z", closedAt: "2026-12-08T12:00:00Z"}),
   c("reopened"; 1796817600; {state: "CLOSED", mergedAt: null, closedAt: "2026-12-08T12:00:00Z"}),
   c("closed"; 1796700000; {state: "CLOSED", mergedAt: null, closedAt: "2026-12-08T12:00:00Z"}),
   c("undated"; 1796817600; {state: "MERGED"})]
  | nc_classify(100) | [.dropped.merged_pr, .dropped.closed_pr, [.kept[].branch]]')
check "pushed after the PR ended is kept" "$drops" '[2,1,["reused","reopened"]]'

# A spent budget stops the compares like max_branches does: the reading is
# written with what was compared, the rest counted, and the cut said.
start=$SECONDS
NOW_SOURCE_BUDGET=3 GH_SLOW_COMPARE=1 now_collect_branches "$out" shop '["staging","main","dev"]' 48 30 100 2>"$tmp/err" && st=0 || st=$?
check "budget status" "$st:$(cat "$tmp/err")" "0:"
check "budget cut" "$(jq -c '[.ok, .out_of_time, .truncated, (.compared + .skipped > .compared)]' "$out")" '[true,true,true,true]'
ok "budget stops in time" "$( ((SECONDS - start <= 5)) && echo true || echo false)"
now_collect_branches "$out" shop '["staging","main","dev"]' 48 30 100 2>/dev/null
check "budget not spent" "$(jq -c '[.out_of_time, .truncated]' "$out")" '[false,false]'

# Inside a refresh, scratch goes in its work dir, which its trap removes when
# the deadline kills the run; a killed collector cleans up nothing itself.
mkdir -p "$tmp/work"
: >"$tmp/tmpdirs"
(_NOW_WORK=$tmp/work; export STUB_TMPDIR_LOG=$tmp/tmpdirs
  now_collect_branches "$out" shop '["staging","main"]' 48 30 100 2>/dev/null
  now_collect_prs "$tmp/out/prs.json" '["shop"]' 2>/dev/null)
check "scratch in the refresh work dir" "$(sort -u "$tmp/tmpdirs")" "$tmp/work"

[[ $fail == 0 ]] && echo "now_collect: ok"
exit "$fail"
