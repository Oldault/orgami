#!/usr/bin/env bash
# The Now tab in map/orgami.html: the present-tense reading (cache/now/now.json)
# drawn as a page. The reading quotes people and expires in minutes, so the
# guards matter more than the layout: the tab is there only when `orgami web`
# asked for it (WEB_WITH_NOW=1), `orgami doc`'s render never carries it, and
# `publish` carries it only under now.publish. People's words stay data, the
# same reading renders the same bytes whatever the clock says, and a missing
# reading names the command that produces it.
#
# A synthetic reading (org acme, repo shop, alice/bob/carol) under a temp
# ORGAMI_HOME. No org, no token, no network; git is a stub that refuses a push.
set -euo pipefail

cd "$(dirname "${BASH_SOURCE[0]}")/.."
# shellcheck disable=SC2034  # ROOT is how web.sh finds lib/web and lib/now.jq
ROOT=$PWD

scratch=$(mktemp -d)
trap 'rm -rf "$scratch"' EXIT
export HOME="$scratch/home" XDG_STATE_HOME="$scratch/state" ORGAMI_HOME="$scratch/orgami"
export ORGAMI_COMPANY=acme ORGAMI_NOW_EPOCH=1796817420
mkdir -p "$HOME" "$XDG_STATE_HOME" "$ORGAMI_HOME" "$scratch/bin"
unset WEB_WITH_NOW WEB_OMIT_LIVE WEB_OMIT_COSTS

# shellcheck source=../lib/common.sh
source lib/common.sh
# shellcheck source=../lib/web.sh
source lib/web.sh

fail=0
check() {
  if [[ $2 == "$3" ]]; then echo "ok   $1"; else
    echo "FAIL $1: expected '$3', got '$2'" >&2; fail=1
  fi
}

# --- the company: the shared fixture, plus `now` set up and one reading -------------

