/* The fold: events in, lanes and threads out. A lane is the fold of one
   agent's events (docs/room.md, "Events"); a thread is the fold of its
   ask, thread.* and msg events. The room's own channel (thread "room") is
   not a thread: it never opens or resolves, and its messages live in the
   feed only. Pure apart from mutating the state it is handed. */
import { ms } from "./dom.js";

export const ROOM = "room";                      // the reserved id of the room's main channel
export const LIVE_FOR = 6 * 3600 * 1000;         // a lane is live until session.end or 6 h without an event
export const ENDED_SHOWN_FOR = 24 * 3600 * 1000; // ended lanes stay in the list this long

export function emptyState() {
  return { seq: 0, clock: null, lanes: new Map(), threads: new Map() };
}

function lane(state, agent, t, seq) {
  let l = state.lanes.get(agent.id);
  if (!l) {
    const [login, session] = String(agent.id).split("/");
    l = {
      id: agent.id, login: agent.login || login, session: session || "", machine: agent.machine || "",
      repo: "", branch: "", cwd: "", title: "", intent: "", state: "", reason: "",
      paths: [], commits: [], pushes: [], prs: [],
      started: t, last: t, ended: null, firstSeq: seq, rev: 0,
    };
    state.lanes.set(agent.id, l);
  }
  if (agent.machine) l.machine = agent.machine;
  if (agent.login) l.login = agent.login;
  return l;
}

function thread(state, id, t, seq) {
  let th = state.threads.get(id);
  if (!th) {
    th = { id, type: "", subject: "", repo: "", paths: [], agents: [], opened: t, openSeq: seq,
           to: "", by: "", reply_to: null, askSeq: null, messages: [], resolved: null, rev: 0 };
    state.threads.set(id, th);
  }
  return th;
}

const arr = v => Array.isArray(v) ? v : [];

export function apply(state, ev) {
  if (!ev || typeof ev !== "object") return state;
  const t = ms(ev.at) ?? state.clock;
  const d = ev.data || {};
  if (typeof ev.seq === "number") state.seq = Math.max(state.seq, ev.seq);
  if (t != null) state.clock = state.clock == null ? t : Math.max(state.clock, t);
  const a = ev.agent && ev.agent.id ? ev.agent : null;
  /* a person's event has agent null and `by` (older logs put it in data) */
  const by = String(ev.by || d.by || "");
  const l = a ? lane(state, a, t, ev.seq) : null;
  if (l) { l.last = t ?? l.last; l.rev++; }
  if (l && d.repo && ev.kind !== "pr") l.repo = d.repo;
  if (l && d.branch) l.branch = d.branch;

  switch (ev.kind) {
    case "session.start":
      l && Object.assign(l, { cwd: d.cwd || l.cwd, title: d.title || l.title, started: t, ended: null });
      break;
    case "intent":
      if (l) l.intent = String(d.text || "");
      break;
    case "files":
      if (l) l.paths = arr(d.paths).map(String);
      break;
    case "commit":
      if (l && d.sha && !l.commits.some(c => c.sha === d.sha)) {
        l.commits.push({ sha: d.sha, subject: String(d.subject || ""), repo: d.repo || l.repo, branch: d.branch || l.branch,
                         paths: arr(d.paths), at: t, seq: ev.seq, pushed: false });
      }
      break;
    case "push":
      if (l) {
        for (const c of l.commits) if (c.branch === (d.branch || l.branch)) c.pushed = true;
        l.pushes.push({ sha: d.sha, repo: d.repo || l.repo, branch: d.branch || l.branch, at: t, seq: ev.seq });
      }
      break;
    case "pr":
      if (l) {
        const i = l.prs.findIndex(p => p.number === d.number && (p.repo || "") === (d.repo || l.repo || ""));
        const p = { number: d.number, url: d.url, title: String(d.title || ""), draft: !!d.draft, repo: d.repo || l.repo, at: t, seq: ev.seq };
        if (i >= 0) l.prs[i] = p; else l.prs.push(p);
      }
      break;
    case "status":
      if (l) { l.state = String(d.state || ""); l.reason = String(d.reason || ""); }
      break;
    case "session.end":
      if (l) l.ended = t;
      break;
    case "msg": {
      if (!d.thread || d.thread === ROOM) break;
      const th = thread(state, d.thread, t, ev.seq);
      if (!th.messages.some(m => m.seq === ev.seq && ev.seq != null)) {
        th.messages.push({ seq: ev.seq, at: t, agent: a, by: by || (a ? a.login : ""), text: String(d.text || ""), reply_to: d.reply_to ?? null });
        th.rev++;
      }
      break;
    }
    case "ask": {
      /* the question itself: the thread.open that follows carries the rest */
      if (!d.thread || d.thread === ROOM) break;
      const th = thread(state, d.thread, t, ev.seq);
      Object.assign(th, { type: th.type || "ask", subject: th.subject || String(d.text || ""), to: String(d.to || th.to || ""),
                          by: a ? a.id : by, askSeq: ev.seq, reply_to: d.reply_to ?? th.reply_to });
      th.rev++;
      break;
    }
    case "thread.open": {
      if (!d.thread || d.thread === ROOM) break;
      const th = thread(state, d.thread, t, ev.seq);
      Object.assign(th, { type: d.type || th.type, subject: String(d.subject || th.subject), repo: d.repo || th.repo,
                          paths: arr(d.paths).length ? arr(d.paths).map(String) : th.paths,
                          agents: arr(d.agents).length ? arr(d.agents) : th.agents, opened: t, openSeq: ev.seq, resolved: null,
                          to: String(d.to || th.to || ""), by: String(d.by || th.by || ""), reply_to: d.reply_to ?? th.reply_to });
      th.rev++;
      break;
    }
    case "thread.update": {
      if (!d.thread) break;
      const th = thread(state, d.thread, t, ev.seq);
      th.paths = arr(d.paths).map(String);
      th.rev++;
      break;
    }
    case "thread.resolve": {
      if (!d.thread) break;
      const th = thread(state, d.thread, t, ev.seq);
      th.resolved = { outcome: String(d.outcome || ""), links: arr(d.links).map(String),
                      by: a ? a.id : by, person: !a && !!by, at: t, seq: ev.seq };
      th.rev++;
      break;
    }
  }
  return state;
}

