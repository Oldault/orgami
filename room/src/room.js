// The room: one Durable Object per team, holding the append-only log, the lanes
// and threads folded from it, the agent tokens, and the live connections.
//
// Every write happens synchronously inside one storage transaction, so an
// event, the lane it moves and the collision threads it opens land together or
// not at all, and nothing else runs in between.

import { DurableObject } from "cloudflare:workers";
import { fail, json, readJson } from "./http.js";
import { validateEvent, agentOwnedBy, isAgentId, isoSeconds, cut, ROOM_THREAD } from "./logic/events.js";
import { foldLane, isLive, opensLane, recentLanes, LIVE_MS, RECENT_MS } from "./logic/lanes.js";
import { compileHot, planCollisions, DEFAULT_HOT } from "./logic/collisions.js";
import { selectInbox, inboxCursor, INBOX_KINDS } from "./logic/inbox.js";
import { rateDecision, pivotOffset, RATE_LIMIT, RATE_WINDOW_MS } from "./logic/rate.js";
import { parseMembers, memberLogin, newToken, hashToken, randomId } from "./logic/auth.js";
import { sniffImage, AVATAR_MAX } from "./logic/avatars.js";
import { validateBoard, boardDecision, isoMs, BOARD_KINDS, BOARD_MAX } from "./logic/board.js";

const SCHEMA = `
CREATE TABLE IF NOT EXISTS events (
  seq INTEGER PRIMARY KEY,
  at_ms INTEGER NOT NULL,
  kind TEXT NOT NULL,
  agent TEXT,
  actor TEXT,
  thread TEXT,
  body TEXT NOT NULL
);
CREATE INDEX IF NOT EXISTS events_actor ON events (actor, at_ms);
CREATE INDEX IF NOT EXISTS events_thread ON events (thread, seq);
CREATE TABLE IF NOT EXISTS lanes (
  id TEXT PRIMARY KEY,
  login TEXT NOT NULL,
  last_ms INTEGER NOT NULL,
  ended INTEGER NOT NULL,
  body TEXT NOT NULL
);
CREATE INDEX IF NOT EXISTS lanes_last ON lanes (last_ms);
CREATE TABLE IF NOT EXISTS threads (
  id TEXT PRIMARY KEY,
  type TEXT NOT NULL,
  status TEXT NOT NULL,
  updated_ms INTEGER NOT NULL,
  body TEXT NOT NULL
);
CREATE INDEX IF NOT EXISTS threads_status ON threads (status, updated_ms);
CREATE TABLE IF NOT EXISTS thread_agents (
  thread TEXT NOT NULL,
  agent TEXT NOT NULL,
  PRIMARY KEY (thread, agent)
);
CREATE INDEX IF NOT EXISTS thread_agents_agent ON thread_agents (agent);
CREATE TABLE IF NOT EXISTS settled (
  pair_key TEXT PRIMARY KEY,
  paths TEXT NOT NULL
);
CREATE TABLE IF NOT EXISTS avatars (
  login TEXT PRIMARY KEY,
  type TEXT NOT NULL,
  data BLOB NOT NULL,
  v INTEGER NOT NULL
);
CREATE TABLE IF NOT EXISTS tokens (
  id TEXT PRIMARY KEY,
  hash TEXT NOT NULL UNIQUE,
  login TEXT NOT NULL,
  label TEXT,
  created_at TEXT NOT NULL,
  last_used_ms INTEGER NOT NULL DEFAULT 0
);
CREATE TABLE IF NOT EXISTS boards (
  kind TEXT PRIMARY KEY,
  generated_ms INTEGER NOT NULL,
  by TEXT NOT NULL,
  at_ms INTEGER NOT NULL,
  body TEXT NOT NULL
);
CREATE TABLE IF NOT EXISTS meta (
  k TEXT PRIMARY KEY,
  v INTEGER NOT NULL
);
`;

const PAGE_LIMIT = 500;
const LIST_LIMIT = 200;
const WAIT_MAX_S = 50;
const WAIT_DEFAULT_S = 25;
const TOKENS_PER_LOGIN = 50;
// last_used_ms is for the token list, not an audit trail: writing it on every
// call would double the writes of a busy agent.
const TOKEN_TOUCH_MS = 3600 * 1000;

