#!/usr/bin/env bash
# The room end to end, on `wrangler dev --local` with ROOM_DEV=1: two agents
# collide on a file, settle it in a thread while one of them long-polls and a
# floor watches over a WebSocket, then the log is replayed. No Cloudflare
# account, no GitHub app, nothing deployed. Needs node 22, npx, curl and jq;
# run `npm install` in room/ first.
#
#   bash room/test/e2e.sh
set -euo pipefail

cd "$(dirname "${BASH_SOURCE[0]}")/.."

for tool in node npx curl jq setsid; do
  command -v "$tool" >/dev/null || { echo "e2e: $tool is missing — install it, then rerun" >&2; exit 1; }
done
[[ -x node_modules/.bin/wrangler ]] || { echo "e2e: wrangler is not installed — run: (cd room && npm install)" >&2; exit 1; }

tmp=$(mktemp -d "${TMPDIR:-/tmp}/orgami-room-e2e.XXXXXX")
made_public=0
made_wrangler=0
[[ -d public ]] || { mkdir public; made_public=1; }
[[ -d .wrangler ]] || made_wrangler=1
pgid=""
ws_pid=""

cleanup() {
  [[ -n $ws_pid ]] && kill "$ws_pid" 2>/dev/null || true
  # wrangler starts workerd and esbuild under it: stop the whole group.
  if [[ -n $pgid ]]; then
    kill -TERM -- "-$pgid" 2>/dev/null || true
    for _ in $(seq 1 20); do kill -0 -- "-$pgid" 2>/dev/null || break; sleep 0.2; done
    kill -KILL -- "-$pgid" 2>/dev/null || true
  fi
  rm -rf "$tmp"
  # Only what this run created: the floor's directory may hold another
  # agent's page, and an existing .wrangler is someone's dev state.
  if [[ $made_public == 1 ]]; then rmdir public 2>/dev/null || true; fi
  if [[ $made_wrangler == 1 ]]; then rm -rf .wrangler; fi
}
trap cleanup EXIT

pass=0
ok() { pass=$((pass + 1)); echo "ok - $*"; }
die() { echo "FAIL - $*" >&2; [[ -f $tmp/wrangler.log ]] && tail -20 "$tmp/wrangler.log" >&2; exit 1; }

port=$(node -e 'const s=require("net").createServer();s.listen(0,"127.0.0.1",()=>{console.log(s.address().port);s.close()})')
base="http://localhost:$port"

setsid npx wrangler dev --local --port "$port" --inspector-port 0 \
  --persist-to "$tmp/state" \
  --var ROOM_DEV:1 --var ROOM_MEMBERS:alice,bob --var ROOM_NAME:e2e \
  >"$tmp/wrangler.log" 2>&1 &
pgid=$!

for _ in $(seq 1 120); do
  curl -s -o /dev/null "$base/api/whoami" && break
  sleep 0.25
done
curl -s -o /dev/null "$base/api/whoami" || die "wrangler dev did not come up on $port"

A=alice/aaaa1111
B=bob/bbbb2222

# call <login> <method> <path> [json] — prints the body, then the status on
# its own last line.
call() {
  local login=$1 method=$2 path=$3 body=${4-}
  local args=(-s -w '\n%{http_code}' -X "$method" -H "X-Orgami-Login: $login")
  [[ -n $body ]] && args+=(-H 'content-type: application/json' --data "$body")
  curl "${args[@]}" "$base$path"
}
body() { sed '$d' <<<"$1"; }
code() { tail -n1 <<<"$1"; }
post() { # post <login> <json> — must answer 200; prints the body
  local r
  r=$(call "$1" POST /api/events "$2")
  [[ $(code "$r") == 200 ]] || die "POST $2 answered $(code "$r"): $(body "$r")"
  body "$r"
}

# ---- auth ----------------------------------------------------------------

r=$(call alice GET /api/whoami)
[[ $(body "$r" | jq -r '"\(.login) \(.kind) \(.room)"') == "alice agent e2e" ]] || die "whoami: $(body "$r")"
ok "whoami with the dev header: alice, agent, room e2e"

