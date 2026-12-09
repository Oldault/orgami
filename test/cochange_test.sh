#!/usr/bin/env bash
# The trunk commit log (now_log_update) and co-change over it (now_cochange),
# against a scratch repository pushed to a bare origin. Every date is fixed, so
# the bounds and windows land the same on every run. No network.
set -euo pipefail

cd "$(dirname "${BASH_SOURCE[0]}")/.."
root=$PWD

tmp=$(mktemp -d)
trap 'rm -rf "$tmp"' EXIT
fail=0
check() { [[ $2 == "$3" ]] || { echo "FAIL $1: expected '$3', got '$2'" >&2; fail=1; }; }

export HOME="$tmp/home" ORGAMI_HOME="$tmp/orgami" XDG_STATE_HOME="$tmp/state"
mkdir -p "$HOME" "$ORGAMI_HOME" "$XDG_STATE_HOME"
export GIT_CONFIG_NOSYSTEM=1 GIT_TERMINAL_PROMPT=0
export ORGAMI_NOW_EPOCH=1765000000
NOW=$ORGAMI_NOW_EPOCH
export ROOT=$root
# shellcheck source=/dev/null
source lib/common.sh
# shellcheck source=/dev/null
source lib/now_log.sh

git init -q --bare -b main "$tmp/origin.git"
git init -q -b main "$tmp/work"
git -C "$tmp/work" remote add origin "$tmp/origin.git"
W=$tmp/work

# c <email> <days ago> <file>... — one commit by that author, dated that many
# days before NOW. The two alices share a name and differ by email.
c() {
  local email=$1 days=$2 f when name
  shift 2
  when="$((NOW - days * 86400)) +0000"
  name=${email%%@*}
  for f in "$@"; do
    mkdir -p "$W/$(dirname "$f")"
    echo "$email $days" >>"$W/$f"
    git -C "$W" add -- "$f"
  done
  GIT_AUTHOR_NAME=$name GIT_AUTHOR_EMAIL=$email GIT_AUTHOR_DATE=$when \
    GIT_COMMITTER_NAME=$name GIT_COMMITTER_EMAIL=$email GIT_COMMITTER_DATE=$when \
    git -C "$W" commit -q -m "$email $days"
  git -C "$W" rev-parse HEAD
}

A1=alice@acme.test A2=alice@home.test B=bob@acme.test C=carol@acme.test D=dave@acme.test
c $A1 100 old/ancient.ts >/dev/null
c $A1 60 README.md registry.ts >/dev/null
# The ten commits that touch src/cart.
c $A1 20 src/cart/total.ts src/pricing/rates.ts registry.ts src/solo/habit.ts >/dev/null
c $B 19 src/cart/total.ts src/pricing/rates.ts registry.ts src/rare/once.ts >/dev/null
s4=$(c $C 18 src/cart/a.ts src/pricing/rates.ts registry.ts src/rare/once.ts)
s5=$(c $D 17 src/cart/total.ts src/pricing/rates.ts registry.ts src/rare/once.ts)
s6=$(c $B 16 src/cart/total.ts src/pricing/rates.ts registry.ts src/rare/once.ts)
s7=$(c $A1 15 src/cart/total.ts src/solo/habit.ts registry.ts)
s8=$(c $A1 14 src/cart/total.ts src/solo/habit.ts registry.ts)
c $A1 13 src/cart/total.ts src/solo/habit.ts >/dev/null
c $A1 12 src/cart/total.ts src/solo/habit.ts >/dev/null
c $B 11 src/cart/total.ts >/dev/null
# And the rest.
c $A2 10 docs/guide.md registry.ts >/dev/null
c $D 9 docs/guide.md >/dev/null
s14=$(c $B 8 README.md)
git -C "$W" checkout -q -b feature
c $C 7 docs/extra.md >/dev/null
git -C "$W" checkout -q main
c $D 7 docs/guide.md >/dev/null
when="$((NOW - 6 * 86400)) +0000"
GIT_AUTHOR_NAME=alice GIT_AUTHOR_EMAIL=$A1 GIT_AUTHOR_DATE=$when \
  GIT_COMMITTER_NAME=alice GIT_COMMITTER_EMAIL=$A1 GIT_COMMITTER_DATE=$when \
  git -C "$W" merge -q --no-ff -m merge feature
