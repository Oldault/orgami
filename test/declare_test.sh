#!/usr/bin/env bash
# `orgami declare`: a draft PR as the declaration, the path that needs no Slack.
#
# A scratch repo with a bare origin (trunks staging and main) and a gh stub
# that logs its argv, copies every --body-file it is handed, and answers
# `pr list` from a file the test writes. Asserts the refusals (trunk, detached
# HEAD, no commit or only an empty one ahead, no terminal and no --yes), that
# --dry-run runs no push and no gh, that --yes pushes and opens a draft PR with
# the right base, title and block, and that an existing PR gets only its
# orgami block replaced, the rest of its body byte for byte.
#
# Network-free: the origin is a local bare repo and gh is a stub.
set -euo pipefail

cd "$(dirname "${BASH_SOURCE[0]}")/.."
ROOT=$PWD

tmp=$(mktemp -d)
cleanup() { rm -rf "$tmp"; }
trap cleanup EXIT

export HOME="$tmp/home" ORGAMI_HOME="$tmp/orgami" XDG_STATE_HOME="$tmp/state"
export ORGAMI_NOW_EPOCH=1796817600 TZ=UTC # 2026-12-09 12:00 UTC
export GIT_CONFIG_NOSYSTEM=1 GIT_CONFIG_GLOBAL=/dev/null
export GIT_AUTHOR_NAME=alice GIT_AUTHOR_EMAIL=alice@acme.test GIT_COMMITTER_NAME=alice GIT_COMMITTER_EMAIL=alice@acme.test
unset ORGAMI_COMPANY GH_TOKEN GITHUB_TOKEN
mkdir -p "$HOME" "$ORGAMI_HOME" "$XDG_STATE_HOME" "$tmp/bin"
export GH_LOG="$tmp/gh.log" GH_BODY="$tmp/gh.body" GH_LIST="$tmp/gh.list" PUSH_LOG="$tmp/push.log"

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

REAL_GIT=$(command -v git)
export REAL_GIT
# git logs only its pushes, so a test can say none happened.
cat >"$tmp/bin/git" <<'EOF'
#!/usr/bin/env bash
for a in "$@"; do [[ $a == push ]] && { printf '%s\n' "$*" >>"$PUSH_LOG"; break; }; done
exec "$REAL_GIT" "$@"
EOF
cat >"$tmp/bin/gh" <<'EOF'
#!/usr/bin/env bash
printf '%s\n' "$*" >>"$GH_LOG"
prev=""
for a in "$@"; do
  [[ $prev == --body-file ]] && cp "$a" "$GH_BODY"
  prev=$a
done
case "$1 $2" in
  "pr list") if [[ -f $GH_LIST ]]; then cat "$GH_LIST"; else echo '[]'; fi ;;
  "pr create") echo "https://github.com/acme/shop/pull/501" ;;
  "pr edit") echo "https://github.com/acme/shop/pull/412" ;;
  *) echo "gh stub: no network here" >&2; exit 1 ;;
esac
EOF
# The shim is the dispatcher's case arm.
cat >"$tmp/bin/orgami" <<EOF
#!/usr/bin/env bash
set -euo pipefail
ROOT=$ROOT ORGAMI_BIN=\$0
source "\$ROOT/lib/common.sh"
c=\$1; shift; source "\$ROOT/lib/\$c.sh"; "cmd_\$c" "\$@"
EOF
chmod +x "$tmp/bin/"*
export PATH="$tmp/bin:$PATH"

# --- the scratch repository ----------------------------------------------------------

rgit() { "$REAL_GIT" "$@"; }
SHOP=$tmp/shop
ORIGIN=$tmp/remotes/acme/shop.git
mkdir -p "$tmp/remotes/acme"
rgit init -q --bare -b main "$ORIGIN"
rgit init -q -b main "$SHOP"
rgit -C "$SHOP" remote add origin "$ORIGIN"
mkdir -p "$SHOP/api/sav"
echo one >"$SHOP/api/sav/export.ts"
rgit -C "$SHOP" add -A
rgit -C "$SHOP" commit -q -m init
rgit -C "$SHOP" checkout -q -b staging
echo two >>"$SHOP/api/sav/export.ts"
rgit -C "$SHOP" commit -q -am "staging work"
rgit -C "$SHOP" push -q origin main staging
rgit -C "$SHOP" fetch -q origin

mkdir -p "$ORGAMI_HOME/acme"
cat >"$ORGAMI_HOME/acme/config.json" <<'EOF'
{"company": "acme", "org": "acme", "now": {"repos": ["shop"], "trunks": ["staging", "main"], "me": "alice"}}
EOF
echo '{"default": "acme"}' >"$ORGAMI_HOME/config.json"

# run <args...> — out, err, rc from inside the checkout, logs emptied. stdin
# is /dev/null: the tests have no terminal, as an agent's Bash tool has none.
run() {
  : >"$GH_LOG"
  : >"$PUSH_LOG"
  rm -f "$GH_BODY"
  rc=0
  out=$(cd "$SHOP" && orgami declare "$@" </dev/null 2>"$tmp/err") || rc=$?
  err=$(cat "$tmp/err")
}
gh_calls() { wc -l <"$GH_LOG" | tr -d ' '; }
pushes() { wc -l <"$PUSH_LOG" | tr -d ' '; }
head_sha() { rgit -C "$SHOP" rev-parse HEAD; }