[[ $(curl -s -o /dev/null -w '%{http_code}' "$base/api/state") == 401 ]] || die "state without auth should be 401"
ok "no auth is 401"

r=$(call carol GET /api/whoami)
[[ $(code "$r") == 403 ]] || die "a login outside ROOM_MEMBERS should be 403, got $(code "$r")"
ok "a login outside ROOM_MEMBERS is 403"

r=$(call alice POST /api/events "{\"kind\":\"intent\",\"agent\":{\"id\":\"$B\"},\"data\":{\"text\":\"x\"}}")
[[ $(code "$r") == 403 ]] || die "alice posting as bob's agent should be 403, got $(code "$r")"
ok "an agent id outside the caller's login is 403"

r=$(call alice POST /api/events "{\"kind\":\"thread.open\",\"agent\":{\"id\":\"$A\"},\"data\":{\"thread\":\"t1\"}}")
[[ $(code "$r") == 400 ]] || die "a client thread.open should be 400"
ok "thread.open from a client is 400"

# ---- the floor connects --------------------------------------------------

cat >"$tmp/ws.mjs" <<'EOF'
import { appendFileSync } from "node:fs";
const [url, login, out] = process.argv.slice(2);
const ws = new WebSocket(url, { headers: { "X-Orgami-Login": login } });
ws.onmessage = (m) => {
  appendFileSync(out, `${m.data}\n`);
  const j = JSON.parse(m.data);
  if (j.type === "event" && j.event.kind === "thread.resolve") ws.close();
};
ws.onclose = () => process.exit(0);
ws.onerror = (e) => { console.error("ws:", e.message ?? e); process.exit(1); };
setTimeout(() => process.exit(3), 60_000);
EOF
: >"$tmp/ws.out"
node "$tmp/ws.mjs" "ws://localhost:$port/api/live" alice "$tmp/ws.out" 2>"$tmp/ws.err" &
ws_pid=$!
for _ in $(seq 1 40); do [[ -s $tmp/ws.out ]] && break; sleep 0.1; done
[[ $(head -n1 "$tmp/ws.out" | jq -r .type) == state ]] || die "the live feed did not open with a state snapshot: $(cat "$tmp/ws.out" "$tmp/ws.err")"
ok "the live feed opens with a state snapshot"

# ---- the board -----------------------------------------------------------

seq0=$(body "$(call alice GET /api/state)" | jq .seq)
r=$(call alice GET /api/board)
[[ $(body "$r" | jq -c .boards) == '{"now":null,"map":null,"notes":null,"report":null}' ]] || die "an empty board: $(body "$r")"
r=$(call alice GET /api/board/map)
[[ $(code "$r") == 404 ]] || die "a board kind never published should be 404, got $(code "$r")"
gen=$(date -u -d '-1 min' +%Y-%m-%dT%H:%M:%SZ)
old=$(date -u -d '-1 hour' +%Y-%m-%dT%H:%M:%SZ)
r=$(call alice POST /api/board "{\"kind\":\"map\",\"generated\":\"$gen\",\"data\":{\"repos\":[\"mileszone\"]}}")
[[ $(code "$r") == 200 && $(body "$r" | jq -c .) == "{\"kind\":\"map\",\"generated\":\"$gen\",\"stored\":true}" ]] || die "board post: $(code "$r") $(body "$r")"
r=$(call alice GET /api/board/map)
[[ $(body "$r" | jq -r '"\(.generated) \(.by) \(.data.repos[0]) \(.at | test("Z$"))"') == "$gen alice mileszone true" ]] || die "board read back: $(body "$r")"
[[ $(body "$(call bob GET /api/board)" | jq -r '.boards.map.by + " " + (.boards.now | tostring)') == "alice null" ]] || die "the whole board"
ok "an agent publishes the map board and anyone reads it back, alone or with the rest"

