#!/usr/bin/env bash
# A personal account is mapped only through the repositories named for it, and a
# company can read GitHub as a gh account other than the active one:
#
#   - init accepts a personal account with --include and writes owner_type
#     "user"; without --include it refuses, saying why; an organization's
#     config is written exactly as before, with neither key
#   - --gh-user is the account init's own probes read as, it is written as
#     gh_user, and a login gh does not hold is refused before anything is written
#   - every later command exports that account's token as GH_TOKEN, a GH_TOKEN
#     already set wins, and a child started for another company does not
#     inherit it
#   - scan reads each included repository on its own (repos/, never the
#     account's list), names the one it cannot read and maps the rest
#   - pull and daily search with repo: qualifiers, five to a search, never
#     org: or --owner; results are merged and de-duplicated, an unreadable repo
#     is named and left out
#
# Stub gh earlier on PATH logs every call with the GH_TOKEN it saw, serves
# fixture repositories, searches and clones from local repos. No network, no
# token, nothing pushed.
set -euo pipefail

cd "$(dirname "${BASH_SOURCE[0]}")/.."
root=$PWD

tmp=$(mktemp -d)
trap 'rm -rf "$tmp"' EXIT
home="$tmp/home" stub="$tmp/stub" bin="$tmp/bin"
mkdir -p "$home" "$stub/src" "$bin"

fail=0
check() { [[ $2 == "$3" ]] || { echo "FAIL $1: expected '$3', got '$2'" >&2; fail=1; }; }
has() { [[ $2 == *"$3"* ]] || { echo "FAIL $1: no '$3' in: $2" >&2; fail=1; }; }
lacks() { [[ $2 != *"$3"* ]] || { echo "FAIL $1: '$3' should not be in: $2" >&2; fail=1; }; }

# The logins gh holds, and the repositories GitHub hides from every one of them.
printf '%s\n' Oldault >"$stub/logins"
printf '%s\n' g >"$stub/hidden"

cat >"$bin/gh" <<'GH'
#!/usr/bin/env bash
# Stub gh. One line per call: the GH_TOKEN it ran with, a tab, its argv.
set -euo pipefail
printf '%s\t%s\n' "${GH_TOKEN:-}" "$*" >>"$STUB/calls"
jqexpr() { while [[ $# -gt 0 && $1 != --jq ]]; do shift; done; echo "${2:-.}"; }
case "$1 ${2-}" in
  "auth status") echo "  - Token scopes: 'gist', 'read:org', 'repo'"; exit 0 ;;
  "auth token")
    user=""
    while [[ $# -gt 0 ]]; do [[ $1 == -u ]] && user=$2; shift; done
    grep -qxF "$user" "$STUB/logins" && { echo "tok-$user"; exit 0; }
    echo "no oauth token found for github.com account $user" >&2
    exit 1 ;;
  "config get") exit 0 ;;
esac
case "$1 ${2-}" in
  "api orgs/acme"*) echo acme ;;
  "api orgs/"*) echo 'gh: Not Found (HTTP 404)' >&2; exit 1 ;;
  "api users/acme") echo Organization ;;
  "api users/"*/repos*) echo "a personal account's repo list was asked for" >&2; exit 1 ;;
  "api users/"*) echo User ;;
  "api repos/"*)
    slug=${2#repos/}
    name=${slug#*/}
    grep -qxF "$name" "$STUB/hidden" && { echo 'gh: Not Found (HTTP 404)' >&2; exit 1; }
    jq -n --arg o "${slug%%/*}" --arg n "$name" '{name: $n, description: null, language: "Go",
      archived: false, private: true, fork: false, pushed_at: "2026-01-01T00:00:00Z",
      default_branch: "main", topics: [], html_url: ("https://github.com/" + $o + "/" + $n),
      size: 1, open_issues_count: 0}' | jq -rc "$(jqexpr "$@")"
    ;;
  "api graphql")
    q=""
    for a in "$@"; do [[ $a == q=* ]] && q=${a#q=}; done
    echo "$q" >>"$STUB/queries"
    # One pull request per named repository, and the same pull request in
    # every answer, which the merge has to keep once.
    jq -n --arg q "$q" '
      def pr($r; $n): {number: $n, title: "t", url: "https://github.com/nextrie/\($r)/pull/\($n)",
        repository: {name: $r}, author: {login: "dev"}, createdAt: "2026-03-03T09:00:00Z",
        mergedAt: "2026-03-03T10:00:00Z", additions: 1, deletions: 1, changedFiles: 1, bodyText: "",
        labels: {nodes: []}, reviews: {nodes: []}, reviewThreads: {nodes: []}};
      ([$q | scan("repo:[^/ ]+/([^ ]+)") | .[0]] | map(pr(.; 1)) + [pr("a"; 99)]) as $n
      | {data: {search: {issueCount: ($n | length), pageInfo: {hasNextPage: false, endCursor: null}, nodes: $n}}}'
    ;;
  "search commits")
    echo "$*" >>"$STUB/commit-searches"
    repos=()
    while [[ $# -gt 0 ]]; do [[ $1 == --repo ]] && repos+=("${2#*/}"); shift; done
    printf '%s\n' "${repos[@]}" | jq -Rsc 'split("\n") | map(select(. != "")) | map({
      repository: {name: .}, sha: ("sha-" + .), author: {login: "dev"},
      commit: {message: (if . == "f" then "pushed straight to main" else "m (#1)" end), author: {date: "2026-03-03T09:00:00Z", name: "dev"}}})'
    ;;
  "repo clone")
    git clone -q "$STUB/src/${3#*/}" "$4"
    ;;
  *) echo "stub gh: unexpected: $*" >&2; exit 1 ;;
