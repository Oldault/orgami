#!/usr/bin/env bash
# `orgami room board`, against the /api/board contract. What this pins:
#   - each kind's body is {kind, generated, data} in the shape the page reads:
#     now is the `orgami now --json` view, map is graph + repos, notes are the
#     published ones newest first, report is the latest recap;
#   - notes under notes/draft never go, and a note that fails the credential
#     screen is left out and named on stderr while the rest go;
#   - a body over the limit is cut (older notes first) and said so, not refused;
#   - a room that refuses a kind is logged and the run still exits 0;
#   - --dry-run prints every body and makes no request;
#   - the session-start hook sends the whole board at most once per 30 min.
#
# Network-free: curl is a stub that logs every request.
set -euo pipefail

cd "$(dirname "${BASH_SOURCE[0]}")/.."
root=$PWD

tmp=$(mktemp -d)
trap 'rm -rf "$tmp"' EXIT
tmp=$(cd "$tmp" && pwd -P)

fail=0
check() {
  if [[ $2 == "$3" ]]; then echo "ok   $1"; else
    echo "FAIL $1: expected '$3', got '$2'" >&2
    fail=1
  fi
}
has() {
  if [[ $2 == *"$3"* ]]; then echo "ok   $1"; else
    echo "FAIL $1: no '$3' in: $2" >&2
    fail=1
  fi
}
hasnt() {
  if [[ $2 != *"$3"* ]]; then echo "ok   $1"; else
    echo "FAIL $1: '$3' should not be in: $2" >&2
    fail=1
  fi
}

mkdir -p "$tmp/home" "$tmp/bin" "$tmp/canned"
export CURL_LOG=$tmp/curl.log CANNED=$tmp/canned
: >"$CURL_LOG"

cat >"$tmp/bin/curl" <<'STUB'
#!/usr/bin/env bash
# The room as /api/board answers: $CANNED/board.status and board.json when
# set, else 200 {"stored": true}. Every request and body is logged.
cat >/dev/null
out="" method=GET url="" body=""
while (($#)); do
  case $1 in
    -o) out=$2; shift 2 ;;
    -X) method=$2; shift 2 ;;
    --data-binary) body=${2#@}; shift 2 ;;
    -w | -H | -K | --max-time) shift 2 ;;
    -*) shift ;;
    *) url=$1; shift ;;
  esac
done
path=/${url#*://*/}
{
  printf 'REQ %s %s\n' "$method" "$path"
  [[ -z $body ]] || printf 'BODY %s\n' "$(jq -c . "$body")"
} >>"$CURL_LOG"
if [[ $path == /api/board ]]; then
  if [[ -f $CANNED/board.json ]]; then cp "$CANNED/board.json" "$out"; else echo '{"stored": true}' >"$out"; fi
  cat "$CANNED/board.status" 2>/dev/null || printf 200
else
  echo '{}' >"$out"
  printf 200
fi
STUB
chmod +x "$tmp/bin/curl"

URL=https://room.example.test
H=$tmp/orgami
C=$H/acme
mkdir -p "$C/map" "$C/notes/draft" "$C/reports" "$C/cache/now" "$H/globex"
echo '{"default": "acme"}' >"$H/config.json"
jq -n --arg u "$URL" '{org: "acme", now: {room: {url: $u}}}' >"$C/config.json"
echo '{"org": "globex"}' >"$H/globex/config.json"
printf '%s\n' orgami_tok_0123456789abcdefTOKEN >"$C/room-token"
jq -n --arg u "$URL" '{url: $u, login: "alice"}' >"$C/room.json"
chmod 600 "$C/room-token" "$C/room.json"

jq -n '{company: "acme", org: "acme", generated: "2026-12-15T09:00:00Z",
  nodes: [{id: "repo:shop", kind: "repo", label: "shop", meta: {}}], edges: []}' >"$C/map/graph.json"
echo '[{"name": "shop", "routes": []}]' >"$C/map/repos.json"
cp test/fixtures/now/join/reading.json "$C/cache/now/now.json"
printf '# Week 50\n\nShipped the checkout.\n' >"$C/reports/2026-W50.md"
printf '# Week 49\n' >"$C/reports/2026-W49.md"