cp -r test/fixtures/company "$ORGAMI_HOME/acme"
DIR="$ORGAMI_HOME/acme"
# shellcheck disable=SC2034  # COMPANY and ORG are read by web_render
COMPANY=acme
# shellcheck disable=SC2034
ORG=acme-inc
TZ=UTC touch -t 202608180612.40 "$DIR"/map/runbooks/*.md
base_config=$(cat "$DIR/config.json")
set_config() { # set_config <jq filter over the fixture config>
  jq "$1" <<<"$base_config" >"$DIR/config.tmp" && mv "$DIR/config.tmp" "$DIR/config.json"
}
set_config '.now = {repos: ["shop"], trunks: ["staging", "main", "dev"], hot: ["package-lock.json"],
                    people: [{name: "Alice", login: "alice"}, {name: "Bob", login: "bob"}]}'

# A title that tries to close the data block and run, with both quote kinds,
# and a declaration that tries to become markup. `<!--<script>` is the subtler
# one: it puts the HTML tokenizer where the data block's own `</script>` no
# longer closes it, and the app's scripts are swallowed as data.
evil_title='</script><script>alert("t1")</script> it'"'"'s "fixed" & <!--<script> done'
evil_decl='<img src=x onerror=alert(9)> starting on the invoices'
mkdir -p "$DIR/cache/now"
jq -n --arg title "$evil_title" --arg decl "$evil_decl" '
  def pr($n; $br; $base; $who; $updated; $files):
    {id: "pr:shop#\($n)", type: "pr", repo: "shop", number: $n,
     url: "https://github.com/acme/shop/pull/\($n)", branch: $br, base: $base, author: $who,
     updated: $updated, draft: false, files: $files, files_total: ($files | length),
     files_truncated: false, refs: [], slack_links: [], port_marker: false,
     quoted: {author: $who, title: "work on \($br)", body: ""}};
  {version: 1, company: "acme", org: "acme",
   generated: "2026-12-09T11:57:00Z", generated_epoch: 1796817420,
   window: {since: "2026-12-07T11:57:00Z", hours: 48},
   sources: {prs: {ok: true, count: 6}, branches: {ok: true, skipped: 0, truncated: false}, ci: {ok: true}},
   work: [
     (pr(101; "feat/sav/rbac"; "staging"; "alice"; "2026-12-09T10:57:00Z";
         ["api/sav/routes.ts", "api/sav/rbac.ts", "api/schema.ts", "package-lock.json"])
      | .draft = true
      | .slack_links = ["https://acme.slack.com/archives/C000TEST/p1796800000000100?thread_ts=1796800000.000100"]
      | .quoted.title = $title),
     pr(102; "fix/sav/export"; "staging"; "bob"; "2026-12-09T11:17:00Z";
        ["api/sav/routes.ts", "api/sav/export.ts", "api/schema.ts", "package-lock.json"]),
     {id: "branch:shop:fix/sav/csv", type: "branch", repo: "shop",
      url: "https://github.com/acme/shop/compare/staging...fix%2Fsav%2Fcsv",
      branch: "fix/sav/csv", base: "staging", ahead: 2, behind: 3, author: "carol",
      pushed_at: "2026-12-09T06:57:00Z", updated: "2026-12-09T06:57:00Z",
      files: ["api/sav/csv.ts"], files_total: 1, files_truncated: false, refs: [], slack_links: []},
     pr(103; "staging"; "main"; "carol"; "2026-12-09T09:00:00Z"; ["api/sav/routes.ts"]),
     pr(104; "port/main/sav-fix"; "main"; "bob"; "2026-12-09T09:00:00Z"; ["api/sav/export.ts"]),
     pr(105; "feat/sav/rbac-ui"; "feat/sav/rbac"; "alice"; "2026-12-09T09:00:00Z"; ["web/rbac.tsx"]),
     pr(106; "feat/old/thing"; "staging"; "carol"; "2026-11-20T09:00:00Z"; ["api/old.ts"])],
   trunks: [
     {repo: "shop", branch: "staging", state: "red", deploy: false,
      head: {sha: "aaaaaaa1111111111111111111111111111111111", url: "https://github.com/acme/shop/commit/aaaaaaa1111111111111111111111111111111111", date: "2026-12-09T11:00:00Z"},
      first_red: {sha: "9a1b2c3000000000000000000000000000000000", url: "https://github.com/acme/shop/commit/9a1b2c3000000000000000000000000000000000",
                  date: "2026-12-09T10:00:00Z", pr: 3902, pr_url: "https://github.com/acme/shop/pull/3902", merged_by: "bob"},
      last_green: {sha: "4d5e6f7000000000000000000000000000000000", url: "https://github.com/acme/shop/commit/4d5e6f7000000000000000000000000000000000"},
      unchecked_between: 2, failing: ["test-api", "lint"], flips: 0, read: 60},
     {repo: "shop", branch: "main", state: "green", deploy: false,
      head: {sha: "4d5e6f7000000000000000000000000000000000", url: "https://github.com/acme/shop/commit/4d5e6f7000000000000000000000000000000000", date: "2026-12-09T10:00:00Z"},
      first_red: null, last_green: {sha: "4d5e6f7000000000000000000000000000000000", url: "https://github.com/acme/shop/commit/4d5e6f7000000000000000000000000000000000"},
      unchecked_between: 0, failing: [], flips: 0, read: 60},
     {repo: "shop", branch: "dev", state: "running", deploy: false,
      head: {sha: "77aa001000000000000000000000000000000000", url: "https://github.com/acme/shop/commit/77aa001000000000000000000000000000000000", date: "2026-12-09T11:50:00Z"},
      first_red: null, last_green: null, unchecked_between: 0, failing: [], flips: 0, read: 60}],
   hot: {shop: ["api/schema.ts"]},
   declarations: [
     {id: "d1", url: "https://acme.slack.com/archives/C000TEST/p1796800000000100", epoch: 1796800000,
      quoted: {author: "Alice", date: "2026-12-09T07:06:40Z", text: "on sav rbac"}},
     {id: "d9", url: "https://acme.slack.com/archives/C000TEST/p1796810000000900", epoch: 1796810000,
      branches: ["feat/invoices"], quoted: {author: "carol", date: "2026-12-09T09:53:20Z", text: $decl}}],
   errors: []}' >"$DIR/cache/now/now.json"

page="$DIR/map/orgami.html"
data_of() { sed -n '/<script id="data"/,/<\/script>/p' "$1" | sed '1d;$d'; }
# Everything outside the data block: what the browser parses as markup.
markup_of() { awk '/<script id="data"/{skip=1} !skip{print} skip && /<\/script>/{skip=0}' "$1"; }

# --- doc's render: no flag, no tab, nothing from the reading ------------------------

web_render 2>/dev/null
data=$(data_of "$page")
check "without the flag the view is off" "$(jq -c '.views.now' <<<"$data")" '{"generated":null,"off":true}'
check "without the flag no title, branch, path or declaration reaches the page" \
  "$(grep -cE 'feat/sav/rbac|api/sav/routes\.ts|starting on the invoices|alert\("t1"\)|9a1b2c3' "$page" || true)" "0"
check "orgami doc calls web_render with no WEB_WITH_NOW" \
  "$(grep -c 'WEB_WITH_NOW' lib/doc.sh || true) $(grep -cE '^[[:space:]]*web_render[[:space:]]*$' lib/doc.sh)" "0 1"

# An exported flag is not a caller asking: sourcing web.sh drops it, so doc's
# plain `web_render` stays without the reading whatever the shell holds.
WEB_WITH_NOW=1 bash -c 'set -euo pipefail; export WEB_WITH_NOW; ROOT=$PWD; source lib/common.sh; source lib/web.sh
  DIR=$1 COMPANY=acme ORG=acme-inc web_render' _ "$DIR" 2>/dev/null
check "an exported WEB_WITH_NOW does not reach a plain web_render" "$(data_of "$page" | jq -c '.views.now.off')" "true"

# --- orgami web: the flag, the tab, the reading -------------------------------------

WEB_WITH_NOW=1 web_render 2>/dev/null
data=$(data_of "$page")
jq -e . >/dev/null 2>&1 <<<"$data" && echo "ok   the data block parses as JSON" ||
  { echo "FAIL the data block is not JSON" >&2; fail=1; }
v=$(jq -c '.views.now' <<<"$data")
check "with the flag the view carries the reading's time" \
  "$(jq -r '[.generated, .generated_text, .command] | join(" | ")' <<<"$v")" \
  "2026-12-09T11:57:00Z | 9 Dec 11:57 UTC | orgami now --refresh"
check "the counts per repo come from jq" \
  "$(jq -r '.repos[] | "\(.repo) \(.prs) \(.branches)"' <<<"$v")" "shop 6 1"
check "the limits are stated" \
  "$(jq -r '.limits | map(select(test("never pushed|other repositories|counted back"))) | length' <<<"$v")" "3"
check "trunks: each state, and the first red's merge as evidence" \
  "$(jq -r '[.trunks[] | "\(.branch)=\(.state)"] | join(" ")' <<<"$v") $(jq -r '.trunks[0].first_red | "\(.sha) #\(.pr) \(.merged_by) \(.pr_url)"' <<<"$v")" \
  "staging=red main=green dev=running 9a1b2c3 #3902 Bob https://github.com/acme/shop/pull/3902"
check "trunks: the last green links its commit" \
  "$(jq -r '.trunks[0].last_green.url' <<<"$v")" "https://github.com/acme/shop/commit/4d5e6f7000000000000000000000000000000000"
check "zones: peers grouped by the branch zone, the idle one left to the counts" \
  "$(jq -r '[.zones[] | "\(.zone):\(.count)"] | join(" ")' <<<"$v")" "sav:3"
check "zones: who, link, kind, age before the reading, files" \
  "$(jq -r '.zones[0].work[] | [.author, .ref, .url, .kind, .age, .files_total] | join(" ")' <<<"$v")" \
  "Alice #101 https://github.com/acme/shop/pull/101 draft PR 1 h 4
Bob #102 https://github.com/acme/shop/pull/102 PR 40 min 4
carol fix/sav/csv https://github.com/acme/shop/compare/staging...fix%2Fsav%2Fcsv branch, no PR 5 h 1"
check "overlaps: the two peers on staging share one file that is not hot" \
  "$(jq -r '.zones[0].overlaps[] | "\(.a.ref) \(.b.ref) \(.base) \(.files | join(","))"' <<<"$v")" "#101 #102 staging api/sav/routes.ts"
check "overlaps: each side names the other and the files" \
  "$(jq -r '.zones[0].work[] | select(.ref == "#102") | .same_files[] | "\(.ref) \(.url) \(.files | join(","))"' <<<"$v")" \
  "#101 https://github.com/acme/shop/pull/101 api/sav/routes.ts"
check "zones: the zone counts the work that shares files" "$(jq -r '.zones[0].sharing' <<<"$v")" "2"
check "declarations: the matched one sits on its work, with its Slack link" \
  "$(jq -r '.zones[0].work[0].declarations[] | "\(.author) \(.text) \(.url)"' <<<"$v")" \
  "Alice on sav rbac https://acme.slack.com/archives/C000TEST/p1796800000000100"
check "registries: hot files by pattern and by reading, with how many items touch them" \
  "$(jq -r '[.registries.files[] | "\(.path)=\(.count)"] | join(" ")' <<<"$v")" "api/schema.ts=2 package-lock.json=2"
check "registries: each item is a link" \
  "$(jq -r '[.registries.files[0].work[] | "\(.ref) \(.url)"] | join(", ")' <<<"$v")" \
  "#101 https://github.com/acme/shop/pull/101, #102 https://github.com/acme/shop/pull/102"
check "declared, not matched: quoted, with its permalink" \
  "$(jq -r '.unmatched[] | "\(.author) | \(.when) | \(.url)"' <<<"$v")" \
  "carol | 9 Dec 09:53 UTC | https://acme.slack.com/archives/C000TEST/p1796810000000900"
check "the rest as counts with links" \
  "$(jq -r '.others | to_entries | map("\(.key)=\(.value.count):\(.value.work | map(.url | sub(".*/"; "")) | join(","))") | join(" ")' <<<"$v")" \
  "promotions=1:103 ports=1:104 stacks=1:105 idle=1:106"