esac
GH
chmod +x "$bin/gh"

for r in a b c d e f g; do
  mkdir -p "$stub/src/$r"
  git -C "$stub/src/$r" init -q -b main
  echo "$r" >"$stub/src/$r/README.md"
  git -C "$stub/src/$r" add -A
  git -C "$stub/src/$r" -c user.name=t -c user.email=t@t commit -qm init
done

# orgami <args...> — status in $rc, stderr in $err, stdout in $out. No token
# from the environment unless the caller passes one.
orgami() {
  rc=0
  : >"$stub/calls"
  out=$(env -u GH_TOKEN -u GITHUB_TOKEN -u ORGAMI_GH_USER PATH="$bin:$PATH" STUB="$stub" \
    ORGAMI_HOME="$home" "$@" 2>"$tmp/err" </dev/null) || rc=$?
  err=$(cat "$tmp/err")
}
calls() { cat "$stub/calls"; }

# --- init -----------------------------------------------------------------------
orgami "$root/bin/orgami" init solo --org nextrie --no-docs
check "a personal account without --include is refused" "$rc" 1
has "the refusal says what it is" "$err" "nextrie is a personal account"
has "the refusal names the flag" "$err" "--include <repo,...>"
[[ ! -e $home/solo ]] || { echo "FAIL a refused init left a company directory" >&2; fail=1; }

orgami "$root/bin/orgami" init solo --org nextrie --include a,b,c,d,e,f,g --no-docs
check "a personal account with --include is accepted" "$rc" 0
has "and set up where it says" "$out" "created $home/solo"
has "a repo the token cannot read is said at init" "$err" "the gh token cannot read nextrie/g"
cfg=$home/solo/config.json
check "owner_type written" "$(jq -r .owner_type "$cfg")" user
check "include written" "$(jq -c .include "$cfg")" '["a","b","c","d","e","f","g"]'
lacks "init never lists the account's repos" "$(calls)" "users/nextrie/repos"

orgami "$root/bin/orgami" init acme --org acme --no-docs --include a
check "an organization's init" "$rc" 0
check "an organization's config has the keys it always had" "$(jq -c 'keys_unsorted' "$home/acme/config.json")" \
  '["company","org","docs_repo","docs_path","daily","daily_at","exclude","include","report_model"]'

# The account that can read the repos is not gh's active one here.
orgami "$root/bin/orgami" init mz --org nextrie --include a,b,c,d,e,f,g --no-docs --gh-user Oldault
check "init a personal account with --gh-user" "$rc" 0
check "both written" "$(jq -c '[.owner_type, .gh_user]' "$home/mz/config.json")" '["user","Oldault"]'