function threadView(t) {
  const { pair_key: _key, ...rest } = t;
  return rest;
}

function intParam(url, name, fallback) {
  const raw = url.searchParams.get(name);
  if (raw === null || raw === "") return fallback;
  const n = Number(raw);
  return Number.isSafeInteger(n) && n >= 0 ? n : null;
}

export class Room extends DurableObject {
  constructor(ctx, env) {
    super(ctx, env);
    this.sql = ctx.storage.sql;
    this.sql.exec(SCHEMA);
    this.head = this.sql.exec("SELECT COALESCE(MAX(seq), 0) AS s FROM events").one().s;
    // Long-polls waiting in /api/wait. They live in memory, which is safe: an
    // open request keeps the object awake, so they are never lost to eviction.
    this.waiters = new Set();
    this.hot = compileHot(env.ROOM_HOT ?? DEFAULT_HOT);
    this.members = parseMembers(env.ROOM_MEMBERS);
    // A ping from the floor is answered without waking a hibernating object.
    ctx.setWebSocketAutoResponse(new WebSocketRequestResponsePair("ping", "pong"));
  }

  rows(query, ...args) {
    return this.sql.exec(query, ...args).toArray();
  }

  // ---- requests ----------------------------------------------------------

  async fetch(request) {
    const url = new URL(request.url);
    const who = this.identify(request);
    if (who instanceof Response) return who;
    const { pathname } = url;
    const m = request.method;

    if (pathname === "/api/whoami" && m === "GET") {
      return json({ login: who.login, kind: who.kind, room: this.env.ROOM_NAME || "room" });
    }
    if (pathname === "/api/events" && m === "POST") return this.post(request, who);
    if (pathname === "/api/events" && m === "GET") return this.history(url);
    if (pathname === "/api/state" && m === "GET") {
      this.sweep();
      return json(this.state(Date.now()));
    }
    if ((pathname === "/api/inbox" || pathname === "/api/wait") && m === "GET") {
      return this.inboxRequest(url, who, pathname === "/api/wait");
    }
    if (pathname === "/api/live" && m === "GET") return this.live(request, who);
    if (pathname === "/api/tokens" && (m === "GET" || m === "POST")) {
      if (!who.person) return fail(403, "tokens are managed by a signed-in person on the floor, not with a token");
      return m === "POST" ? this.createToken(request, who) : this.listTokens(who);
    }
    if (pathname === "/api/board" && m === "POST") return this.postBoard(request, who);
    if (pathname === "/api/board" && m === "GET") return this.boards();
    const board = /^\/api\/board\/([a-z]{1,20})$/.exec(pathname);
    if (board && m === "GET") return this.board(board[1]);
    const pic = /^\/api\/avatars\/([A-Za-z0-9-]{1,39})$/.exec(pathname);
    if (pic && m === "GET") return this.avatar(pic[1], url);
    if (pic && m === "PUT") return this.setAvatar(pic[1], request);
    if (pic && m === "DELETE") return this.setAvatar(pic[1], null);
    const tok = /^\/api\/tokens\/([A-Za-z0-9]{1,32})$/.exec(pathname);
    if (tok && m === "DELETE") {
      if (!who.person) return fail(403, "tokens are managed by a signed-in person on the floor, not with a token");
      return this.revokeToken(tok[1], who);
    }
    return fail(404, `no ${m} ${pathname} here: the endpoints are listed in docs/room.md, "The API"`);
  }

  // The Worker proved a cookie or the dev header and passes the login; a
  // bearer token is resolved here, where the tokens live.
  identify(request) {
    let claim;
    try {
      claim = JSON.parse(request.headers.get("x-room-who") ?? "");
    } catch {
      claim = null;
    }
    if (claim?.via === "token") {
      const row = this.rows("SELECT id, login, last_used_ms FROM tokens WHERE hash = ?", claim.hash)[0];
      if (!row) return fail(401, "this token is not known to the room (revoked, or from another room): create one on the floor with \"connect a machine\"");
      const login = memberLogin(this.members, row.login);
      if (!login) return fail(403, `${row.login} is no longer in this room's ROOM_MEMBERS: ask the room's owner to add the login back`);
      const now = Date.now();
      if (now - row.last_used_ms > TOKEN_TOUCH_MS) this.sql.exec("UPDATE tokens SET last_used_ms = ? WHERE id = ?", now, row.id);
      return { login, agent: true, person: false, kind: "agent" };
    }
    if (claim?.via === "cookie" && claim.login) return { login: claim.login, agent: false, person: true, kind: "person" };
    if (claim?.via === "dev" && claim.login) {
      return { login: claim.login, agent: true, person: true, kind: claim.kind === "person" ? "person" : "agent" };
    }
    return fail(401, "sign in on the floor, or send Authorization: Bearer <token>");
  }