# --- people's words are data, never markup --------------------------------------------

check "a hostile title survives whole in the data" \
  "$(jq -r '.zones[0].work[0].title' <<<"$v")" "$evil_title"
check "a hostile declaration survives whole in the data" \
  "$(jq -r '.unmatched[0].text' <<<"$v")" "$evil_decl"
check "no raw closing tag from the reading reaches the page" \
  "$(grep -c '</script><script>alert' "$page" || true)" "0"
check "no < at all inside the data block, so no tokenizer state can be entered" \
  "$(data_of "$page" | grep -c '<' || true)" "0"
check "the data block is followed by the app's scripts, each its own element" \
  "$(awk '/<script id="data"/{d=1; next} d && /^<\/script>$/{print "closed"; exit} d && /<script/{print "swallowed"; exit}' "$page")" "closed"
check "outside the data block, no hostile markup at all" \
  "$(markup_of "$page" | grep -cE 'onerror=alert|alert\("t1"\)' || true)" "0"
check "the view draws people's words as text, marked as quoted" \
  "$(grep -c 'innerHTML\|insertAdjacentHTML\|outerHTML\|document.write' lib/web/80-now.js || true) $(grep -c '"quoted", "human"' lib/web/80-now.js)" "0 1"

# --- the same reading, the same bytes, whatever the clock says --------------------------