jq '.owner_type = "team"' "$cfg" >"$tmp/c" && mv "$tmp/c" "$cfg"
orgami env ORGAMI_COMPANY=solo "$root/bin/orgami" pull
check "an owner_type that is neither" "$rc" 1
has "is named" "$err" "owner_type 'team'"
# A personal account set up as an organization still meets the refusal it
# always did, which now names --include.
jq 'del(.owner_type)' "$cfg" >"$tmp/c" && mv "$tmp/c" "$cfg"
orgami env ORGAMI_COMPANY=solo "$root/bin/orgami" scan
check "a personal account set up as an org" "$rc" 1
has "is refused, naming --include" "$err" "nextrie is a personal account, and solo is set up as an organization"

# --- scan: each included repo read on its own -----------------------------------
orgami env ORGAMI_COMPANY=mz "$root/bin/orgami" scan --jobs 2
check "scan for a personal account" "$rc" 0
check "one repos/ read per included repo, no list" \
  "$(calls | awk -F'\t' '$2 ~ /^api / {print $2}' | sed 's/ --jq.*//' | sort -u | tr '\n' ' ')" \
  "api repos/nextrie/a api repos/nextrie/b api repos/nextrie/c api repos/nextrie/d api repos/nextrie/e api repos/nextrie/f api repos/nextrie/g "
check "the listing has the org list's shape" \
  "$(jq -c '[.[0] | keys[]]' "$home/mz/cache/repos/list.json")" \
  '["archived","default_branch","description","fork","html_url","language","name","open_issues_count","private","pushed_at","size","topics"]'
check "the readable ones are mapped" \
  "$(jq -c '[.nodes[] | select(.kind == "repo") | .name] | sort' "$home/mz/map/graph.json")" '["a","b","c","d","e","f"]'
has "the hidden one is named" "$err" "could not read nextrie/g"
has "with the account it read as" "$err" "orgami reads GitHub as Oldault (gh_user)"
printf '%s\n' a b c d e f g >"$stub/hidden"
orgami env ORGAMI_COMPANY=mz "$root/bin/orgami" scan --jobs 2
check "nothing readable stops the scan" "$rc" 1
has "and says which account could not" "$err" "GitHub shows none of the repositories mz includes"
printf '%s\n' g >"$stub/hidden"

# --- pull: repo: qualifiers, five to a search -----------------------------------
jq '.owner_type = "user" | .include = []' "$cfg" >"$tmp/c" && mv "$tmp/c" "$cfg"
orgami env ORGAMI_COMPANY=solo "$root/bin/orgami" pull
check "a personal account with no include list" "$rc" 1
has "says to name the repos" "$err" "includes no repository"

: >"$stub/queries"
orgami env ORGAMI_COMPANY=mz "$root/bin/orgami" pull --since 2026-03-02 --until 2026-03-08
check "pull for a personal account" "$rc" 0
check "two searches, five repos and one" "$(cat "$stub/queries")" \
"is:pr is:merged merged:2026-03-02..2026-03-08 repo:nextrie/a repo:nextrie/b repo:nextrie/c repo:nextrie/d repo:nextrie/e
is:pr is:merged merged:2026-03-02..2026-03-08 repo:nextrie/f"
lacks "never an org: or user: search" "$(cat "$stub/queries")" "org:"
has "the hidden repo is named" "$err" "not read: nextrie/g"
has "with the gh_user to change" "$err" '"gh_user"'
c=$home/mz/cache/prs/2026-W10.json
check "merged and de-duplicated" "$(jq -c '[.prs[].url | sub(".*/nextrie/"; "")] | sort' "$c")" \
  '["a/pull/1","a/pull/99","b/pull/1","c/pull/1","d/pull/1","e/pull/1","f/pull/1"]'
check "the cache says what was read" "$(jq -c '[.repos, .unreadable]' "$c")" \
  '[["a","b","c","d","e","f"],["g"]]'