  async post(request, who) {
    const body = await readJson(request);
    if (body instanceof Response) return body;
    const now = Date.now();
    const result = this.transaction(() => this.append(body, who, now));
    if (result instanceof Response) return result;
    this.publish(result.published);
    await this.schedule(now);
    return json(result.reply);
  }

  // Run fn inside one storage transaction. A throw rolls the writes back, so
  // the in-memory head is re-read to match.
  transaction(fn) {
    try {
      return this.ctx.storage.transactionSync(fn);
    } catch (err) {
      this.head = this.sql.exec("SELECT COALESCE(MAX(seq), 0) AS s FROM events").one().s;
      throw err;
    }
  }

  // ---- the log -----------------------------------------------------------

  append(body, who, now) {
    const v = validateEvent(body, who);
    if (v.error) return fail(v.status, v.error);
    const draft = v.event;
    const d = draft.data;

    let thread = null;
    if (d.thread === ROOM_THREAD) {
      if (draft.kind === "thread.resolve") return fail(400, "the room's own channel is never resolved: resolve a thread from /api/state");
    } else if (draft.kind === "msg" || draft.kind === "thread.resolve") {
      thread = this.thread(d.thread);
      if (!thread) return fail(404, `no thread ${d.thread} in this room: read /api/state for the open ones`);
      if (draft.kind === "thread.resolve" && thread.status !== "open") {
        return fail(409, `thread ${d.thread} is already resolved (${thread.outcome}): nothing to do, or say more with a msg`);
      }
    }
    if (d.reply_to !== undefined && d.reply_to > this.head) return fail(400, `reply_to ${d.reply_to} is past the last event (${this.head}): send the seq of the message you answer`);

    let askAgents = null;
    if (draft.kind === "ask") {
      askAgents = this.askTargets(draft.agent?.id ?? null, d.to, now);
      if (askAgents instanceof Response) return askAgents;
    }

    const actor = draft.agent ? draft.agent.id : `@${draft.by}`;
    const limited = this.rateLimit(actor, now);
    if (limited) return limited;

    const published = [];
    if (draft.kind === "ask") {
      // The thread id goes into the ask itself, so a replay links them.
      d.thread = this.nextThreadId();
      if (isAgentId(d.to)) d.to = askAgents.find((a) => a.toLowerCase() === d.to.toLowerCase()) ?? d.to;
    }
    const event = this.insert(draft, now, actor);
    published.push(event);
    if (draft.agent) this.fold(event);

    if (draft.kind === "ask") {
      // A person's question is about the asked agent's work: its repo names it.
      const lane = this.lane(draft.agent?.id ?? askAgents[0]);
      published.push(this.openThread({
        id: d.thread,
        type: "ask",
        subject: d.text,
        repo: lane?.repo ?? null,
        paths: [],
        agents: askAgents,
        to: d.to,
        by: draft.agent?.id ?? draft.by,
        reply_to: d.reply_to,
      }, now));
    }
    if (draft.kind === "thread.resolve") {
      thread.status = "resolved";
      thread.outcome = d.outcome;
      thread.links = d.links ?? [];
      thread.resolved_seq = event.seq;
      thread.resolved_at = event.at;
      thread.resolved_by = draft.agent?.id ?? draft.by;
      this.saveThread(thread, now);
      if (thread.type === "collision") {
        this.sql.exec("INSERT OR REPLACE INTO settled (pair_key, paths) VALUES (?, ?)", thread.pair_key, JSON.stringify(thread.paths));
      }
    }
    published.push(...this.collide(now));

    const reply = draft.kind === "ask" ? { ...event, thread: d.thread } : event;
    return { reply, published };
  }