sum1=$(cksum <"$page")
ORGAMI_NOW_EPOCH=1899999999 TZ=Pacific/Kiritimati WEB_WITH_NOW=1 web_render 2>/dev/null
check "a second render, with another clock and zone, is byte-identical" "$(cksum <"$page")" "$sum1"
# jq's own `now` and the local zone would both move the bytes; comments and
# strings are stripped first, since `include "now"` names the module.
check "the view reads no clock and no zone of its own" \
  "$(sed -e 's/#.*//' -e 's/"[^"]*"//g' lib/web/80-now.jq | grep -cE '(^|[^_A-Za-z0-9$.])(now|localtime|mktime)([^_A-Za-z0-9]|$)' || true)" "0"

# --- no reading, and not set up ------------------------------------------------------

mv "$DIR/cache/now/now.json" "$scratch/now.json"
WEB_WITH_NOW=1 web_render 2>/dev/null
check "no reading names the command that produces one" \
  "$(data_of "$page" | jq -c '.views.now')" '{"generated":null,"missing":"orgami now --refresh"}'
mv "$scratch/now.json" "$DIR/cache/now/now.json"

set_config '.now = {repos: ["shop"], off: true}'
WEB_WITH_NOW=1 web_render 2>/dev/null
check "now turned off: no tab" "$(data_of "$page" | jq -c '.views.now.off')" "true"
set_config '.'
WEB_WITH_NOW=1 web_render 2>/dev/null
check "now not set up: no tab, and nothing from a stray reading" \
  "$(data_of "$page" | jq -c '.views.now.off') $(grep -c 'feat/sav/rbac' "$page" || true)" "true 0"
set_config '.now = {repos: ["shop"], trunks: ["staging", "main", "dev"], hot: ["package-lock.json"],
                    people: [{name: "Alice", login: "alice"}, {name: "Bob", login: "bob"}]}'