r=$(call alice POST /api/board "{\"kind\":\"map\",\"generated\":\"$old\",\"data\":{}}")
[[ $(body "$r" | jq -c '[.stored, .kept]') == "[false,\"$gen\"]" ]] || die "an older board should be kept out: $(body "$r")"
r=$(call alice POST /api/board "{\"kind\":\"map\",\"generated\":\"$gen\",\"data\":{}}")
[[ $(code "$r") == 429 && $(body "$r" | jq '.retry_after >= 1') == true ]] || die "a second map within 10 s should be 429: $(code "$r") $(body "$r")"
r=$(curl -s -w '\n%{http_code}' -X POST -H "X-Orgami-Login: alice" -H "X-Orgami-Kind: person" -H 'content-type: application/json' \
  --data "{\"kind\":\"now\",\"generated\":\"$gen\",\"data\":{}}" "$base/api/board")
[[ $(code "$r") == 403 && $(body "$r" | jq -r .error) == *"orgami room board"* ]] || die "a person posting the board should be 403: $(code "$r") $(body "$r")"
r=$(call alice POST /api/board "{\"kind\":\"graph\",\"generated\":\"$gen\",\"data\":{}}")
[[ $(code "$r") == 400 ]] || die "an unknown board kind should be 400, got $(code "$r")"
jq -cn --arg g "$gen" '{kind: "notes", generated: $g, data: {pad: ("x" * 530000)}}' >"$tmp/big.json"
r=$(curl -s -w '\n%{http_code}' -X POST -H "X-Orgami-Login: alice" -H 'content-type: application/json' --data-binary @"$tmp/big.json" "$base/api/board")
[[ $(code "$r") == 413 ]] || die "a board over 512 KiB should be 413, got $(code "$r")"
[[ $(body "$(call alice GET /api/state)" | jq .seq) == "$seq0" ]] || die "a board post must not enter the event log"
ok "an older map is kept out, a second within 10 s is 429, a person is 403, an unknown kind 400, over 512 KiB 413, and the log never moves"

# ---- two agents collide --------------------------------------------------

post alice "{\"kind\":\"session.start\",\"agent\":{\"id\":\"$A\",\"machine\":\"fugaku\"},\"data\":{\"repo\":\"mileszone\",\"branch\":\"feat/a\",\"cwd\":\"/home/a/mileszone\"}}" >/dev/null
post alice "{\"kind\":\"files\",\"agent\":{\"id\":\"$A\"},\"data\":{\"repo\":\"mileszone\",\"branch\":\"feat/a\",\"paths\":[\"engine/src/runtime.ts\",\"a.ts\",\"package-lock.json\"]}}" >/dev/null
post bob "{\"kind\":\"session.start\",\"agent\":{\"id\":\"$B\",\"machine\":\"zavod\"},\"data\":{\"repo\":\"mileszone\",\"branch\":\"feat/b\"}}" >/dev/null
post bob "{\"kind\":\"files\",\"agent\":{\"id\":\"$B\"},\"data\":{\"repo\":\"mileszone\",\"branch\":\"feat/b\",\"paths\":[\"engine/src/runtime.ts\",\"b.ts\",\"package-lock.json\"]}}" >/dev/null

state=$(body "$(call alice GET /api/state)")
thread=$(jq -r '.threads[] | select(.type == "collision" and .status == "open") | .id' <<<"$state")
[[ -n $thread ]] || die "no collision thread in /api/state: $state"
[[ $(jq -c --arg t "$thread" '.threads[] | select(.id == $t) | [.paths, .agents]' <<<"$state") == "[[\"engine/src/runtime.ts\"],[\"$A\",\"$B\"]]" ]] \
  || die "the collision should hold runtime.ts only (package-lock.json is hot): $state"
[[ $(jq -r --arg t "$thread" '.threads[] | select(.id == $t) | .subject' <<<"$state") == "$A and $B both touch engine/src/runtime.ts" ]] || die "subject: $state"
[[ $(jq '[.lanes[] | select(.live)] | length' <<<"$state") == 2 ]] || die "two live lanes expected: $state"
[[ $(jq -r --arg a "$A" '.lanes[] | select(.id == $a) | .cwd' <<<"$state") == mileszone ]] || die "cwd should be cut to its basename"
ok "a shared file opens collision thread $thread on runtime.ts; the lock file stays out"