note() { # note <id> <date> <body> [dir]
  printf -- '---\nid: %s\nauthor: alice\ndate: %s\nrepo: shop\ntopic: deploys\ntags: [pattern, ops]\n---\n\n%s\n' \
    "$1" "$2" "$3" >"${4:-$C/notes}/$1.md"
}
note n-old 2026-12-01T10:00:00Z "The old way."
note n-new 2026-12-14T10:00:00Z "Deploy from main only."
note n-key 2026-12-10T10:00:00Z "Use github_pat_0123456789abcdefghijklmnop to deploy."
note n-client 2026-12-09T10:00:00Z "Same as we did for globex last year."
note n-draft 2026-12-15T10:00:00Z "Not reviewed yet." "$C/notes/draft"

SHOP=$tmp/shop
git init -q -b main "$SHOP"
git -C "$SHOP" remote add origin https://github.com/acme/shop.git

run() {
  : >"$CURL_LOG"
  rc=0
  out=$(cd "$SHOP" && env -i HOME="$tmp/home" PATH="$tmp/bin:/usr/bin:/bin" ORGAMI_HOME="$H" \
    ORGAMI_AUTOUPDATE=0 CURL_LOG="$CURL_LOG" CANNED="$CANNED" TERM=dumb ${MAX:+ORGAMI_ROOM_BOARD_MAX="$MAX"} \
    "$root/bin/orgami" "$@" </dev/null 2>"$tmp/err") || rc=$?
  err=$(cat "$tmp/err")
  reqs=$(grep '^REQ ' "$CURL_LOG" | cut -d' ' -f2- || true)
}
body() { grep '^BODY ' "$CURL_LOG" | cut -d' ' -f2- | jq -c "select(.kind == \"$1\")"; }

# --- dry run: every kind's body, no request ----------------------------------------------

run room board --dry-run
check "dry run: exit 0" "$rc" 0
check "dry run: no request" "$reqs" ""
check "dry run: all four kinds, in order" "$(jq -r .kind <<<"$out" | paste -sd, -)" "now,map,notes,report"
nowb=$(jq -c 'select(.kind == "now")' <<<"$out")
check "now: generated is the header's" "$(jq -r .generated <<<"$nowb")" "$(jq -r '.data.header.generated' <<<"$nowb")"
check "now: the --json view, text included" "$(jq -r '.data | has("groups") and has("trunks") and (.text | type == "string")' <<<"$nowb")" true
mapb=$(jq -c 'select(.kind == "map")' <<<"$out")
check "map: generated is the graph's" "$(jq -r .generated <<<"$mapb")" 2026-12-15T09:00:00Z
check "map: graph and repos" "$(jq -c '[.data.graph.nodes[0].id, .data.repos[0].name]' <<<"$mapb")" '["repo:shop","shop"]'
notesb=$(jq -c 'select(.kind == "notes")' <<<"$out")
check "notes: published only, newest first, screened" "$(jq -r '[.data.notes[].id] | join(",")' <<<"$notesb")" "n-new,n-old"
check "notes: generated is the newest note's date" "$(jq -r .generated <<<"$notesb")" 2026-12-14T10:00:00Z
check "notes: the board's fields" "$(jq -c '.data.notes[0] | [keys, .tags, .body]' <<<"$notesb")" \
  '[["author","body","date","id","repo","tags","topic"],["pattern","ops"],"Deploy from main only."]'
hasnt "notes: the draft never goes" "$out" "n-draft"
hasnt "notes: the credential never goes" "$out" "github_pat_"
has "notes: the refused note is named" "$err" "note n-key left out"
has "notes: a note naming another client is left out too" "$err" "note n-client left out"
repb=$(jq -c 'select(.kind == "report")' <<<"$out")
check "report: the latest week" "$(jq -c '[.data.week, .data.markdown, .data.url]' <<<"$repb")" \
  '["2026-W50","# Week 50\n\nShipped the checkout.\n",null]'

# The URL appears once the published copy is in the docs checkout.
jq '.docs_repo = "git@github.com:acme/docs.git" | .docs_path = "orgami"' "$C/config.json" >"$tmp/c" && mv "$tmp/c" "$C/config.json"
run room board report --dry-run
check "report: no URL before publish" "$(jq -r .data.url <<<"$out")" null
mkdir -p "$C/cache/docs/orgami/reports" && cp "$C/reports/2026-W50.md" "$C/cache/docs/orgami/reports/"
run room board report --dry-run
check "report: the published copy's URL" "$(jq -r .data.url <<<"$out")" "https://github.com/acme/docs/blob/HEAD/orgami/reports/2026-W50.md"

