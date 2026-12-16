#!/usr/bin/env bash
# The docs repo, which holds orgami's own output:
#
#   - a dedicated one is never mapped, since every repo its cards mention would
#     become a reference out of it
#   - one that is also code, named in include, is mapped, without the docs_path
#     folder: a repo the map mentions there is no edge, a repo the code
#     mentions is, and a rescan through fetch and reset --hard strips it again
#   - when the docs repo is all there is to read, the death says how to map it
#   - only a docs repo in the organization is the docs repo, and the folder
#     taken out is never the checkout itself or anything outside it
#
# A full scan with a stub `gh` that clones local repositories in a temp
# directory. No network, no token, nothing pushed.
set -euo pipefail

cd "$(dirname "${BASH_SOURCE[0]}")/.."
root=$PWD

tmp=$(mktemp -d)
trap 'rm -rf "$tmp"' EXIT

fail=0
check() {
  if [[ $2 == "$3" ]]; then echo "ok   $1"; else
    echo "FAIL $1: expected '$3', got '$2'" >&2; fail=1
  fi
}

home="$tmp/home" stub="$tmp/stub" bin="$tmp/bin" scratch="$tmp/t"
mkdir -p "$home/acme/map" "$stub/src" "$bin" "$scratch"
echo '{"default": "acme"}' >"$home/config.json"

repo() {
  local d="$stub/src/$1"
  mkdir -p "$d"
  git -C "$d" init -q -b main
  shift
  while (($#)); do
    mkdir -p "$(dirname "$d/$1")"
    printf '%s\n' "$2" >"$d/$1"
    shift 2
  done
  git -C "$d" add -A
  git -C "$d" -c user.name=t -c user.email=t@t commit -qm init
}
# app is code that also carries the map in orgami/: the card there names lib
# and billing, the code names lib alone.
repo app \
  src/main.go $'package main\n// see github.com/acme/lib' \
  orgami/repos/app.md 'calls github.com/acme/billing, built on github.com/acme/lib' \
  orgami/README.md 'the map of github.com/acme/billing'
repo lib README.md 'lib'
repo billing README.md 'billing'

jq -n '[("app", "lib", "billing") | {name: ., description: null, language: "Go",
  archived: false, private: false, fork: false, pushed_at: "2026-01-01T00:00:00Z",
  default_branch: "main", topics: [], html_url: ("https://github.com/acme/" + .),
  size: 1, open_issues_count: 0}]' >"$stub/repos.json"

cat >"$bin/gh" <<'GH'
#!/usr/bin/env bash
set -euo pipefail
case "$1 ${2-}" in
  "api orgs/"*)
    while [[ $# -gt 0 && $1 != --jq ]]; do shift; done
    jq -c "$2" "$STUB/repos.json"
    ;;
  "api users/"*) echo Organization ;;
  "repo clone") git clone -q "$STUB/src/${3#*/}" "$4" ;;
  *) exit 1 ;;
esac
GH
chmod +x "$bin/gh"

config() {
  jq -n --arg docs "$1" --arg path "$2" --argjson incl "$3" \
    '{org: "acme", docs_repo: $docs, docs_path: $path, include: $incl}' >"$home/acme/config.json"
}
scan() {
  PATH="$bin:$PATH" STUB="$stub" ORGAMI_HOME="$home" ORGAMI_COMPANY=acme ORGAMI_AUTOUPDATE=0 \
    XDG_STATE_HOME="$tmp/state" XDG_CONFIG_HOME="$tmp/config" TMPDIR="$scratch" \
    "$root/bin/orgami" scan --jobs 2 >"$tmp/out" 2>"$tmp/err"
}
g="$home/acme/map/graph.json"
repos() { jq -c '[.nodes[] | select(.kind == "repo") | .name] | sort' "$g"; }
refs() { jq -c '[.edges[] | select(.kind == "references") | [.from, .to, .evidence]] | sort' "$g"; }