  // An ask to an agent id goes to that agent; an ask to a login goes to that
  // person's live agents now, and the person sees it on the floor. `from` is
  // the asking agent, or null for a person, who is in no thread's agents and
  // reads it on the floor.
  askTargets(from, to, now) {
    if (isAgentId(to)) {
      const row = this.rows("SELECT id FROM lanes WHERE lower(id) = lower(?)", to)[0];
      if (!row) return fail(404, `no agent ${to} in this room: read /api/state for the lanes`);
      return [...new Set([from, row.id].filter(Boolean))];
    }
    const login = this.members.length ? memberLogin(this.members, to) : to;
    if (!login) return fail(404, `${to} is not a member of this room: ask an agent id from /api/state, or a login in ROOM_MEMBERS`);
    const theirs = this.rows("SELECT body FROM lanes WHERE lower(login) = lower(?) AND ended = 0 AND last_ms > ?", login, now - LIVE_MS)
      .map((r) => JSON.parse(r.body))
      .filter((l) => isLive(l, now) && l.id !== from)
      .map((l) => l.id)
      .sort();
    if (!from && !theirs.length) return fail(409, `${login} has no live agent to ask: write in the room instead, or ask an agent id from /api/state`);
    return from ? [from, ...theirs] : theirs;
  }

  rateLimit(actor, now) {
    const since = now - RATE_WINDOW_MS;
    const count = this.sql.exec("SELECT COUNT(*) AS n FROM events WHERE actor = ? AND at_ms > ?", actor, since).one().n;
    if (count < RATE_LIMIT) return null;
    const pivot = this.sql.exec(
      "SELECT at_ms FROM events WHERE actor = ? AND at_ms > ? ORDER BY at_ms LIMIT 1 OFFSET ?",
      actor, since, pivotOffset(count),
    ).one().at_ms;
    const d = rateDecision({ count, pivotMs: pivot, nowMs: now });
    return fail(
      429,
      `${actor} sent ${RATE_LIMIT} events in the last hour: wait ${d.retry_after} s, and send files only when the set changes`,
      { retry_after: d.retry_after },
      { "retry-after": String(d.retry_after) },
    );
  }

  insert(draft, now, actor = null) {
    const seq = this.head + 1;
    const event = { seq, at: isoSeconds(now), kind: draft.kind, agent: draft.agent ?? null };
    if (draft.by) event.by = draft.by;
    event.data = draft.data;
    this.sql.exec(
      "INSERT INTO events (seq, at_ms, kind, agent, actor, thread, body) VALUES (?, ?, ?, ?, ?, ?, ?)",
      seq, now, draft.kind, draft.agent?.id ?? null, actor, draft.data.thread ?? null, JSON.stringify(event),
    );
    this.head = seq;
    return event;
  }

  lane(id) {
    const row = this.rows("SELECT body FROM lanes WHERE id = ?", id)[0];
    return row ? JSON.parse(row.body) : null;
  }

  fold(event) {
    const prev = this.lane(event.agent.id);
    if (!prev && !opensLane(event)) return;
    const lane = foldLane(prev, event);
    this.sql.exec(
      `INSERT INTO lanes (id, login, last_ms, ended, body) VALUES (?, ?, ?, ?, ?)
       ON CONFLICT (id) DO UPDATE SET login = excluded.login, last_ms = excluded.last_ms, ended = excluded.ended, body = excluded.body`,
      lane.id, lane.login, Date.parse(lane.last_at), lane.ended_at ? 1 : 0, JSON.stringify(lane),
    );
  }

  // ---- threads -----------------------------------------------------------

  thread(id) {
    const row = this.rows("SELECT body FROM threads WHERE id = ?", id)[0];
    return row ? JSON.parse(row.body) : null;
  }

  saveThread(t, now) {
    t.updated_at = isoSeconds(now);
    this.sql.exec(
      "INSERT OR REPLACE INTO threads (id, type, status, updated_ms, body) VALUES (?, ?, ?, ?, ?)",
      t.id, t.type, t.status, now, JSON.stringify(t),
    );
  }