# --- posting ------------------------------------------------------------------------------

run room board map
check "post: exit 0" "$rc" 0
check "post: one request" "$reqs" "POST /api/board"
check "post: stored" "$out" "map: stored"
check "post: the body is the dry run's" "$(body map | jq -c .data.repos)" '[{"name":"shop","routes":[]}]'

echo '{"stored": false, "generated": "2026-12-16T00:00:00Z"}' >"$CANNED/board.json"
run room board map
check "post: a newer one kept is fine" "$out" "map: kept — the room holds a newer one"
rm -f "$CANNED/board.json"

echo 403 >"$CANNED/board.status"
echo '{"error": "this token cannot write the board"}' >"$CANNED/board.json"
run room board
check "refused: still exit 0" "$rc" 0
check "refused: every kind tried" "$(grep -c '^REQ POST /api/board' "$CURL_LOG")" 4
has "refused: the room's words logged" "$err" "map refused by the room (403): this token cannot write the board"
rm -f "$CANNED/board.status" "$CANNED/board.json"

# --- oversize ------------------------------------------------------------------------------

for i in $(seq -w 1 40); do
  note "n-bulk-$i" "2026-11-$(printf %02d $((10#$i % 28 + 1)))T10:00:00Z" "$(printf 'padding %.0s' $(seq 60))"
done
MAX=6000 run room board notes
check "oversize: still sent" "$reqs" "POST /api/board"
size=$(body notes | wc -c | tr -d ' ')
check "oversize: within the limit" "$((size <= 6000))" 1
has "oversize: said so" "$err" "sending the newest"
check "oversize: the newest kept" "$(body notes | jq -r '.data.notes[0].id')" n-new
MAX=50 run room board map
check "oversize past every cut: not sent" "$reqs" ""
has "oversize past every cut: said so" "$err" "not sent"
check "oversize past every cut: exit 0" "$rc" 0

# --- usage and no room ---------------------------------------------------------------------

run room board nope
check "usage error: exit 1" "$rc" 1
jq 'del(.now)' "$C/config.json" >"$tmp/c" && mv "$tmp/c" "$C/config.json"
run room board
check "no room: exit 1" "$rc" 1
has "no room: names the fix" "$err" "orgami room deploy"
jq --arg u "$URL" '.now = {room: {url: $u}}' "$C/config.json" >"$tmp/c" && mv "$tmp/c" "$C/config.json"

# --- the session-start hook: the whole board at most every 30 min --------------------------

hook() {
  : >"$CURL_LOG"
  jq -nc --arg c "$SHOP" '{hook_event_name: "SessionStart", session_id: "abcdef0123456789", cwd: $c}' |
    env -i HOME="$tmp/home" PATH="$tmp/bin:/usr/bin:/bin" ORGAMI_HOME="$H" ORGAMI_AUTOUPDATE=0 \
      CURL_LOG="$CURL_LOG" CANNED="$CANNED" bash "$root/hooks/room-hook.sh" >/dev/null
}
posted() { # wait for the detached poster: the four kinds, or give up after 20 s
  local i
  for i in $(seq 100); do
    (($(grep -c '^REQ POST /api/board' "$CURL_LOG" || true) >= 4)) && break
    sleep 0.2
  done
  grep -c '^REQ POST /api/board' "$CURL_LOG" || true
}
stamp=$C/cache/room/board-at
rm -f "$stamp"
hook
check "hook: no stamp yet, the whole board posted" "$(posted)" 4
check "hook: stamped" "$([[ -s $stamp ]] && echo yes)" yes
first=$(cat "$stamp")
hook
sleep 1
check "hook: within 30 min, no board post" "$(grep -c '^REQ POST /api/board' "$CURL_LOG" || true)" 0
check "hook: within 30 min, stamp unchanged" "$(cat "$stamp")" "$first"
echo $(($(date +%s) - 1801)) >"$stamp"
hook
check "hook: past 30 min, posted again" "$(posted)" 4

exit "$fail"