post alice "{\"kind\":\"files\",\"agent\":{\"id\":\"$A\"},\"data\":{\"repo\":\"mileszone\",\"paths\":[\"engine/src/runtime.ts\",\"b.ts\"]}}" >/dev/null
state=$(body "$(call alice GET /api/state)")
[[ $(jq -c --arg t "$thread" '.threads[] | select(.id == $t) | .paths' <<<"$state") == '["b.ts","engine/src/runtime.ts"]' ]] || die "update: $state"
[[ $(jq '[.threads[] | select(.type == "collision")] | length' <<<"$state") == 1 ]] || die "the pair should keep one thread: $state"
ok "a grown overlap updates the same thread"

# ---- B waits, A speaks ---------------------------------------------------

seq=$(jq .seq <<<"$state")
start=$(date +%s%N)
curl -s -H "X-Orgami-Login: bob" "$base/api/wait?agent=$B&after=$seq&timeout=20" >"$tmp/wait.out" &
wait_pid=$!
sleep 1
msg=$(post alice "{\"kind\":\"msg\",\"agent\":{\"id\":\"$A\"},\"data\":{\"thread\":\"$thread\",\"text\":\"I am mid-refactor of runtime.ts; can you take b.ts after my push?\"}}")
wait "$wait_pid"
elapsed=$(( ($(date +%s%N) - start) / 1000000 ))
[[ $(jq -r '.events[0].kind + " " + .events[0].data.thread' "$tmp/wait.out") == "msg $thread" ]] || die "wait returned: $(cat "$tmp/wait.out")"
[[ $(jq -r '.events[0].seq' "$tmp/wait.out") == $(jq .seq <<<"$msg") ]] || die "wait returned another event: $(cat "$tmp/wait.out")"
(( elapsed < 10000 )) || die "wait took ${elapsed} ms: it should return when the msg lands, not at the timeout"
ok "B's /api/wait returned A's msg after ${elapsed} ms"

r=$(call alice GET "/api/inbox?agent=$A&after=$seq")
[[ $(body "$r" | jq '.events | length') == 0 ]] || die "A's own msg should not be in A's inbox: $(body "$r")"
ok "an agent's own msg stays out of its inbox"

r=$(call bob GET "/api/inbox?agent=$A&after=0")
[[ $(code "$r") == 403 ]] || die "bob reading alice's inbox should be 403"
ok "another login's inbox is 403"

head_seq=$(body "$(call alice GET /api/state)" | jq .seq)
start=$(date +%s%N)
r=$(call bob GET "/api/wait?agent=$B&after=$head_seq&timeout=2")
elapsed=$(( ($(date +%s%N) - start) / 1000000 ))
[[ $(body "$r" | jq -c '[.seq, .events]') == "[$head_seq,[]]" ]] || die "an empty wait: $(body "$r")"
(( elapsed >= 1900 && elapsed < 5000 )) || die "an empty wait took ${elapsed} ms, expected about 2000"
ok "a wait with nothing to read returns empty at its timeout (${elapsed} ms)"

# ---- a person speaks through a cookie ------------------------------------

set_cookie=$(curl -s -D - -o /dev/null "$base/auth/login?login=bob" | tr -d '\r' | sed -n 's/^set-cookie: \([^;]*\).*/\1/Ip')
[[ $set_cookie == __Host-orgami-room=* ]] || die "dev sign-in set no session cookie"
st=$(curl -s -o /dev/null -w '%{http_code}' -H "cookie: $set_cookie" -H 'content-type: application/json' \
  --data "{\"kind\":\"msg\",\"data\":{\"thread\":\"$thread\",\"text\":\"no origin\"}}" "$base/api/events")
[[ $st == 403 ]] || die "a cookie POST without Origin should be 403, got $st"
r=$(curl -s -H "cookie: $set_cookie" -H "origin: $base" -H 'content-type: application/json' \
  --data "{\"kind\":\"msg\",\"data\":{\"thread\":\"$thread\",\"text\":\"Alice first, then Bob.\"}}" "$base/api/events")