# --- the tab registers only when the payload is on --------------------------------------

# The first node on PATH may be a version-manager shim that refuses to run
# under the temp HOME; any node that runs will do.
node=""
for n in $(type -ap node); do "$n" -e 0 >/dev/null 2>&1 && { node=$n; break; }; done
if [[ -n $node ]]; then
  reg=$("$node" -e '
    const fs = require("fs"), src = fs.readFileSync(process.argv[1], "utf8");
    const run = view => { const ids = []; const web = { data: { views: { now: view } }, register: v => ids.push(v.id) };
                          new Function("web", src)(web); return ids.join(",") || "none"; };
    process.stdout.write(run({ generated: null, off: true }) + " " + run({ generated: null, missing: "x" }) + " " + run({ generated: "t" }));
  ' lib/web/80-now.js)
  check "the tab: none when off, registered when missing or read" "$reg" "none now now"

  # Lay the real view out against a stub DOM, with a javascript: URL in a PR
  # link and in a declaration's permalink: neither may become a link, and every
  # https evidence link still does.
  links=$(jq -c '.zones[0].work[0].url = "javascript:alert(1)"
                 | .unmatched[0].url = " JaVaScRiPt:alert(2)"' <<<"$v" | "$node" -e '
    const fs = require("fs"), src = fs.readFileSync(process.argv[1], "utf8");
    const view = JSON.parse(fs.readFileSync(0, "utf8"));
    const node = (tag, attrs, kids) => ({ tag, attrs: attrs || {}, kids, append(...k) { this.kids.push(...k); } });
    const h = (tag, attrs, ...kids) => node(tag, attrs, kids);
    let tab;
    const web = { h, data: { views: { now: view } }, register: v => { tab = v; }, freshness: () => node("p", {}, []) };
    new Function("web", src)(web);
    const root = node("div", {}, []);
    tab.render(root, view);
    const hrefs = [];
    const walk = x => { if (Array.isArray(x)) return x.forEach(walk);
                        if (x && typeof x === "object") { if (x.tag === "a") hrefs.push(String(x.attrs.href)); walk(x.kids); } };
    walk(root);
    const bad = hrefs.filter(u => !/^(https:\/\/|#)/.test(u));
    process.stdout.write(bad.length + " " + (hrefs.filter(u => u.startsWith("https://")).length > 0));
    /* The same page is pushed under now.publish, so nothing drawn may claim
       the reading never leaves the machine. */
    const text = [];
    const words = x => { if (Array.isArray(x)) return x.forEach(words);
                         if (typeof x === "string") text.push(x);
                         else if (x && typeof x === "object") words(x.kids); };
    words(root);
    process.stdout.write(" " + /never (committed|published)|stays on the machine/i.test(text.join(" ")));
  ' lib/web/80-now.js)
  check "a non-web URL in the reading is drawn as text, never as a link" "${links% *}" "0 true"
  check "the tab claims nothing about where the reading goes" "${links##* }" "false"
else
  echo "skip the tab registration check: no node"
fi

# --- cmd_web sets the flag; publish carries it only under now.publish --------------------

out=$(bash -c 'set -euo pipefail; ROOT=$PWD; source lib/common.sh; source lib/web.sh; cmd_web' 2>/dev/null)
check "orgami web prints the page's path and nothing else" "$out" "$page"
check "orgami web renders the tab" "$(data_of "$page" | jq -r '.views.now.generated')" "2026-12-09T11:57:00Z"

cat >"$scratch/bin/git" <<'STUB'
#!/usr/bin/env bash
# Records nothing, pushes nothing: just enough of git for publish --dry-run.
args=("$@")
[[ ${args[0]-} == -C ]] && args=("${args[@]:2}")
[[ ${args[0]-} == --no-pager ]] && args=("${args[@]:1}")
case ${args[0]-} in
  clone) mkdir -p "${args[$((${#args[@]} - 1))]}/.git" ;;
  rev-parse) case "$*" in *--abbrev-ref*) echo "origin/main" ;; esac ;;
  symbolic-ref) echo main ;;
  status) echo " M orgami/README.md" ;;
  push) echo "STUB GIT REFUSED A PUSH" >&2; exit 1 ;;
