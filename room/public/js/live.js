/* The wire: the room's HTTP API and its WebSocket, as docs/room.md gives
   them. Cookie auth throughout (same origin). The socket reconnects on its
   own with backoff; every reconnect starts with a fresh `state` snapshot, and
   any gap in `seq` is filled from GET /api/events. */

export class ApiError extends Error {
  constructor(status, message) { super(message); this.status = status; }
}

export async function api(method, path, body) {
  const res = await fetch(path, {
    method, credentials: "same-origin",
    headers: body !== undefined ? { "content-type": "application/json", accept: "application/json" } : { accept: "application/json" },
    body: body !== undefined ? JSON.stringify(body) : undefined,
  });
  let data = null;
  try { data = await res.json(); } catch (_) { /* empty body */ }
  if (!res.ok) {
    const msg = data && typeof data.error === "string" ? data.error : `${method} ${path} answered ${res.status}`;
    throw new ApiError(res.status, msg);
  }
  return data;
}

/* History after `after`, oldest first, in pages of 500 until `until`. */
export async function history(after, until) {
  const out = [];
  let cur = after;
  for (let guard = 0; guard < 40; guard++) {
    const page = await api("GET", `/api/events?after=${cur}&limit=500`);
    const list = Array.isArray(page) ? page : (page && Array.isArray(page.events) ? page.events : []);
    if (!list.length) break;
    out.push(...list);
    cur = list[list.length - 1].seq;
    if (list.length < 500 || (until != null && cur >= until)) break;
  }
  return out;
}

/* onState(snapshot), onEvent(event), onStatus({state: "connecting"|"live"|"retrying"|"signed-out", retryIn}),
   onBoard({kind, generated, by}): a board was published, fetch it again */
export function connectLive({ onState, onEvent, onStatus, onAvatars, onBoard }) {
  let ws = null, tries = 0, timer = 0, closed = false;
  const url = (location.protocol === "https:" ? "wss://" : "ws://") + location.host + "/api/live";

  function open() {
    onStatus({ state: tries ? "retrying" : "connecting" });
    try { ws = new WebSocket(url); } catch (_) { return retry(); }
    ws.addEventListener("open", () => { tries = 0; });
    ws.addEventListener("message", e => {
      let m;
      try { m = JSON.parse(e.data); } catch (_) { return; }
      if (!m || typeof m !== "object") return;
      if (m.type === "state") { onStatus({ state: "live" }); onState(m); }
      else if (m.type === "event" && m.event) onEvent(m.event);
      else if (m.type === "avatars" && onAvatars) onAvatars(m.avatars);
      else if (m.type === "board" && onBoard && typeof m.kind === "string") onBoard(m);
    });
    ws.addEventListener("close", e => {
      ws = null;
      if (closed) return;
      if (e.code === 4401 || e.code === 1008) { onStatus({ state: "signed-out" }); return; }
      retry();
    });
  }
  function retry() {
    tries++;
    const wait = Math.min(30000, 1000 * 2 ** Math.min(tries - 1, 5)) * (0.75 + Math.random() * 0.5);
    onStatus({ state: "retrying", retryIn: wait, at: Date.now() + wait });
    clearTimeout(timer);
    timer = setTimeout(open, wait);
  }
  const now = () => { clearTimeout(timer); if (!ws) { tries = Math.max(tries, 1); open(); } };
  addEventListener("online", now);
  document.addEventListener("visibilitychange", () => { if (document.visibilityState === "visible" && !ws) now(); });
  open();
  return { close() { closed = true; clearTimeout(timer); ws && ws.close(); }, now };
}