# --- refusals ------------------------------------------------------------------------

run "fix the export" --yes
check "trunk: refused" "$rc" 1
has "trunk: says so" "$err" "staging is a trunk"
check "trunk: no gh" "$(gh_calls)" 0

rgit -C "$SHOP" checkout -q --detach
run "fix the export" --yes
check "detached: refused" "$rc" 1
has "detached: says so" "$err" "HEAD is detached"
rgit -C "$SHOP" checkout -q staging

rgit -C "$SHOP" checkout -q -b fix/sav/export
before=$(head_sha)
run "fix the export" --yes
check "no commit ahead: refused" "$rc" 1
has "no commit ahead: the message" "$err" "declare after your first commit — the draft PR needs one"
check "no commit ahead: no commit made" "$(head_sha)" "$before"
check "no commit ahead: no push" "$(pushes)" 0
check "no commit ahead: no gh" "$(gh_calls)" 0

rgit -C "$SHOP" commit -q --allow-empty -m "start"
before=$(head_sha)
run "fix the export" --yes
check "only an empty commit ahead: refused" "$rc" 1
has "only an empty commit ahead: the message" "$err" "declare after your first commit"
check "only an empty commit ahead: no commit made" "$(head_sha)" "$before"

echo three >>"$SHOP/api/sav/export.ts"
rgit -C "$SHOP" commit -q -am "export: one row per shop"
run "fix the export"
check "no tty, no --yes: refused" "$rc" 1
check "no tty, no --yes: the message" "$err" "orgami: this pushes and opens a draft PR — rerun with --yes"
check "no tty, no --yes: no push" "$(pushes)" 0
check "no tty, no --yes: no gh" "$(gh_calls)" 0

for z in ../../outside ../shop/api /elsewhere; do
  run "x" --zone "$z" --dry-run
  check "zone $z: refused" "$rc" 1
  has "zone $z: says so" "$err" "is not a path inside this checkout"
done
out=$(cd "$SHOP/api" && orgami declare "x" --zone sav/../sav/ --dry-run 2>/dev/null </dev/null)
has "zone: named from a subdirectory, from the top in the block" "$out" '| Zone: `api/sav`'

# --- dry run -------------------------------------------------------------------------

long="Export one row per shop in the SAV CSV, so the finance team can reconcile by store without a pivot
The old export grouped by region."
run "$long" --zone api/sav --zone ./api/sav/ --dry-run
check "dry-run: exits 0" "$rc" 0
check "dry-run: no push" "$(pushes)" 0
check "dry-run: no gh" "$(gh_calls)" 0
has "dry-run: the plan names repo, branch and base" "$out" "declare shop · fix/sav/export → draft PR into staging"
has "dry-run: the push it would make" "$out" "git push -u origin fix/sav/export    # origin does not have fix/sav/export (as of the last fetch)"
has "dry-run: the create it would run" "$out" "gh pr create --draft --base staging --head fix/sav/export --title"
has "dry-run: the block" "$out" "| <!-- orgami:declare -->"
has "dry-run: one zone, deduplicated" "$out" '| Zone: `api/sav`'
hasnt "dry-run: no repeated zone" "$out" '`api/sav`, `api/sav`'
check "dry-run: nothing on origin" "$(rgit -C "$ORIGIN" branch --list fix/sav/export)" ""

run "fix the export" --dry-run --json
check "dry-run --json: action" "$(jq -r .action <<<"$out")" create
check "dry-run --json: dry_run" "$(jq -r .dry_run <<<"$out")" true
check "dry-run --json: push" "$(jq -r .push <<<"$out")" true
check "dry-run --json: no url" "$(jq -r .url <<<"$out")" null
check "dry-run --json: no gh" "$(gh_calls)" 0

# --- --yes: push and open --------------------------------------------------------------

before=$(head_sha)
run "$long" --zone api/sav --yes
check "create: exits 0" "$rc" 0
check "create: stdout is the PR URL" "$out" "https://github.com/acme/shop/pull/501"
check "create: one push" "$(pushes)" 1
has "create: git push -u origin <branch>" "$(cat "$PUSH_LOG")" "push -u origin fix/sav/export"
check "create: origin has the branch at HEAD" "$(rgit -C "$ORIGIN" rev-parse refs/heads/fix/sav/export)" "$before"
check "create: no commit made" "$(head_sha)" "$before"
create=$(grep '^pr create' "$GH_LOG" || true)
has "create: a draft" "$create" "--draft"
has "create: the base" "$create" "--base staging"
has "create: the head" "$create" "--head fix/sav/export"
has "create: the repo" "$create" "--repo acme/shop"
title=$(sed -n 's/.*--title \(.*\) --body-file.*/\1/p' <<<"$create")
# Counted in characters by jq: LANG is unset here, where bash counts bytes.
check "create: title is the first line, cut to 72 characters" "$(jq -rn --arg t "$title" '$t | length')" 72
has "create: a cut title ends in an ellipsis" "$title" "…"
has "create: title starts with the intent" "$title" "Export one row per shop in the SAV CSV"
hasnt "create: title holds no second line" "$title" "old export"
body=$(cat "$GH_BODY")
check "create: body opens the block" "$(head -1 <<<"$body")" "<!-- orgami:declare -->"
check "create: body closes the block" "$(tail -1 <<<"$body")" "<!-- /orgami:declare -->"
has "create: body holds the whole intent" "$body" "The old export grouped by region."
has "create: body holds the zone" "$body" 'Zone: `api/sav`'
has "create: body holds the line" "$body" "Declared with orgami — the conversation happens in this PR's comments."
hasnt "create: no list call is left out" "$(cat "$GH_LOG")" "pr edit"