  nextThreadId() {
    this.sql.exec("INSERT INTO meta (k, v) VALUES ('threads', 1) ON CONFLICT (k) DO UPDATE SET v = v + 1");
    return `t${this.sql.exec("SELECT v FROM meta WHERE k = 'threads'").one().v}`;
  }

  // Writes the thread and its thread.open event; returns the event.
  openThread(spec, now) {
    const data = { thread: spec.id, type: spec.type, subject: cut(spec.subject) };
    if (spec.repo) data.repo = spec.repo;
    if (spec.type === "collision") data.paths = spec.paths;
    data.agents = spec.agents;
    if (spec.to) data.to = spec.to;
    if (spec.by && spec.type === "ask") data.by = spec.by;
    if (spec.reply_to) data.reply_to = spec.reply_to;
    const event = this.insert({ kind: "thread.open", agent: null, data }, now);
    const t = {
      id: spec.id,
      type: spec.type,
      subject: data.subject,
      repo: spec.repo ?? null,
      paths: spec.paths ?? [],
      agents: spec.agents,
      ...(spec.to ? { to: spec.to, by: spec.by } : {}),
      ...(spec.reply_to ? { reply_to: spec.reply_to } : {}),
      status: "open",
      opened_seq: event.seq,
      opened_at: event.at,
      updated_at: event.at,
      resolved_seq: null,
      resolved_at: null,
      resolved_by: null,
      outcome: null,
      links: [],
      ...(spec.pair_key ? { pair_key: spec.pair_key } : {}),
    };
    this.saveThread(t, now);
    for (const a of spec.agents) this.sql.exec("INSERT OR IGNORE INTO thread_agents (thread, agent) VALUES (?, ?)", spec.id, a);
    return event;
  }

  // Opens, updates and closes collision threads to match the lanes as they are
  // at `now`. Returns the events it wrote.
  collide(now) {
    const lanes = this.rows("SELECT body FROM lanes WHERE ended = 0 AND last_ms > ?", now - LIVE_MS).map((r) => JSON.parse(r.body));
    const open = this.rows("SELECT body FROM threads WHERE status = 'open'").map((r) => JSON.parse(r.body));
    const settled = Object.fromEntries(this.rows("SELECT pair_key, paths FROM settled").map((r) => [r.pair_key, JSON.parse(r.paths)]));
    const plan = planCollisions({ lanes, openThreads: open, settled, nowMs: now, hot: this.hot });
    const out = [];

    for (const r of plan.resolve) {
      const t = this.thread(r.thread);
      const event = this.insert({ kind: "thread.resolve", agent: null, data: { thread: r.thread, outcome: r.outcome } }, now);
      Object.assign(t, { status: "resolved", outcome: r.outcome, resolved_seq: event.seq, resolved_at: event.at, resolved_by: null });
      this.saveThread(t, now);
      if (r.key) this.sql.exec("DELETE FROM settled WHERE pair_key = ?", r.key);
      out.push(event);
    }
    for (const u of plan.update) {
      const t = this.thread(u.thread);
      out.push(this.insert({ kind: "thread.update", agent: null, data: { thread: u.thread, paths: u.paths } }, now));
      t.paths = u.paths;
      this.saveThread(t, now);
    }
    for (const o of plan.open) {
      out.push(this.openThread({ id: this.nextThreadId(), type: "collision", subject: o.subject, repo: o.repo, paths: o.paths, agents: o.agents, pair_key: o.key }, now));
    }
    for (const key of plan.settleClear) this.sql.exec("DELETE FROM settled WHERE pair_key = ?", key);
    return out;
  }

  // Lanes also stop being live by time alone. Any read that shows liveness
  // settles it first, and the alarm does it for a room nobody is reading.
  sweep() {
    const events = this.transaction(() => this.collide(Date.now()));
    this.publish(events);
  }

  async schedule(now) {
    const { m } = this.sql.exec("SELECT MIN(last_ms) AS m FROM lanes WHERE ended = 0 AND last_ms > ?", now - LIVE_MS).one();
    if (m !== null) await this.ctx.storage.setAlarm(m + LIVE_MS + 1000);
  }

  async alarm() {
    try {
      this.sweep();
    } finally {
      await this.schedule(Date.now());
    }
  }