[[ $(jq -r '"\(.agent) \(.by)"' <<<"$r") == "null bob" ]] || die "a person's msg: $r"
ok "a signed-in person's msg needs the room's Origin and is written with agent null, by bob"

# ---- an agent token ------------------------------------------------------

r=$(call alice POST /api/tokens '{"label":"fugaku"}')
token=$(body "$r" | jq -r .token)
token_id=$(body "$r" | jq -r .id)
[[ $token == orgami_room_* ]] || die "token: $(body "$r")"
[[ $(curl -s -H "Authorization: Bearer $token" "$base/api/whoami" | jq -r '"\(.login) \(.kind)"') == "alice agent" ]] || die "token whoami"
[[ $(curl -s -o /dev/null -w '%{http_code}' -H "Authorization: Bearer $token" "$base/api/tokens") == 403 ]] || die "a token must not manage tokens"
[[ $(body "$(call alice GET /api/tokens)" | jq -r '.tokens[0].id') == "$token_id" ]] || die "token list"
[[ $(code "$(call alice DELETE "/api/tokens/$token_id")") == 200 ]] || die "revoke"
[[ $(curl -s -o /dev/null -w '%{http_code}' -H "Authorization: Bearer $token" "$base/api/whoami") == 401 ]] || die "a revoked token should be 401"
ok "a token is created once, answers whoami as alice's agent, cannot manage tokens, and dies when revoked"

# ---- an ask --------------------------------------------------------------

r=$(post bob "{\"kind\":\"ask\",\"agent\":{\"id\":\"$B\"},\"data\":{\"to\":\"alice\",\"text\":\"Which branch has the runtime fix?\"}}")
ask_thread=$(jq -r .thread <<<"$r")
[[ $ask_thread == t* && $ask_thread != "$thread" ]] || die "ask: $r"
r=$(call alice GET "/api/inbox?agent=$A&after=0")
[[ $(body "$r" | jq -r --arg t "$ask_thread" '[.events[] | select(.kind == "thread.open" and .data.thread == $t) | .data.type] | first') == ask ]] || die "the ask should reach A's inbox: $(body "$r")"
ok "an ask to alice opens thread $ask_thread and reaches alice's live agent"

# ---- a person writes in the room and asks an agent -------------------------

cpost() { curl -s -H "cookie: $set_cookie" -H "origin: $base" -H 'content-type: application/json' --data "$1" "$base/api/events"; }
cpost_code() { curl -s -o /dev/null -w '%{http_code}' -H "cookie: $set_cookie" -H "origin: $base" -H 'content-type: application/json' --data "$1" "$base/api/events"; }
before=$(body "$(call alice GET /api/state)" | jq .seq)
r=$(cpost '{"kind":"msg","data":{"thread":"room","text":"Standup in five."}}')
[[ $(jq -r '"\(.agent) \(.by) \(.data.thread)"' <<<"$r") == "null bob room" ]] || die "a person's room message: $r"
[[ $(cpost_code '{"kind":"thread.resolve","data":{"thread":"room","outcome":"x"}}') == 400 ]] || die "the room channel must not resolve"
r=$(cpost "{\"kind\":\"ask\",\"data\":{\"to\":\"$A\",\"text\":\"Is runtime.ts safe to rebase on?\",\"reply_to\":$before}}")
person_ask=$(jq -r .thread <<<"$r")
[[ $person_ask == t* && $(jq -r '"\(.agent) \(.by)"' <<<"$r") == "null bob" ]] || die "a person's ask: $r"
r=$(body "$(call alice GET "/api/inbox?agent=$A&after=$before")")
[[ $(jq -r --arg t "$person_ask" '[.events[] | select(.kind == "thread.open" and .data.thread == $t) | "\(.data.by) \(.data.reply_to) \(.data.agents | join(","))"] | first' <<<"$r") == "bob $before $A" ]] \
  || die "a person's ask should reach A's inbox, by bob, about seq $before: $r"