merge=$(git -C "$W" rev-parse HEAD)
ancient=$(git -C "$W" rev-list --max-parents=0 HEAD)
git -C "$W" push -q origin main 2>/dev/null

git clone -q "$tmp/origin.git" "$tmp/co"
CO=$tmp/co
cache="$tmp/orgami/cache/now"

# --- Build --------------------------------------------------------------------
now_log_update "$CO" shop main "$cache"
tsv="$cache/log-shop-main.tsv"
meta="$cache/log-shop-main.meta.json"
check "tsv exists" "$([[ -f $tsv ]] && echo y)" y
check "tsv mode" "$(stat -c %a "$tsv" 2>/dev/null || stat -f %Lp "$tsv")" 600
check "build commits" "$(jq .commits "$meta")" 16
check "build head" "$(jq -r .head "$meta")" "$merge"
check "build trunk" "$(jq -r .trunk "$meta")" main
check "build oldest" "$(jq .oldest_epoch "$meta")" $((NOW - 60 * 86400))
check "build newest" "$(jq .newest_epoch "$meta")" $((NOW - 7 * 86400))
check "merge absent" "$(grep -c "^$merge" "$tsv" || true)" 0
check "older than 90 days absent" "$(grep -c "^$ancient" "$tsv" || true)" 0
check "four fields" "$(awk -F '\t' 'NF != 4' "$tsv" | wc -l | tr -d ' ')" 0
check "newest first" "$(awk -F '\t' 'NR > 1 && $3 > prev { bad = 1 } { prev = $3 } END { print bad + 0 }' "$tsv")" 0

# --- Hot set: registry.ts has five emails in 30 days, only with both alices ----
hot="$cache/hot-shop-main.json"
check "hot paths" "$(jq -c 'map(.path)' "$hot")" '["registry.ts"]'
check "hot counts" "$(jq -c '.[0] | [.authors, .commits, .share]' "$hot")" '[5,8,0.533]'