  // ---- reading -----------------------------------------------------------

  state(now) {
    const lanes = recentLanes(
      this.rows("SELECT body FROM lanes WHERE last_ms > ? ORDER BY last_ms DESC LIMIT ?", now - LIVE_MS - RECENT_MS, LIST_LIMIT).map((r) => JSON.parse(r.body)),
      now,
    );
    const threads = this.rows(
      "SELECT body FROM threads WHERE status = 'open' OR updated_ms > ? ORDER BY updated_ms DESC LIMIT ?",
      now - RECENT_MS, LIST_LIMIT,
    ).map((r) => threadView(JSON.parse(r.body)));
    return { seq: this.head, room: this.env.ROOM_NAME || "room", org: this.env.ROOM_ORG || null, lanes, threads, avatars: this.avatarVersions() };
  }

  history(url) {
    const after = intParam(url, "after", 0);
    const limit = intParam(url, "limit", 100);
    if (after === null || limit === null) return fail(400, "after and limit must be whole numbers: /api/events?after=0&limit=500");
    const n = Math.min(Math.max(limit, 1), PAGE_LIMIT);
    const events = this.rows("SELECT body FROM events WHERE seq > ? ORDER BY seq LIMIT ?", after, n).map((r) => JSON.parse(r.body));
    return json({ seq: inboxCursor(events, n, this.head), events });
  }

  inbox(agentId, after) {
    const ids = new Set(this.rows("SELECT thread FROM thread_agents WHERE agent = ?", agentId).map((r) => r.thread));
    if (!ids.size) return { seq: Math.max(after, this.head), events: [] };
    const kinds = INBOX_KINDS.map(() => "?").join(", ");
    const scanned = this.rows(
      `SELECT body FROM events WHERE seq > ? AND kind IN (${kinds})
       AND thread IN (SELECT thread FROM thread_agents WHERE agent = ?) ORDER BY seq LIMIT ?`,
      after, ...INBOX_KINDS, agentId, PAGE_LIMIT,
    ).map((r) => JSON.parse(r.body));
    return { seq: Math.max(after, inboxCursor(scanned, PAGE_LIMIT, this.head)), events: selectInbox(scanned, agentId, ids) };
  }

  inboxRequest(url, who, hold) {
    if (!who.agent) return fail(403, "the inbox is an agent's: call it with that agent's token");
    const raw = url.searchParams.get("agent");
    const agentId = agentOwnedBy(raw, who.login);
    if (!agentId) return fail(isAgentId(raw) ? 403 : 400, `agent must be "${who.login}/<session>", an agent of this token's login`);
    const after = intParam(url, "after", 0);
    const timeout = intParam(url, "timeout", WAIT_DEFAULT_S);
    if (after === null || timeout === null) return fail(400, "after and timeout must be whole numbers");
    this.sweep();
    const now = this.inbox(agentId, after);
    if (!hold || now.events.length || timeout === 0) return json(now);

    return new Promise((resolve) => {
      const w = { agent: agentId, after, resolve };
      w.timer = setTimeout(() => {
        this.waiters.delete(w);
        resolve(json(this.inbox(agentId, after)));
      }, Math.min(timeout, WAIT_MAX_S) * 1000);
      this.waiters.add(w);
    });
  }

  // Sends what was just written to every open floor, and releases every
  // long-poll that now has something to read.
  // ---- pictures ----------------------------------------------------------

  // login -> version, for the floor to build /api/avatars/<login>?v=<version>.
  avatarVersions() {
    return Object.fromEntries(this.rows("SELECT login, v FROM avatars").map((r) => [r.login, r.v]));
  }

  avatar(login, url) {
    const row = this.rows("SELECT type, data, v FROM avatars WHERE lower(login) = lower(?)", login)[0];
    if (!row) return fail(404, `${login} has no picture: the floor shows their initial`);
    const pinned = url.searchParams.get("v") === String(row.v);
    return new Response(row.data, {
      headers: {
        "content-type": row.type,
        "x-content-type-options": "nosniff",
        "cache-control": pinned ? "private, max-age=31536000, immutable" : "private, no-cache",
      },
    });
  }

