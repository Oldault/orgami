#!/usr/bin/env bash
# `orgami declare`: a draft PR as the declaration, the path that needs no Slack.
#
# A scratch repo with a bare origin (trunks staging and main) and a gh stub
# that logs its argv, copies every --body-file it is handed, and answers
# `pr list` from a file the test writes. Asserts the refusals (trunk, detached
# HEAD, no commit or only an empty one ahead, no terminal and no --yes), that
# --dry-run runs no push and no gh, that --yes pushes and opens a draft PR with
# the right base, title and block, and that an existing PR gets only its
# orgami block replaced, the rest of its body byte for byte, as GitHub holds it
# at the edit rather than at the lookup. Also: git runs with every prompt off
# and its own error shown, the title skips blank lines, an open PR keeps its
# base over --base, and a fork's PR in the reading is not taken for mine.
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
unset ORGAMI_COMPANY GH_TOKEN GITHUB_TOKEN GIT_SSH_COMMAND GIT_SSH GIT_TERMINAL_PROMPT
mkdir -p "$HOME" "$ORGAMI_HOME" "$XDG_STATE_HOME" "$tmp/bin"
export GH_LOG="$tmp/gh.log" GH_BODY="$tmp/gh.body" GH_LIST="$tmp/gh.list" GH_VIEW="$tmp/gh.view" PUSH_LOG="$tmp/push.log"
export GIT_ENV_LOG="$tmp/gitenv.log"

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
# git logs its pushes, so a test can say none happened, and the prompt
# settings of every call that talks to origin. GIT_FAIL_LSREMOTE makes
# ls-remote fail the way a key nobody can unlock does.
cat >"$tmp/bin/git" <<'EOF'
#!/usr/bin/env bash
for a in "$@"; do
  case $a in
    push | ls-remote)
      printf '%s TP=%s SSH=%s\n' "$a" "${GIT_TERMINAL_PROMPT-}" "${GIT_SSH_COMMAND-}" >>"$GIT_ENV_LOG"
      [[ $a == push ]] && printf '%s\n' "$*" >>"$PUSH_LOG"
      if [[ $a == ls-remote && -n ${GIT_FAIL_LSREMOTE-} ]]; then
        echo "git@github.com: Permission denied (publickey)." >&2
        echo "fatal: Could not read from remote repository." >&2
        exit 128
      fi
      break ;;
  esac
done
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
  # The description as GitHub holds it at the edit: GH_VIEW when a test has
  # changed it since the lookup, else the org's PR in GH_LIST.
  "pr view")
    if [[ -f $GH_VIEW ]]; then cat "$GH_VIEW"
    else jq '[.[] | select(.headRepositoryOwner.login == "acme")][0] | {body}' "$GH_LIST"; fi ;;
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
  : >"$GIT_ENV_LOG"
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
# Under timeout(1) a prompt would stop git until the deadline: none may be asked.
has "create: ls-remote asks no prompt" "$(cat "$GIT_ENV_LOG")" "ls-remote TP=0 SSH=ssh -o BatchMode=yes"
has "create: push asks no prompt" "$(cat "$GIT_ENV_LOG")" "push TP=0 SSH=ssh -o BatchMode=yes"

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
has "edit: the description is read again before the edit" "$(cat "$GH_LOG")" "pr view 412 --repo acme/shop --json body"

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

# The description changed between the lookup and the edit (a teammate during
# the prompt, a bot on the push): the edit splices what GitHub holds now.
jq -n '[{number: 412, url: "https://github.com/acme/shop/pull/412", body: "Old intro.", baseRefName: "staging",
  headRefName: "fix/sav/export", headRepositoryOwner: {login: "acme"}}]' >"$GH_LIST"