export function foldAll(events, upto = events.length) {
  const s = emptyState();
  for (let i = 0; i < upto; i++) apply(s, events[i]);
  return s;
}

/* --- the snapshot --------------------------------------------------------
   docs/room.md gives `GET /api/state` as {seq, lanes: [...], threads: [...]}
   without the inner shapes. This reads the likely ones and ignores the rest:
   a lane as either the fold itself or {agent, …}, a thread as {id | thread, …}. */
const pick = (...v) => v.find(x => x != null && x !== "");
const when = v => v == null ? null : typeof v === "number" ? v : ms(v);

export function fromSnapshot(snap) {
  const s = emptyState();
  if (!snap || typeof snap !== "object") return s;
  s.seq = Number(snap.seq) || 0;
  for (const raw of arr(snap.lanes)) {
    const ag = raw.agent || {};
    const id = pick(raw.id, ag.id);
    if (!id) continue;
    const st = raw.status && typeof raw.status === "object" ? raw.status : { state: raw.status ?? raw.state, reason: raw.reason };
    const intent = raw.intent && typeof raw.intent === "object" ? raw.intent.text : raw.intent;
    const files = raw.files && typeof raw.files === "object" && !Array.isArray(raw.files) ? raw.files.paths : raw.files;
    const start = raw.start && typeof raw.start === "object" ? raw.start : {};
    const l = lane(s, { id, login: pick(raw.login, ag.login), machine: pick(raw.machine, ag.machine) }, null, null);
    Object.assign(l, {
      repo: pick(raw.repo, start.repo, "") , branch: pick(raw.branch, start.branch, ""), cwd: pick(raw.cwd, start.cwd, ""),
      title: pick(raw.title, start.title, ""), intent: String(intent || ""),
      state: String(st.state || ""), reason: String(st.reason || ""),
      paths: arr(pick(raw.paths, files)).map(String),
      commits: arr(raw.commits).map(c => ({ sha: c.sha, subject: String(c.subject || ""), repo: c.repo || raw.repo, branch: c.branch || raw.branch,
                                             paths: arr(c.paths), at: when(c.at), seq: c.seq, pushed: !!c.pushed })),
      pushes: arr(raw.pushes).map(p => ({ sha: p.sha, repo: p.repo || raw.repo, branch: p.branch || raw.branch, at: when(p.at), seq: p.seq })),
      prs: arr(raw.prs).map(p => ({ number: p.number, url: p.url, title: String(p.title || ""), draft: !!p.draft, repo: p.repo || raw.repo, at: when(p.at), seq: p.seq })),
      started: when(pick(raw.started, raw.started_at, start.at)),
      last: when(pick(raw.last, raw.last_at, raw.updated_at, raw.at)),
      ended: when(pick(raw.ended, raw.ended_at)) ?? (raw.live === false ? when(pick(raw.last, raw.last_at, raw.at)) : null),
    });
    for (const c of l.commits) if (l.pushes.some(p => p.sha === c.sha || p.branch === c.branch && p.seq > (c.seq || 0))) c.pushed = true;
  }
  for (const raw of arr(snap.threads)) {
    const id = pick(raw.id, raw.thread);
    if (!id || id === ROOM) continue;
    const th = thread(s, id, when(pick(raw.opened, raw.opened_at, raw.at)), pick(raw.opened_seq, raw.seq) ?? null);
    const res = raw.resolved && typeof raw.resolved === "object" ? raw.resolved
      : (raw.outcome || raw.status === "resolved" || raw.state === "resolved" || raw.resolved === true)
        ? { outcome: raw.outcome, links: raw.links, by: raw.resolved_by, at: raw.resolved_at, seq: raw.resolved_seq } : null;
    const resBy = res && res.by ? String(res.by) : "";
    Object.assign(th, {
      type: raw.type || "", subject: String(raw.subject || ""), repo: raw.repo || "",
      paths: arr(raw.paths).map(String), agents: arr(raw.agents),
      to: String(raw.to || ""), by: String(raw.by || ""), reply_to: raw.reply_to ?? null,
      resolved: res ? { outcome: String(res.outcome || ""), links: arr(res.links).map(String), by: resBy, person: !!resBy && !resBy.includes("/"), at: when(res.at), seq: res.seq ?? null } : null,
    });
    for (const m of arr(raw.messages)) apply(s, m.kind ? m : { kind: "msg", seq: m.seq, at: m.at, agent: m.agent, data: { ...m.data, thread: id } });
  }
  for (const l of s.lanes.values()) if (l.last != null) s.clock = Math.max(s.clock ?? 0, l.last);
  return s;
}