: >"$stub/queries"
orgami env ORGAMI_COMPANY=acme "$root/bin/orgami" pull --since 2026-03-02 --until 2026-03-08
check "pull for an organization" "$rc" 0
check "still one org: search" "$(cat "$stub/queries")" "org:acme is:pr is:merged merged:2026-03-02..2026-03-08"
check "an organization's cache has the keys it always had" \
  "$(jq -c 'keys_unsorted' "$home/acme/cache/prs/2026-W10.json")" \
  '["company","org","week","since","until","issue_count","prs"]'

# --- daily: the three searches and the commit search, all by repo ---------------
: >"$stub/queries"
: >"$stub/commit-searches"
orgami env ORGAMI_COMPANY=mz "$root/bin/orgami" daily --date 2026-03-03 --stats-only
check "daily for a personal account" "$rc" 0
check "six searches, each naming at most five repos" \
  "$(awk '{n = gsub(/repo:/, "&"); print (n <= 5 && n > 0)}' "$stub/queries" | sort -u):$(wc -l <"$stub/queries" | tr -d ' ')" "1:6"
lacks "daily never searches org:" "$(cat "$stub/queries")" "org:"
check "commits searched by repo, five at most" "$(cat "$stub/commit-searches")" \
"search commits --repo nextrie/a --repo nextrie/b --repo nextrie/c --repo nextrie/d --repo nextrie/e --author-date 2026-03-03 --limit 100 --json repository,sha,commit,author
search commits --repo nextrie/f --author-date 2026-03-03 --limit 100 --json repository,sha,commit,author"
check "the day's figures" "$(jq -c '[.merged, .commits]' <<<"$out")" '[7,6]'
# A commit message with no (#N) is work that never had a pull request: it has to
# stay in the day, as one commit outside a PR, not vanish from the cache.
check "a commit with no pull request is kept" "$(jq -c '.commits_outside_prs' <<<"$out")" '1'

: >"$stub/queries"
orgami env ORGAMI_COMPANY=acme "$root/bin/orgami" daily --date 2026-03-03 --stats-only
check "daily for an organization" "$rc" 0
check "still org: searches" "$(cat "$stub/queries")" \
"org:acme is:pr is:merged merged:2026-03-03
org:acme is:pr created:2026-03-03
org:acme is:pr is:open updated:2026-03-03"
check "and one --owner commit search" "$(tail -1 "$stub/commit-searches")" \
  "search commits --owner acme --author-date 2026-03-03 --limit 100 --json repository,sha,commit,author"

# --- doctor: the account, and each included repo --------------------------------
orgami env ORGAMI_COMPANY=mz "$root/bin/orgami" doctor --json
check "doctor's gh account line" \
  "$(jq -c '.checks[] | select(.name == "gh account") | [.ok, .blocking, (.detail | test("Oldault \\(gh_user\\), which cannot read g \\(can read a, b, c, d, e, f\\)")), (.fix | test("gh_user"))]' <<<"$out")" \
  '[false,false,true,true]'
printf '%s\n' a b c d e f g >"$stub/hidden"
orgami env ORGAMI_COMPANY=mz "$root/bin/orgami" doctor --json
check "a personal account that can read none of its repos blocks" \
  "$(jq -c '.checks[] | select(.name == "gh account") | [.ok, .blocking]' <<<"$out")" '[false,true]'
printf '%s\n' g >"$stub/hidden"
jq '.gh_user = "Nobody"' "$home/mz/config.json" >"$tmp/c" && mv "$tmp/c" "$home/mz/config.json"
orgami env ORGAMI_COMPANY=mz "$root/bin/orgami" doctor --json
check "a gh_user with no login blocks" \
  "$(jq -c '.checks[] | select(.name == "gh account") | [.ok, .blocking, .fix]' <<<"$out")" \
  '[false,true,"gh auth login, then pick Nobody"]'
orgami env ORGAMI_COMPANY=acme "$root/bin/orgami" doctor --json
check "an organization's line names the active account" \
  "$(jq -r '.checks[] | select(.name == "gh account") | .detail' <<<"$out")" \
  "acme reads GitHub as gh's active account, which can read a"

[[ $fail == 0 ]] || exit 1
echo "personal-owner: include only, repos read one by one, repo: searches in fives, org: unchanged, doctor names the account"