# --- Co-change -----------------------------------------------------------------
out=$(echo src/cart/total.ts | now_cochange "$cache" shop main)
check "touching" "$(jq .touching <<<"$out")" 10
check "kept files" "$(jq -c '[.files[].path]' <<<"$out")" '["registry.ts","src/pricing/rates.ts"]'
check "rates" "$(jq -c '.files[1] | [.commits, .share, .authors]' <<<"$out")" '[5,0.5,4]'
check "registry" "$(jq -c '.files[0] | [.commits, .share, .authors]' <<<"$out")" '[7,0.7,4]'
check "samples newest first" "$(jq -c '.files[1].samples' <<<"$out")" "[\"$s6\",\"$s5\",\"$s4\"]"
check "registry samples" "$(jq -c '.files[0].samples' <<<"$out")" "[\"$s8\",\"$s7\",\"$s6\"]"
check "span" "$(jq -c '.span' <<<"$out")" "{\"commits\":16,\"oldest_epoch\":$((NOW - 60 * 86400)),\"trunk\":\"main\"}"
# src/solo/habit.ts: five commits by one person. src/rare/once.ts: four commits.
check "habit dropped" "$(jq '[.files[] | select(.path == "src/solo/habit.ts")] | length' <<<"$out")" 0
check "once dropped" "$(jq '[.files[] | select(.path == "src/rare/once.ts")] | length' <<<"$out")" 0
out=$(echo src/cart/total.ts | NOW_COCHANGE_MIN_SHARE=0.6 now_cochange "$cache" shop main)
check "share threshold" "$(jq -c '[.files[].path]' <<<"$out")" '["registry.ts"]'
out=$(echo src/cart/total.ts | NOW_COCHANGE_MIN_AUTHORS=1 now_cochange "$cache" shop main)
check "authors threshold" "$(jq -c '[.files[].path]' <<<"$out")" '["registry.ts","src/pricing/rates.ts","src/solo/habit.ts"]'
# A top-level file stands for itself, not for the whole repository.
out=$(echo README.md | NOW_COCHANGE_MIN_COMMITS=1 NOW_COCHANGE_MIN_AUTHORS=1 now_cochange "$cache" shop main)
check "top-level touching" "$(jq .touching <<<"$out")" 2
check "missing" "$(echo a | now_cochange "$cache" shop develop | jq -c .)" '{"missing":true}'
check "missing never builds" "$(compgen -G "$cache/*develop*" | wc -l | tr -d " ")" 0

# --- Head unchanged: nothing is read or rewritten -------------------------------
# A marker line proves which lines survived: a rebuild would drop it.
first=$(head -1 "$tsv" | cut -f1)
tmpf=$(mktemp)
awk -F '\t' -v OFS='\t' -v s="$s14" '$1 == s { $2 = "marker@acme.test" } { print }' "$tsv" >"$tmpf"
mv "$tmpf" "$tsv"
now_log_update "$CO" shop main "$cache"
check "unchanged keeps lines" "$(grep -c marker@acme.test "$tsv")" 1

# --- Append: only old..new is read, in front ------------------------------------
n1=$(c $C 2 src/cart/total.ts src/pricing/rates.ts)
n2=$(c $C 1 src/cart/total.ts)
git -C "$W" push -q origin main 2>/dev/null
git -C "$CO" fetch -q origin
now_log_update "$CO" shop main "$cache"
check "append keeps old lines" "$(grep -c marker@acme.test "$tsv")" 1
check "append commits" "$(jq .commits "$meta")" 18
check "append head" "$(jq -r .head "$meta")" "$n2"
check "append order" "$(cut -f1 "$tsv" | awk '!seen[$0]++' | head -3 | tr '\n' ' ')" "$n2 $n1 $first "
check "append newest" "$(jq .newest_epoch "$meta")" $((NOW - 86400))

# --- Commit cap ---------------------------------------------------------------
cap="$tmp/cap"
NOW_LOG_MAX_COMMITS=5 now_log_update "$CO" shop main "$cap"
check "cap commits" "$(jq .commits "$cap/log-shop-main.meta.json")" 5
check "cap newest five" "$(cut -f1 "$cap/log-shop-main.tsv" | awk '!seen[$0]++' | tr '\n' ' ')" \
  "$(git -C "$CO" log --no-merges -5 --format=%H origin/main | tr '\n' ' ')"

# --- Day bound -----------------------------------------------------------------
days="$tmp/days"
NOW_LOG_MAX_DAYS=15 now_log_update "$CO" shop main "$days"
check "day bound oldest" "$(jq .oldest_epoch "$days/log-shop-main.meta.json")" $((NOW - 15 * 86400))

# --- Reset trunk: the old head is gone, the log is rebuilt ----------------------
git -C "$W" reset -q --hard "$s14"
r1=$(c $D 0 src/cart/total.ts)
git -C "$W" push -q -f origin main 2>/dev/null
git -C "$CO" fetch -q origin
now_log_update "$CO" shop main "$cache"
check "rebuild drops marker" "$(grep -c marker@acme.test "$tsv" || true)" 0
check "rebuild head" "$(jq -r .head "$meta")" "$r1"
check "rebuild commits" "$(jq .commits "$meta")" 15
check "rebuild drops old head" "$(grep -c "^$n2" "$tsv" || true)" 0

# --- Scratch: beside the cache, swept once stale --------------------------------
# A deadline kill leaves a build's scratch behind, the raw log with every
# author's email in it; nothing goes to TMPDIR, and the next run sweeps what
# is over an hour old without touching a build that may still be running.
sweep="$tmp/sweep"
mkdir -p "$sweep" "$tmp/sys"
: >"$sweep/.log.stale"
: >"$sweep/.log.live"
touch -d "@$(($(date +%s) - 7200))" "$sweep/.log.stale"
TMPDIR=$tmp/sys now_log_update "$CO" shop main "$sweep"
check "sweep stale" "$([[ -e $sweep/.log.stale ]] && echo kept || echo gone)" gone
check "sweep keeps recent" "$([[ -e $sweep/.log.live ]] && echo kept || echo gone)" kept
check "sweep leaves no scratch" "$(find "$sweep" -name '.log.*' ! -name '.log.live' | wc -l | tr -d ' ')" 0
check "nothing in TMPDIR" "$(find "$tmp/sys" -type f | wc -l | tr -d ' ')" 0
check "sweep build" "$(jq -r .head "$sweep/log-shop-main.meta.json")" "$r1"

# --- Extend a log past the pipe buffer, at the cap, under errexit --------------
# A kept log far larger than 64KB, a cap below its size and one new commit on
# the trunk. The bound must read to the end: if it quit at the cap, the writer
# feeding it would die of SIGPIPE and pipefail would abort the refresh. A
# separate bash, because errexit is ignored in a subshell tested with ||.
ext="$tmp/ext"
mkdir -p "$ext"
awk -v now="$NOW" 'BEGIN {
  for (i = 1; i <= 50000; i++)
    printf "%040d\tu%d@acme.test\t%d\tsrc/f%d.ts\n", int(i / 4) + 1, i % 7, now - 3600 - int(i / 4), i % 4
}' >"$ext/log-shop-main.tsv"
jq -n --arg head "$s14" '{trunk: "main", head: $head, commits: 12500}' >"$ext/log-shop-main.meta.json"
status=0
NOW_LOG_MAX_COMMITS=10 bash -c 'set -euo pipefail; source lib/common.sh; source lib/now_log.sh
  now_log_update "$1" shop main "$2"' _ "$CO" "$ext" 2>/dev/null || status=$?
check "big extend status" "$status" 0
check "big extend commits" "$(jq .commits "$ext/log-shop-main.meta.json")" 10
check "big extend head" "$(jq -r .head "$ext/log-shop-main.meta.json")" "$r1"
check "big extend newest first" "$(head -1 "$ext/log-shop-main.tsv" | cut -f1)" "$r1"

# --- Hot share: five authors is not enough below 3% of the commits ----------------
# 199 kept commits plus the new one make 200 in the last 30 days. above.ts sits
# in 6 of them (3%) and below.ts in 5 (2.5%), each by five people.
share="$tmp/share"
mkdir -p "$share"
awk -v now="$NOW" 'BEGIN {
  for (i = 1; i <= 199; i++) {
    sha = sprintf("%040d", i); t = now - 3600 * i; who = "u" (i % 5) "@acme.test"
    printf "%s\t%s\t%d\tsrc/f%d.ts\n", sha, who, t, i
    if (i <= 6) printf "%s\t%s\t%d\tabove.ts\n", sha, who, t
    if (i > 6 && i <= 11) printf "%s\t%s\t%d\tbelow.ts\n", sha, who, t
  }
}' >"$share/log-shop-main.tsv"
jq -n --arg head "$s14" '{trunk: "main", head: $head, commits: 199}' >"$share/log-shop-main.meta.json"
now_log_update "$CO" shop main "$share"
check "share total" "$(jq .commits "$share/log-shop-main.meta.json")" 200
check "share hot paths" "$(jq -c 'map(.path)' "$share/hot-shop-main.json")" '["above.ts"]'
check "share hot entry" "$(jq -c '.[0] | [.authors, .commits, .share]' "$share/hot-shop-main.json")" '[5,6,0.03]'

# --- No origin/<trunk>: nothing written, status 0 --------------------------------
none="$tmp/none"
now_log_update "$CO" shop develop "$none" 2>/dev/null
check "no trunk writes nothing" "$(ls "$none" 2>/dev/null | wc -l | tr -d ' ')" 0

# --- A trunk with a slash stays one file ----------------------------------------
check "slash trunk" "$(now_log_file "$cache" shop release/2 tsv)" "$cache/log-shop-release%2F2.tsv"

# --- Speed: one awk pass over 120k lines -----------------------------------------
big="$tmp/big"
mkdir -p "$big"
awk -v now="$NOW" 'BEGIN {
  for (i = 0; i < 30000; i++)
    for (j = 0; j < 4; j++)
      printf "%040d\tu%d@acme.test\t%d\tsrc/d%d/f%d.ts\n", i, i % 7, now - i, (i + j) % 50, (i * j) % 30
}' >"$big/log-shop-main.tsv"
if [[ -n ${EPOCHREALTIME-} ]]; then
  t0=${EPOCHREALTIME/[.,]/}
  printf 'src/d1/f1.ts\nsrc/d2/f2.ts\n' | now_cochange "$big" shop main >/dev/null
  t1=${EPOCHREALTIME/[.,]/}
  ms=$(((t1 - t0) / 1000))
  [[ $ms -lt 1500 ]] || { echo "FAIL speed: co-change over 120k lines took ${ms}ms" >&2; fail=1; }
fi

[[ $fail == 0 ]] && echo "cochange: ok"
exit "$fail"