esac
exit 0
STUB
chmod +x "$scratch/bin/git"
publish() {
  PATH="$scratch/bin:$PATH" bash -c 'set -euo pipefail; ROOT=$PWD; source lib/common.sh; source lib/publish.sh; cmd_publish --dry-run' \
    >/dev/null 2>"$scratch/publish.err" || { echo "FAIL publish --dry-run: $(cat "$scratch/publish.err")" >&2; fail=1; }
}
published="$DIR/cache/docs/orgami/orgami.html"
publish
check "publish without now.publish renders the copy without the reading" \
  "$(data_of "$published" | jq -c '.views.now.off') $(grep -c 'feat/sav/rbac' "$published" || true)" "true 0"
check "and leaves the local page as orgami web wrote it" "$(data_of "$page" | jq -r '.views.now.generated')" "2026-12-09T11:57:00Z"
jq '.now.publish = true' "$DIR/config.json" >"$DIR/config.tmp" && mv "$DIR/config.tmp" "$DIR/config.json"
publish
check "publish under now.publish carries the reading" "$(data_of "$published" | jq -r '.views.now.generated')" "2026-12-09T11:57:00Z"
grep -q 'STUB GIT REFUSED A PUSH' "$scratch/publish.err" && { echo "FAIL publish reached a push" >&2; fail=1; }

# The local page from `orgami web` holds the reading. Once the reading is gone
# and nothing else forces a render (no live.json, no costs.json, now.publish
# unset), the files on disk no longer say what that page holds: publish must
# still render its own copy rather than copy the local one.
set_config '.now = {repos: ["shop"], trunks: ["staging", "main", "dev"]}'
bash -c 'set -euo pipefail; ROOT=$PWD; source lib/common.sh; source lib/web.sh; cmd_web' >/dev/null 2>&1
check "orgami web wrote the reading into the local page" "$(grep -c 'feat/sav/rbac' "$page" || true)" "1"
rm -f "$DIR/cache/now/now.json" "$DIR/map/live.json" "$DIR/map/costs.json"
publish
check "with the reading deleted, publish still renders a copy without it" \
  "$(data_of "$published" | jq -c '.views.now.off') $(grep -c 'feat/sav/rbac' "$published" || true)" "true 0"
check "and the local page is left as it was" "$(grep -c 'feat/sav/rbac' "$page" || true)" "1"
grep -q 'STUB GIT REFUSED A PUSH' "$scratch/publish.err" && { echo "FAIL publish reached a push" >&2; fail=1; }

((fail == 0)) || exit 1
echo "web_now: ok"