  // Any member may set any member's picture: the room is the team's own, and
  // a teammate is often the one who picks it. Null clears it.
  async setAvatar(login, request) {
    const member = this.members.length ? memberLogin(this.members, login) : login;
    if (!member) return fail(404, `${login} is not a member of this room: pictures are for the logins in ROOM_MEMBERS`);
    if (request) {
      const declared = Number(request.headers.get("content-length") ?? 0);
      if (declared > AVATAR_MAX) return fail(413, `the picture is ${declared} bytes; the room keeps ${AVATAR_MAX}: send a smaller one (256 px is plenty)`);
      const bytes = new Uint8Array(await request.arrayBuffer());
      if (bytes.length > AVATAR_MAX) return fail(413, `the picture is ${bytes.length} bytes; the room keeps ${AVATAR_MAX}: send a smaller one (256 px is plenty)`);
      const type = sniffImage(bytes);
      if (!type) return fail(415, "send the picture as PNG, JPEG or WebP bytes");
      this.sql.exec(
        `INSERT INTO avatars (login, type, data, v) VALUES (?, ?, ?, ?)
         ON CONFLICT (login) DO UPDATE SET type = excluded.type, data = excluded.data, v = excluded.v`,
        member, type, bytes, Date.now(),
      );
    } else {
      this.sql.exec("DELETE FROM avatars WHERE lower(login) = lower(?)", member);
    }
    const avatars = this.avatarVersions();
    const msg = JSON.stringify({ type: "avatars", avatars });
    for (const ws of this.ctx.getWebSockets()) {
      try {
        ws.send(msg);
      } catch {
        // closing; webSocketClose tidies it
      }
    }
    return json({ login: member, avatars });
  }

  publish(events) {
    if (!events.length) return;
    const sockets = this.ctx.getWebSockets();
    for (const event of events) {
      const msg = JSON.stringify({ type: "event", event });
      for (const ws of sockets) {
        try {
          ws.send(msg);
        } catch {
          // A socket closing as we send; webSocketClose tidies it.
        }
      }
    }
    for (const w of [...this.waiters]) {
      const r = this.inbox(w.agent, w.after);
      if (!r.events.length) continue;
      this.waiters.delete(w);
      clearTimeout(w.timer);
      w.resolve(json(r));
    }
  }

  // ---- the floor's live feed --------------------------------------------

  live(request, who) {
    if (!who.person) return fail(403, "the live feed is for people signed in on the floor; agents use /api/wait");
    if (request.headers.get("Upgrade")?.toLowerCase() !== "websocket") {
      return fail(426, "open /api/live as a WebSocket");
    }
    this.sweep();
    const [client, server] = Object.values(new WebSocketPair());
    // acceptWebSocket rather than server.accept(): the object can hibernate
    // between events while the floor stays connected.
    this.ctx.acceptWebSocket(server);
    server.serializeAttachment({ login: who.login });
    server.send(JSON.stringify({ type: "state", ...this.state(Date.now()) }));
    return new Response(null, { status: 101, webSocket: client });
  }

  async webSocketMessage(ws, message) {
    // The feed is one-way; "state" asks for a fresh snapshot after a gap.
    if (message === "state") ws.send(JSON.stringify({ type: "state", ...this.state(Date.now()) }));
  }

  async webSocketClose(ws, code, reason) {
    // A browser's plain ws.close() sends no code, which arrives as 1005 and
    // may not be sent back; echoing it left the floor with an abnormal 1006.
    const reply = code === 1005 || code === 1006 ? 1000 : code;
    try {
      ws.close(reply, reason);
    } catch {
      // Already closed by the runtime's own reply; nothing left to do.
    }
  }

  // ---- the board ---------------------------------------------------------

