#!/usr/bin/env bash
# A company can read GitHub as a gh account other than the active one, the one
# that can see its repositories (gh_user, set by `init --gh-user`):
#
#   - init's own probes already read as that account, the login is written as
#     gh_user, and one gh holds no login for is refused before anything is
#     written
#   - every later command exports that account's token as GH_TOKEN, read from
#     gh's keyring with `gh auth token -u`; a GH_TOKEN already set wins, and gh
#     is not asked
#   - a process started by a command for one company and running for another
#     drops the first one's token instead of reading GitHub as it
#   - a gh_user with no login stops every command, saying how to add it
#
# Stub gh earlier on PATH logs every call with the GH_TOKEN it saw. No network,
# no token, nothing written outside the temp directory.
set -euo pipefail

cd "$(dirname "${BASH_SOURCE[0]}")/.."
root=$PWD

tmp=$(mktemp -d)
trap 'rm -rf "$tmp"' EXIT
home="$tmp/home" stub="$tmp/stub" bin="$tmp/bin"
mkdir -p "$home" "$stub" "$bin"

fail=0
check() { [[ $2 == "$3" ]] || { echo "FAIL $1: expected '$3', got '$2'" >&2; fail=1; }; }
has() { [[ $2 == *"$3"* ]] || { echo "FAIL $1: no '$3' in: $2" >&2; fail=1; }; }
lacks() { [[ $2 != *"$3"* ]] || { echo "FAIL $1: '$3' should not be in: $2" >&2; fail=1; }; }

# The logins gh holds.
printf '%s\n' Oldault >"$stub/logins"

cat >"$bin/gh" <<'GH'
#!/usr/bin/env bash
# Stub gh. One line per call: the GH_TOKEN it ran with, a tab, its argv.
set -euo pipefail
printf '%s\t%s\n' "${GH_TOKEN:-}" "$*" >>"$STUB/calls"
case "$1 ${2-}" in
  "auth status") echo "  - Token scopes: 'gist', 'read:org', 'repo'" ;;
  "auth token")
    user=""
    while [[ $# -gt 0 ]]; do [[ $1 == -u ]] && user=$2; shift; done
    grep -qxF "$user" "$STUB/logins" && { echo "tok-$user"; exit 0; }
    echo "no oauth token found for github.com account $user" >&2
    exit 1 ;;
  "config get") ;;
  "api orgs/"*) echo acme ;;
  "api repos/"*) echo "${2##*/}" ;;
  "api graphql")
    jq -n '{data: {search: {issueCount: 1, pageInfo: {hasNextPage: false, endCursor: null},
      nodes: [{number: 1, title: "t", url: "https://github.com/acme/api/pull/1", repository: {name: "api"}}]}}}' ;;
  *) echo "stub gh: unexpected: $*" >&2; exit 1 ;;
esac
GH
chmod +x "$bin/gh"

# orgami <args...> — status in $rc, stderr in $err, stdout in $out. No token
# from the environment unless the caller passes one.
orgami() {
  rc=0
  : >"$stub/calls"
  out=$(env -u GH_TOKEN -u GITHUB_TOKEN -u ORGAMI_GH_USER PATH="$bin:$PATH" STUB="$stub" \
    ORGAMI_HOME="$home" "$@" 2>"$tmp/err" </dev/null) || rc=$?
  err=$(cat "$tmp/err")
}
tokens() { awk -F'\t' '$2 !~ /^auth token/ {print $1}' "$stub/calls" | sort -u; }
pull_week() { orgami env "$@" "$root/bin/orgami" pull --since 2026-03-02 --until 2026-03-08; }

# --- init --gh-user ---------------------------------------------------------------
orgami "$root/bin/orgami" init other --org acme --no-docs --gh-user Nobody
check "a gh_user gh holds no login for" "$rc" 1
has "it says how to add the login" "$err" "gh has no login for Nobody — run: gh auth login, then pick Nobody"
[[ ! -e $home/other ]] || { echo "FAIL an init with a missing gh login left a directory" >&2; fail=1; }

orgami "$root/bin/orgami" init work --org acme --no-docs --gh-user Oldault
check "init --gh-user" "$rc:$err" "0:"
check "gh_user written" "$(jq -r .gh_user "$home/work/config.json")" Oldault
check "init's own probes read as that account" "$(tokens)" tok-Oldault
orgami "$root/bin/orgami" init plain --org acme --no-docs
check "an init without --gh-user" "$rc" 0
check "writes no gh_user" "$(jq 'has("gh_user")' "$home/plain/config.json")" false
check "and reads as gh's active account" "$(tokens)" ""

# --- the token every later command runs with --------------------------------------
pull_week ORGAMI_COMPANY=work
check "pull for a gh_user company" "$rc" 0
check "every gh call reads as gh_user" "$(tokens)" tok-Oldault
pull_week ORGAMI_COMPANY=work GH_TOKEN=mine
check "a GH_TOKEN already set wins" "$(tokens)" mine
lacks "and gh is not asked for another" "$(cat "$stub/calls")" "auth token"
pull_week ORGAMI_COMPANY=work GITHUB_TOKEN=theirs
check "so does a GITHUB_TOKEN" "$(cat "$stub/calls" | grep -c 'auth token' || true)" 0
# A process started by a command for work, now running for plain, which names
# no gh_user: orgami's own export is not the person's token, and is dropped.
pull_week ORGAMI_COMPANY=plain GH_TOKEN=tok-Oldault ORGAMI_GH_USER=Oldault
check "another company's gh_user is not inherited" "$rc:$(tokens)" "0:"
# The commands the hooks run read local files; they take the same token and
# answer as before.
orgami env ORGAMI_COMPANY=work "$root/bin/orgami" drafts --count
check "a local read for a gh_user company" "$rc:$out" "0:0"

jq '.gh_user = "Nobody"' "$home/work/config.json" >"$tmp/c" && mv "$tmp/c" "$home/work/config.json"
pull_week ORGAMI_COMPANY=work
check "a gh_user with no login stops the command" "$rc" 1
has "with the next step" "$err" "gh has no login for Nobody — run: gh auth login, then pick Nobody"
jq '.gh_user = "not a login"' "$home/work/config.json" >"$tmp/c" && mv "$tmp/c" "$home/work/config.json"
pull_week ORGAMI_COMPANY=work
check "a gh_user that is no login" "$rc" 1
has "is named" "$err" "gh_user 'not a login'"
jq '.gh_user = "Oldault"' "$home/work/config.json" >"$tmp/c" && mv "$tmp/c" "$home/work/config.json"

[[ $fail == 0 ]] || exit 1
echo "gh-user: init probes as it, every command exports it, a set GH_TOKEN wins, never inherited across companies"