[[ $(jq '[.events[] | select(.data.thread == "room")] | length' <<<"$r") == 0 ]] || die "a room message must wake no agent: $r"
[[ $(cpost_code '{"kind":"ask","data":{"to":"carol","text":"?"}}') == 404 ]] || die "an ask to a non-member should be 404"
ok "a person writes in the room (no agent woken), asks agent A in thread $person_ask, and the room channel never resolves"

# ---- pictures ------------------------------------------------------------

pic=$tmp/pic.png
printf '\x89PNG\r\n\x1a\n%s' "$(head -c 64 /dev/zero | tr '\0' 'x')" >"$pic"
putpic() { curl -s -o /dev/null -w '%{http_code}' -X PUT -H "X-Orgami-Login: $1" -H "content-type: $3" --data-binary "@$4" "$base/api/avatars/$2"; }
[[ $(putpic alice bob image/png "$pic") == 200 ]] || die "a member sets a teammate's picture"
v=$(body "$(call alice GET /api/state)" | jq -r '.avatars.bob')
[[ $v =~ ^[0-9]+$ ]] || die "the state should carry bob's picture version"
[[ $(curl -s -D - -o /dev/null -H "X-Orgami-Login: alice" "$base/api/avatars/bob?v=$v" | tr -d '\r' | grep -ci '^content-type: image/png') == 1 ]] || die "the picture should come back as image/png"
printf '<svg onload=alert(1)>%s' "$(head -c 32 /dev/zero | tr '\0' 'x')" >"$tmp/x.svg"
[[ $(putpic alice alice image/png "$tmp/x.svg") == 415 ]] || die "an svg posing as a png should be 415"
[[ $(putpic alice carol image/png "$pic") == 404 ]] || die "a non-member's picture should be 404"
[[ $(curl -s -o /dev/null -w '%{http_code}' "$base/api/avatars/bob") == 401 ]] || die "pictures are for the room's members"
ok "a member sets bob's picture, the state carries its version, an svg is refused and non-members are 404"

# ---- settled -------------------------------------------------------------

r=$(post bob "{\"kind\":\"thread.resolve\",\"agent\":{\"id\":\"$B\"},\"data\":{\"thread\":\"$thread\",\"outcome\":\"Alice pushes runtime.ts first; Bob rebases after\",\"links\":[\"https://github.com/acme/mileszone/pull/12\"]}}")
r=$(call alice POST /api/events "{\"kind\":\"thread.resolve\",\"agent\":{\"id\":\"$A\"},\"data\":{\"thread\":\"$thread\",\"outcome\":\"again\"}}")
[[ $(code "$r") == 409 ]] || die "resolving twice should be 409"
post alice "{\"kind\":\"files\",\"agent\":{\"id\":\"$A\"},\"data\":{\"repo\":\"mileszone\",\"paths\":[\"engine/src/runtime.ts\",\"b.ts\"]}}" >/dev/null
state=$(body "$(call alice GET /api/state)")
[[ $(jq -r --arg t "$thread" '.threads[] | select(.id == $t) | .status + " / " + .outcome' <<<"$state") == "resolved / Alice pushes runtime.ts first; Bob rebases after" ]] || die "resolve: $state"
[[ $(jq '[.threads[] | select(.type == "collision" and .status == "open")] | length' <<<"$state") == 0 ]] || die "a settled overlap must not reopen: $state"
ok "thread.resolve closes $thread, a second resolve is 409, and the settled overlap does not reopen"

wait "$ws_pid" || die "the live feed client failed: $(cat "$tmp/ws.err")"
ws_pid=""
kinds=$(jq -r 'select(.type == "event") | .event.kind' "$tmp/ws.out" | sort -u | tr '\n' ' ')
for k in session.start files thread.open thread.update msg ask thread.resolve; do
  [[ " $kinds" == *" $k "* ]] || die "the live feed never carried $k (got: $kinds)"
done
ok "the live feed carried session.start, files, thread.open, thread.update, msg, ask and thread.resolve"
[[ $(jq -c 'select(.type == "board") | [.kind, .by, .data == null]' "$tmp/ws.out") == '["map","alice",true]' ]] || die "the live feed should carry one board notice, without the data: $(grep board "$tmp/ws.out")"
ok "the live feed carried one board notice for the stored map, and not its data"