jq -n '{body: "Old intro.\n\n- [ ] a teammate added this"}' >"$GH_VIEW"
run "fresh body" --yes
check "fresh body: exits 0" "$rc" 0
has "fresh body: the teammate's line survives" "$(cat "$GH_BODY")" "- [ ] a teammate added this"
has "fresh body: the block is there" "$(cat "$GH_BODY")" "fresh body"
# Closed at the lookup, unclosed when read again: refused, never written over.
jq -n '{body: "a\n<!-- orgami:declare -->\nb"}' >"$GH_VIEW"
run "again" --yes
check "unclosed at the edit: refused" "$rc" 1
has "unclosed at the edit: says so" "$err" "never closes"
hasnt "unclosed at the edit: no edit" "$(cat "$GH_LOG")" "pr edit"
rm -f "$GH_VIEW"

# An open PR keeps its base: --base main against #412 into staging reports staging.
run "other base" --base main --yes --json
check "pr base over --base: exits 0" "$rc" 0
check "pr base over --base: json base is the PR's" "$(jq -r .base <<<"$out")" staging
has "pr base over --base: says so" "$err" "#412 targets staging, not main"
hasnt "pr base over --base: the plan names no main" "$err" "draft PR into main"

# A pasted intent opening with a blank line: the title is the first real line.
rm -f "$GH_LIST"
run $'  \n\nfix the export  \nmore' --yes
check "blank first line: exits 0" "$rc" 0
has "blank first line: the title is the first real line" "$(grep '^pr create' "$GH_LOG")" "--title fix the export --body-file"
run $' \n \t\n' --yes
check "only blank lines: refused" "$rc" 1
has "only blank lines: says so" "$err" "say what you are doing"
check "only blank lines: no gh" "$(gh_calls)" 0

# A user's ssh command keeps its options, BatchMode added; plink takes no -o.
GIT_SSH_COMMAND="ssh -i /keys/work" run "ssh opts" --yes
has "ssh command: kept, BatchMode added" "$(cat "$GIT_ENV_LOG")" "ls-remote TP=0 SSH=ssh -i /keys/work -o BatchMode=yes"
rgit -C "$SHOP" config core.sshCommand "/usr/bin/ssh -p 2222"
run "ssh config" --yes
has "core.sshCommand: kept, BatchMode added" "$(cat "$GIT_ENV_LOG")" "ls-remote TP=0 SSH=/usr/bin/ssh -p 2222 -o BatchMode=yes"
rgit -C "$SHOP" config --unset core.sshCommand
GIT_SSH_COMMAND="plink -batch" run "plink" --yes
has "plink: left as it is" "$(cat "$GIT_ENV_LOG")" "ls-remote TP=0 SSH=plink -batch"

# A credential nobody can enter: git's own words, not a network guess.
GIT_FAIL_LSREMOTE=1 run "locked key" --yes
check "ls-remote fails: refused" "$rc" 1
has "ls-remote fails: git's own message" "$err" "Permission denied (publickey)"
hasnt "ls-remote fails: not blamed on the network" "$err" "check the network"
hasnt "ls-remote fails: no create" "$(cat "$GH_LOG")" "pr create"

# The cached reading, for --dry-run: an open PR keeps its base there too, and
# a fork's PR with the same branch name is not mine.
nowdir=$ORGAMI_HOME/acme/cache/now
mkdir -p "$nowdir"
jq -n '{work: [{type: "pr", repo: "shop", number: 412, url: "https://github.com/acme/shop/pull/412",
  branch: "fix/sav/export", base: "staging"}]}' >"$nowdir/now.json"
run "reading" --base main --dry-run --json
check "reading, --base main: json base is the PR's" "$(jq -r .base <<<"$out")" staging
check "reading, --base main: edits #412" "$(jq -r .number <<<"$out")" 412
jq -n '{work: [{type: "pr", repo: "shop", number: 900, url: "https://github.com/acme/shop/pull/900",
  branch: "fix/sav/export", base: "main", cross_repo: true}]}' >"$nowdir/now.json"
run "reading" --dry-run --json
check "reading, fork PR: not taken for mine" "$(jq -r .action <<<"$out")" create
check "reading, fork PR: its base not taken" "$(jq -r .base <<<"$out")" staging
rm -f "$nowdir/now.json"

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