# Pushed and unchanged: a second declare with an open PR edits it, pushes nothing.
# Trailing spaces and no final newline: the parts an editor or a `jq -r` would change.
printf '%s' 'Intro written by hand.

<!-- orgami:declare -->
old intent
<!-- /orgami:declare -->

## Checklist
- [ ] tests' >"$tmp/body.md"
printf '  \ntrailing text with no newline\nno newline at the end' >>"$tmp/body.md"
jq -n --rawfile body "$tmp/body.md" '[
  {number: 777, url: "https://github.com/someone/shop/pull/777", body: "fork", baseRefName: "main",
   headRefName: "fix/sav/export", headRepositoryOwner: {login: "someone"}},
  {number: 412, url: "https://github.com/acme/shop/pull/412", body: $body, baseRefName: "staging",
   headRefName: "fix/sav/export", headRepositoryOwner: {login: "acme"}}]' >"$GH_LIST"

run "refund flow, take two" --zone api/sav/refunds --yes
check "edit: exits 0" "$rc" 0
check "edit: stdout is the PR URL" "$out" "https://github.com/acme/shop/pull/412"
check "edit: no push when origin is at HEAD" "$(pushes)" 0
hasnt "edit: no create" "$(cat "$GH_LOG")" "pr create"
has "edit: edits the org's PR, not the fork's" "$(grep '^pr edit' "$GH_LOG")" "pr edit 412 --repo acme/shop --body-file"
want=$(
  printf 'Intro written by hand.\n\n'
  printf '<!-- orgami:declare -->\nrefund flow, take two\n\nZone: `api/sav/refunds`\n\nDeclared with orgami — the conversation happens in this PR'"'"'s comments.\n<!-- /orgami:declare -->'
  printf '\n\n## Checklist\n- [ ] tests  \ntrailing text with no newline\nno newline at the end'
)
check "edit: block replaced, the rest byte for byte" "$(od -c "$GH_BODY")" "$(printf '%s' "$want" | od -c)"

# A body with no block gets it appended, the body kept as it was.
jq -n '[{number: 412, url: "https://github.com/acme/shop/pull/412", body: "Hand-written.\r\n", baseRefName: "staging",
  headRefName: "fix/sav/export", headRepositoryOwner: {login: "acme"}}]' >"$GH_LIST"
echo four >>"$SHOP/api/sav/export.ts"
rgit -C "$SHOP" commit -q -am "export: totals"
run "totals too" --yes --json
check "append: exits 0" "$rc" 0
check "append: pushes when origin is behind" "$(pushes)" 1
check "append: json action" "$(jq -r .action <<<"$out")" edit
check "append: json number" "$(jq -r .number <<<"$out")" 412
check "append: json push" "$(jq -r .push <<<"$out")" true
check "append: the body kept, the block after a blank line" "$(head -c 23 "$GH_BODY" | od -c)" \
  "$(printf 'Hand-written.\r\n\n<!-- or' | od -c)"
check "append: one block" "$(grep -c '<!-- orgami:declare -->' "$GH_BODY")" 1

# An unclosed block is not guessed at.
jq -n '[{number: 412, url: "https://github.com/acme/shop/pull/412", body: "a\n<!-- orgami:declare -->\nb", baseRefName: "staging",
  headRefName: "fix/sav/export", headRepositoryOwner: {login: "acme"}}]' >"$GH_LIST"
run "again" --yes
check "unclosed block: refused" "$rc" 1
has "unclosed block: says so" "$err" "never closes"
hasnt "unclosed block: no edit" "$(cat "$GH_LOG")" "pr edit"

# Origin moved ahead with commits this checkout lacks: never a force push.
rm -f "$GH_LIST"
other=$tmp/other
rgit clone -q "$ORIGIN" "$other"
rgit -C "$other" checkout -q fix/sav/export
echo theirs >"$other/theirs.txt"
rgit -C "$other" add theirs.txt
rgit -C "$other" commit -q -m theirs
rgit -C "$other" push -q origin fix/sav/export
echo mine >"$SHOP/mine.txt"
rgit -C "$SHOP" add mine.txt
rgit -C "$SHOP" commit -q -m mine
run "diverged" --yes
check "diverged: refused" "$rc" 1
has "diverged: says what to do" "$err" "git pull --rebase"
check "diverged: no push" "$(pushes)" 0

exit "$fail"