# --- a dedicated docs repo is skipped ------------------------------------------
config "git@github.com:acme/app.git" orgami '[]'
scan || { echo "FAIL scan with a dedicated docs repo:" >&2; cat "$tmp/err" >&2; exit 1; }
check "a docs repo include does not name is not mapped" "$(repos)" '["billing","lib"]'
check "and the log says it was skipped" \
  "$(grep -c 'skipped the docs repo' "$tmp/err")" "1"

# --- a docs repo that is also code, named in include --------------------------
config "git@github.com:acme/app.git" orgami '["app", "lib", "billing"]'
scan || { echo "FAIL scan with app included:" >&2; cat "$tmp/err" >&2; exit 1; }
check "a docs repo include names is mapped" "$(repos)" '["app","billing","lib"]'
check "from its code, never from the map in its docs_path" \
  "$(refs)" '[["repo:app","repo:lib","src/main.go:2"]]'
check "the folder is not in the checkout the readers saw" \
  "$([[ -e $home/acme/cache/src/app/orgami ]] && echo present || echo gone)" "gone"
check "the rest of the checkout is" \
  "$([[ -f $home/acme/cache/src/app/src/main.go ]] && echo present || echo gone)" "present"

# A second scan fetches and resets, which puts the folder back; it is taken out
# again before anything reads it.
scan || { echo "FAIL rescan:" >&2; cat "$tmp/err" >&2; exit 1; }
check "a rescan through fetch strips it again" "$(refs)" '[["repo:app","repo:lib","src/main.go:2"]]'

# --- only the docs repo, and include does not name it -------------------------
config "https://github.com/acme/app" orgami '[]'
jq 'map(select(.name == "app"))' "$stub/repos.json" >"$tmp/r" && mv "$tmp/r" "$stub/repos.json"
st=0
scan || st=$?
check "nothing left to read is a death" "$st" "1"
check "which says how to map a docs repo that is also code" \
  "$(grep -c 'a docs repo that is also code is mapped once include' "$tmp/err")" "1"

# --- which repo is the docs repo, and what may be removed ----------------------
(
  # shellcheck source=../lib/common.sh
  source lib/common.sh
  # shellcheck source=../lib/profile.sh
  source lib/profile.sh
  # shellcheck source=../lib/scan.sh
  source lib/scan.sh
  # shellcheck disable=SC2034 # read by cfg and scan_docs_name
  DIR="$tmp/cfg" ORG=Acme
  mkdir -p "$DIR"
  name() {
    jq -n --arg d "$1" '{docs_repo: $d}' >"$DIR/config.json"
    scan_docs_name || echo "(none)"
  }
  check "ssh url" "$(name git@github.com:acme/app.git)" "app"
  check "https url, owner in another case" "$(name https://github.com/ACME/app/)" "app"
  check "ssh:// url" "$(name ssh://git@github.com/acme/app.git)" "app"
  check "a docs repo in another owner is not this org's repo of that name" \
    "$(name git@github.com:elsewhere/app.git)" "(none)"
  check "no docs repo" "$(name '')" "(none)"

  co="$tmp/co"
  mkdir -p "$co/orgami" "$co/keep" "$tmp/outside"
  touch "$co/orgami/a.md" "$co/keep/b" "$tmp/outside/c"
  ln -s "$tmp/outside" "$co/out"
  ln -s keep "$co/inlink"
  for bad in . .. ../outside / "$tmp/outside" out keep/../.. "" inlink/ inlink//; do
    scan_strip_docs "$co" "$bad"
  done
  check "., .., an absolute path, a link in or out and empty remove nothing" \
    "$(find "$co/keep/b" "$tmp/outside/c" "$co/orgami/a.md" | wc -l | tr -d ' ')" "3"
  scan_strip_docs "$co" orgami/
  check "the folder itself is removed" \
    "$([[ -e $co/orgami ]] && echo present || echo gone)" "gone"
) || fail=1

check "the scan left nothing in its temp dir" "$(find "$scratch" -mindepth 1 | wc -l | tr -d ' ')" "0"

exit "$fail"