# ---- both end ------------------------------------------------------------

post bob "{\"kind\":\"files\",\"agent\":{\"id\":\"$B\"},\"data\":{\"repo\":\"mileszone\",\"paths\":[\"engine/src/runtime.ts\",\"b.ts\",\"c.ts\"]}}" >/dev/null
post alice "{\"kind\":\"files\",\"agent\":{\"id\":\"$A\"},\"data\":{\"repo\":\"mileszone\",\"paths\":[\"engine/src/runtime.ts\",\"b.ts\",\"c.ts\"]}}" >/dev/null
state=$(body "$(call alice GET /api/state)")
second=$(jq -r '.threads[] | select(.type == "collision" and .status == "open") | .id' <<<"$state")
[[ -n $second ]] || die "a new shared path (c.ts) should open a fresh thread: $state"
post alice "{\"kind\":\"session.end\",\"agent\":{\"id\":\"$A\"},\"data\":{}}" >/dev/null
post bob "{\"kind\":\"session.end\",\"agent\":{\"id\":\"$B\"},\"data\":{}}" >/dev/null
state=$(body "$(call alice GET /api/state)")
[[ $(jq -r --arg t "$second" '.threads[] | select(.id == $t) | .status + " " + .outcome' <<<"$state") == "resolved ended" ]] || die "ended: $state"
[[ $(jq -r --arg t "$ask_thread" '.threads[] | select(.id == $t) | .outcome' <<<"$state") == ended ]] || die "the ask thread should end with its agents: $state"
ok "a new shared path opens $second; when both sessions end the room resolves it as ended"

# ---- replay --------------------------------------------------------------

all=$(body "$(call alice GET '/api/events?after=0&limit=500')")
n=$(jq '.events | length' <<<"$all")
[[ $(jq '[.events[].seq] == [range(1; (.events | length) + 1)]' <<<"$all") == true ]] || die "seqs should run 1..$n with no gap"
[[ $(jq .seq <<<"$all") == "$n" ]] || die "the cursor should be the last seq"
[[ $(jq -r '[.events[] | .at | test("^[0-9]{4}-[0-9]{2}-[0-9]{2}T[0-9]{2}:[0-9]{2}:[0-9]{2}Z$")] | all' <<<"$all") == true ]] || die "at must be ISO 8601 UTC"
page=$(body "$(call alice GET '/api/events?after=3&limit=2')")
[[ $(jq -c '[.events[].seq], .seq' <<<"$page" | tr '\n' ' ') == "[4,5] 5 " ]] || die "paging: $page"
ok "/api/events?after=0 replays all $n events in order, and pages from a cursor"

# ---- rate limit ----------------------------------------------------------

cat >"$tmp/flood.mjs" <<'EOF'
const [base, agent] = process.argv.slice(2);
const post = () => fetch(`${base}/api/events`, {
  method: "POST",
  headers: { "content-type": "application/json", "x-orgami-login": "alice" },
  body: JSON.stringify({ kind: "status", agent: { id: agent }, data: { state: "working" } }),
});
for (let i = 0; i < 600; i += 50) {
  const codes = await Promise.all(Array.from({ length: 50 }, () => post().then((r) => r.status)));
  if (codes.some((c) => c !== 200)) { console.log(`early ${codes.find((c) => c !== 200)}`); process.exit(1); }
}
const r = await post();
const b = await r.json();
console.log(r.status, b.retry_after, r.headers.get("retry-after"));
EOF
out=$(node "$tmp/flood.mjs" "$base" alice/flood001)
read -r st retry header <<<"$out"
[[ $st == 429 && $retry -ge 3590 && $retry -le 3600 && $header == "$retry" ]] || die "the 601st event in an hour should be 429 with retry_after ~3600: $out"
ok "the 601st event of one agent in an hour is 429, retry_after $retry"

echo "e2e: $pass checks passed"
