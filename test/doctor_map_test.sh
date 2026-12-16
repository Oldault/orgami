#!/usr/bin/env bash
# `orgami doctor` on the map: fresh is ok, more than seven days is stale, and a
# map of any age is a warning when the scan after it failed or was interrupted —
# graph.json only changes on success, so without cache/scan.json a scan that
# keeps dying reads as a map a few days old. The trace itself is pinned too:
# a scan that dies after taking the lock writes it, atomically, with its status.
# Stub gh, temp HOME — no org, no token, no network.
set -euo pipefail
cd "$(dirname "${BASH_SOURCE[0]}")/.."
ROOT=$PWD

tmp=$(mktemp -d)
trap 'rm -rf "$tmp"' EXIT
fail=0
check() {
  if [[ $2 == "$3" ]]; then echo "ok   $1"; else
    echo "FAIL $1: expected '$3', got '$2'" >&2; fail=1
  fi
}

unset XDG_CONFIG_HOME XDG_DATA_HOME XDG_STATE_HOME ORGAMI_COMPANY CLAUDE_CONFIG_DIR CLAUDE_PLUGIN_ROOT
export HOME="$tmp/home" ORGAMI_HOME="$tmp/orgami" ORGAMI_AUTOUPDATE=0
c="$ORGAMI_HOME/acme"
mkdir -p "$HOME" "$c/map" "$c/cache" "$tmp/bin"
echo '{"default": "acme"}' >"$ORGAMI_HOME/config.json"
echo '{"org": "acme", "include": ["app"]}' >"$c/config.json"
printf '#!/bin/sh\nexit 1\n' >"$tmp/bin/gh"
chmod +x "$tmp/bin/gh"
export PATH="$tmp/bin:$PATH"

map() { jq -n --arg g "$(date -u -d "@$(($(date +%s) - $1 * 86400))" +%Y-%m-%dT%H:%M:%SZ)" \
  '{generated: $g, nodes: [], edges: []}' >"$c/map/graph.json"; }
doctor() { "$ROOT/bin/orgami" doctor --json | jq -c '.checks[] | select(.name == "map") | [.ok, .detail, .fix]'; }

map 4
check "four days, no trace: ok" "$(doctor | jq -c '.[0]')" "true"
check "and in plain words" "$(doctor | jq -r '.[1]' | grep -c ', 4 days ago$')" "1"
map 9
check "nine days: stale, with the command" "$(doctor | jq -c '[.[0], .[2]]')" '[false,"orgami scan"]'

map 4
echo '{"at": "2026-12-15T09:12:44Z", "ok": false, "status": 1}' >"$c/cache/scan.json"
check "four days after a failed scan: a warning" "$(doctor | jq -c '.[0]')" "false"
check "that says when the last scan failed" \
  "$(doctor | jq -r '.[1]' | grep -c 'the last scan, 2026-12-15 09:12 UTC, failed (exit 1)')" "1"
check "and what to run" "$(doctor | jq -r '.[2]')" "orgami scan — it says why it stops"
echo '{"at": "2026-12-15T09:12:44Z", "ok": false, "status": 130, "only": "app"}' >"$c/cache/scan.json"
check "an interrupted --only scan says so" \
  "$(doctor | jq -r '.[1]' | grep -c 'the last scan (--only app), 2026-12-15 09:12 UTC, was interrupted')" "1"
echo '{"at": "2026-12-15T09:12:44Z", "ok": true, "status": 0}' >"$c/cache/scan.json"
check "a scan that succeeded after it: ok again" "$(doctor | jq -c '.[0]')" "true"
rm "$c/map/graph.json"
echo '{"at": "2026-12-15T09:12:44Z", "ok": false, "status": 1}' >"$c/cache/scan.json"
check "no map yet, and the scan fails: both said" \
  "$(doctor | jq -r '.[1]' | grep -c '^no map yet for acme — the last scan')" "1"

# --- the trace a scan leaves ----------------------------------------------------
# gh lists nothing the include names, so the scan dies after it took the lock.
rm -f "$c/cache/scan.json"
cat >"$tmp/bin/gh" <<'GH'
#!/bin/sh
case "$1 $2" in
  "api orgs/"*) echo '[]' ;;
  "api users/"*) echo Organization ;;
  *) exit 1 ;;
esac
GH
st=0
"$ROOT/bin/orgami" scan >/dev/null 2>"$tmp/err" || st=$?
check "the scan died" "$st" "1"
check "and left a trace saying so" "$(jq -c '[.ok, .status, (.at | test("^[0-9]{4}-[0-9]{2}-[0-9]{2}T"))]' "$c/cache/scan.json")" \
  '[false,1,true]'
check "with no temp copy beside it" "$(find "$c/cache" -name 'scan.json.tmp.*' | wc -l | tr -d ' ')" "0"
check "nor a lock" "$([[ -e $c/cache/.scan.lock ]] && echo held || echo free)" "free"

# A scan refused at the lock does not overwrite the trace of the one holding it.
# The holder is a live process whose command line names orgami, which is
# what scan_lock_alive asks for.
bash -c 'exec -a orgami-holder sleep 30' &
holder=$!
mkdir "$c/cache/.scan.lock"
echo "$holder" >"$c/cache/.scan.lock/pid"
echo '{"at": "x", "ok": true, "status": 0}' >"$c/cache/scan.json"
"$ROOT/bin/orgami" scan >/dev/null 2>&1 || true
kill "$holder" 2>/dev/null || true
wait "$holder" 2>/dev/null || true
check "a scan refused at the lock leaves the trace alone" "$(jq -c .ok "$c/cache/scan.json")" "true"

exit "$fail"