/* Messages the snapshot did not carry, from the history the page loaded. */
export function attachMessages(state, events) {
  for (const ev of events) {
    if (ev.kind !== "msg" || !ev.data || !ev.data.thread) continue;
    if (ev.seq > state.seq) continue;
    const th = state.threads.get(ev.data.thread);
    if (!th || th.messages.some(m => m.seq === ev.seq)) continue;
    const before = state.seq;
    apply(state, ev);
    state.seq = before;
    th.messages.sort((x, y) => (x.seq ?? 0) - (y.seq ?? 0));
  }
  return state;
}

/* --- what the page draws ------------------------------------------------ */

export const isLive = (l, now) => l.ended == null && (l.last == null || now == null || now - l.last < LIVE_FOR);

/* Threads someone still has to settle: open collisions and open questions. */
export function openThreads(state) {
  return [...state.threads.values()].filter(th => (th.type === "collision" || th.type === "ask") && !th.resolved);
}

/* A lane that never named a repository and has nothing to show, as a lone
   session.end opened in a room written before the server stopped opening
   lanes for one (lanes.js, opensLane), or a live session.end the page folds
   itself. */
export const isHollow = l => !l.repo && !l.intent && !l.reason && !l.paths.length
  && !l.commits.length && !l.pushes.length && !l.prs.length;

/* Live lanes, then lanes that ended in the last 24 hours and have something
   to show; older ones are left out. */
export function lanesNow(state, now) {
  const live = [], ended = [];
  for (const l of state.lanes.values()) {
    if (isLive(l, now)) live.push(l);
    else if ((l.ended ?? l.last ?? 0) > (now ?? 0) - ENDED_SHOWN_FOR && !isHollow(l)) ended.push(l);
  }
  live.sort((a, b) => a.login.localeCompare(b.login) || ((a.firstSeq ?? 0) - (b.firstSeq ?? 0)) || a.id.localeCompare(b.id));
  ended.sort((a, b) => (b.ended ?? b.last ?? 0) - (a.ended ?? a.last ?? 0));
  return { live, ended };
}

export function threadList(state) {
  return [...state.threads.values()]
    .filter(th => th.id !== ROOM && (th.type || th.messages.length))
    .sort((a, b) => (!!a.resolved - !!b.resolved) || ((b.opened ?? 0) - (a.opened ?? 0)));
}