  // Only an agent's token publishes: the board is what orgami derived on a
  // machine, and a person on the floor has nothing to derive it from.
  async postBoard(request, who) {
    if (who.kind !== "agent") return fail(403, "the board is published by `orgami room board` with an agent token, not from the floor");
    const body = await readJson(request, BOARD_MAX, `the body is over ${BOARD_MAX} bytes: the room keeps boards up to 512 KiB`);
    if (body instanceof Response) return body;
    const now = Date.now();
    const v = validateBoard(body, now);
    if (v.error) return fail(v.status, v.error);
    const generated = isoMs(v.generatedMs);
    const stored = this.rows("SELECT generated_ms, at_ms FROM boards WHERE kind = ?", v.kind)[0] ?? null;
    const d = boardDecision({ stored, generatedMs: v.generatedMs, nowMs: now });
    if (d.kept) return json({ kind: v.kind, generated, stored: false, kept: d.kept });
    if (d.retry_after) {
      return fail(
        429,
        `the ${v.kind} board was replaced less than 10 s ago: wait ${d.retry_after} s, and publish when the output changes`,
        { retry_after: d.retry_after },
        { "retry-after": String(d.retry_after) },
      );
    }
    this.sql.exec(
      `INSERT INTO boards (kind, generated_ms, by, at_ms, body) VALUES (?, ?, ?, ?, ?)
       ON CONFLICT (kind) DO UPDATE SET generated_ms = excluded.generated_ms, by = excluded.by, at_ms = excluded.at_ms, body = excluded.body`,
      v.kind, v.generatedMs, who.login, now, JSON.stringify(v.data),
    );
    // A notice, not the board: a floor fetches the kind it shows, and the
    // event log never carries a snapshot that the next one replaces.
    const msg = JSON.stringify({ type: "board", kind: v.kind, generated, by: who.login });
    for (const ws of this.ctx.getWebSockets()) {
      try {
        ws.send(msg);
      } catch {
        // closing; webSocketClose tidies it
      }
    }
    return json({ kind: v.kind, generated, stored: true });
  }

  boardView(row) {
    return { generated: isoMs(row.generated_ms), by: row.by, at: isoMs(row.at_ms), data: JSON.parse(row.body) };
  }

  boards() {
    const out = Object.fromEntries(BOARD_KINDS.map((k) => [k, null]));
    for (const row of this.rows("SELECT kind, generated_ms, by, at_ms, body FROM boards")) {
      if (row.kind in out) out[row.kind] = this.boardView(row);
    }
    return json({ boards: out });
  }

  board(kind) {
    if (!BOARD_KINDS.includes(kind)) return fail(404, `no board ${kind}: the kinds are ${BOARD_KINDS.join(", ")}`);
    const row = this.rows("SELECT kind, generated_ms, by, at_ms, body FROM boards WHERE kind = ?", kind)[0];
    if (!row) return fail(404, `no ${kind} board yet: it appears once \`orgami room board\` publishes one`);
    return json(this.boardView(row));
  }

  // ---- tokens ------------------------------------------------------------

  async createToken(request, who) {
    const body = await readJson(request);
    if (body instanceof Response) return body;
    const label = typeof body.label === "string" && body.label ? cut(body.label, 100) : null;
    const { n } = this.sql.exec("SELECT COUNT(*) AS n FROM tokens WHERE lower(login) = lower(?)", who.login).one();
    if (n >= TOKENS_PER_LOGIN) return fail(409, `${who.login} already has ${TOKENS_PER_LOGIN} tokens: revoke the ones no machine uses`);
    const token = newToken();
    const id = randomId(6);
    const created_at = isoSeconds(Date.now());
    this.sql.exec(
      "INSERT INTO tokens (id, hash, login, label, created_at) VALUES (?, ?, ?, ?, ?)",
      id, await hashToken(token), who.login, label, created_at,
    );
    return json({ id, token, login: who.login, label, created_at });
  }

  listTokens(who) {
    const tokens = this.rows(
      "SELECT id, label, created_at, last_used_ms FROM tokens WHERE lower(login) = lower(?) ORDER BY created_at",
      who.login,
    ).map((t) => ({ id: t.id, label: t.label, created_at: t.created_at, last_used_at: t.last_used_ms ? isoSeconds(t.last_used_ms) : null }));
    return json({ tokens });
  }

  revokeToken(id, who) {
    const row = this.rows("SELECT id FROM tokens WHERE id = ? AND lower(login) = lower(?)", id, who.login)[0];
    if (!row) return fail(404, `no token ${id} for ${who.login}: list them with GET /api/tokens`);
    this.sql.exec("DELETE FROM tokens WHERE id = ?", id);
    return json({ ok: true, id });
  }
}
