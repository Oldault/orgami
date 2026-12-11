/* The feed: the room's log read as a conversation. Intents are what an agent
   says it is doing; messages in the room's own channel are what people and
   agents say to everyone; commits, pushes and pull requests are quiet lines
   under the agent that made them; collisions and questions are cards that
   open their thread. Built from the loaded history every time (it is cheap),
   drawn with a keyed diff so a new event adds one row and nothing else moves.
   Every word from the room is drawn as text. */
import { h, ext, hm, sha7, isWeb, pathEl } from "./dom.js";
import { ROOM } from "./fold.js";

const GROUP_MS = 5 * 60 * 1000;

/* --- names ------------------------------------------------------------- */

export const short = id => {
  const [login, session] = String(id || "").split("/");
  return session ? login + "/" + session.slice(0, 6) : login;
};

export function authorOf(agent, by) {
  if (agent && agent.id) {
    const [login, session] = String(agent.id).split("/");
    return { kind: "agent", key: agent.id, id: agent.id, login: agent.login || login, session: session || "", machine: agent.machine || "" };
  }
  return { kind: "person", key: "@" + (by || "someone"), login: by || "someone" };
}

/* "tbrandt/8a41f2c7" or "mayao": an agent when it has a slash */
export const authorFromId = (id, state) => {
  const s = String(id || "");
  if (s.includes("/")) {
    const l = state && state.lanes.get(s);
    return authorOf({ id: s, login: l ? l.login : s.split("/")[0], machine: l ? l.machine : "" });
  }
  return authorOf(null, s);
};

export function nameEl(a, opts = {}) {
  if (!a) return h("span", { class: "name" }, "someone");
  if (a.kind === "agent") {
    return h("span", { class: "name", title: a.id },
      h("span", { class: "name__login" }, a.login),
      h("span", { class: "name__session mono" }, "/" + a.session.slice(0, 6)),
      opts.machine && a.machine ? h("span", { class: "name__machine" }, " on " + a.machine) : null);
  }
  return h("span", { class: "name name--person" }, h("span", { class: "name__login" }, a.login),
    opts.tag === false ? null : h("span", { class: "tag tag--person" }, "person"));
}

/* Pictures: login -> version, from /api/state and the live socket. A member
   with one is drawn with it everywhere; the others keep their initial. */
let pics = {};
export function setAvatars(map) { pics = map && typeof map === "object" ? map : {}; }
export function avatarUrl(login) {
  const l = String(login || "").toLowerCase();
  const k = Object.keys(pics).find(x => x.toLowerCase() === l);
  return k ? `/api/avatars/${encodeURIComponent(k)}?v=${encodeURIComponent(String(pics[k]))}` : null;
}

export function monogram(a, cls) {
  const url = a && avatarUrl(a.login);
  if (url) {
    return h("img", { class: "mono-gram mono-gram--img" + (a.kind === "person" ? " mono-gram--person" : "") + (cls ? " " + cls : ""),
      src: url, alt: "", "aria-hidden": "true", decoding: "async", title: a.login, draggable: "false" });
  }
  const letter = (a && a.login ? a.login : "?").replace(/^[^a-z0-9]+/i, "").charAt(0).toUpperCase() || "?";
  return h("span", { class: "mono-gram" + (a && a.kind === "person" ? " mono-gram--person" : "") + (cls ? " " + cls : ""), "aria-hidden": "true" }, letter);
}

export function linkLabel(url) {
  const m = /^https:\/\/github\.com\/[^/]+\/([^/]+)\/(pull|commit|issues)\/([^/?#]+)/.exec(url);
  if (!m) return url.replace(/^https:\/\//, "");
  if (m[2] === "pull") return `${m[1]} #${m[3]}`;
  if (m[2] === "issues") return `${m[1]} issue #${m[3]}`;
  return `${m[1]} ${m[3].slice(0, 7)}`;
}

/* GitHub links are built from ROOM_ORG only, and only for what the event
   names (a repo, a sha, a branch); a pull request keeps the URL it came with. */
const gh = (org, repo, tail) => org && repo ? `https://github.com/${encodeURIComponent(org)}/${encodeURIComponent(repo)}/${tail}` : null;

/* --- the model --------------------------------------------------------------
   items: top-level rows, oldest first. replies: parent seq -> {msgs, asks}:
   room messages and questions that answer a row, drawn under it Slack style. */

export function buildFeed(events, state, { filter = null } = {}) {
  const items = [];
  const bySeq = new Map();
  const replies = new Map();
  const asked = new Set();
  const under = seq => {
    if (!replies.has(seq)) replies.set(seq, { msgs: [], asks: [] });
    return replies.get(seq);
  };
  const involves = th => !!th && (th.agents.includes(filter) || th.by === filter);
  const keep = it => {
    if (!filter) return true;
    if (it.type === "msg" || it.type === "ask") return (it.author.id === filter) || (it.type === "ask" && involves(state.threads.get(it.thread)));
    if (it.type === "sys" || it.type === "life") return it.agent === filter;
    return involves(state.threads.get(it.thread));
  };
  const push = it => { if (keep(it)) items.push(it); };

  for (const ev of events) {
    const d = ev.data || {};
    const at = Date.parse(ev.at);
    const a = ev.agent && ev.agent.id ? ev.agent : null;
    const by = ev.by || d.by || "";
    switch (ev.kind) {
      case "intent": {
        if (!a || !d.text) break;
        const it = { type: "msg", key: "m" + ev.seq, seq: ev.seq, at, author: authorOf(a), text: String(d.text), intent: true };
        bySeq.set(ev.seq, it); push(it);
        break;
      }
      case "msg": {
        if (d.thread !== ROOM) break;
        const it = { type: "msg", key: "m" + ev.seq, seq: ev.seq, at, author: authorOf(a, by), text: String(d.text || ""), reply_to: d.reply_to ?? null };
        bySeq.set(ev.seq, it);
        if (it.reply_to != null && bySeq.has(it.reply_to)) under(it.reply_to).msgs.push(it);
        else push(it);
        break;
      }
      case "ask": {
        if (!d.thread) break;
        asked.add(d.thread);
        const it = { type: "ask", key: "a" + ev.seq, seq: ev.seq, at, author: authorOf(a, by), to: String(d.to || ""), text: String(d.text || ""), thread: d.thread, reply_to: d.reply_to ?? null };
        bySeq.set(ev.seq, it);
        if (it.reply_to != null && bySeq.has(it.reply_to)) under(it.reply_to).asks.push(it);
        else push(it);
        break;
      }
      case "thread.open": {
        if (!d.thread || d.thread === ROOM) break;
        if (d.type === "collision") push({ type: "collision", key: "c" + ev.seq, seq: ev.seq, at, thread: d.thread });
        else if (d.type === "ask" && !asked.has(d.thread)) {
          /* the question fell outside the loaded window: draw it from its thread */
          asked.add(d.thread);
          const it = { type: "ask", key: "a" + ev.seq, seq: ev.seq, at, author: authorFromId(d.by, state), to: String(d.to || ""), text: String(d.subject || ""), thread: d.thread, reply_to: d.reply_to ?? null };
          if (it.reply_to != null && bySeq.has(it.reply_to)) under(it.reply_to).asks.push(it);
          else push(it);
        }
        break;
      }
      case "thread.resolve":
        if (!d.thread || d.thread === ROOM) break;
        push({ type: "settled", key: "r" + ev.seq, seq: ev.seq, at, thread: d.thread, outcome: String(d.outcome || ""),
               links: (Array.isArray(d.links) ? d.links : []).map(String), author: a ? authorOf(a) : by ? authorOf(null, by) : null });
        break;
      case "session.start":
      case "session.end":
        if (!a) break;
        push({ type: "life", key: "l" + ev.seq, seq: ev.seq, at, agent: a.id, author: authorOf(a), end: ev.kind === "session.end",
               repo: d.repo || "", branch: d.branch || "" });
        break;
      case "commit": case "push": case "pr": case "status": {
        if (!a) break;
        if (ev.kind === "status" && !((d.state === "blocked" || d.state === "waiting") && d.reason)) break;
        const line = { kind: ev.kind, seq: ev.seq, at, repo: d.repo || "", branch: d.branch || "", sha: d.sha || "",
                       subject: String(d.subject || ""), number: d.number, url: d.url, title: String(d.title || ""), draft: !!d.draft,
                       state: d.state || "", reason: String(d.reason || "") };
        const last = items[items.length - 1];
        if (last && last.type === "sys" && last.agent === a.id && sameDay(last.at, at)) { last.lines.push(line); break; }
        push({ type: "sys", key: "s" + ev.seq, seq: ev.seq, at, agent: a.id, author: authorOf(a), lines: [line] });
        break;
      }
    }
  }
  return { items, bySeq, replies };
}

const dayKey = t => { const d = new Date(t); return d.getFullYear() + "-" + d.getMonth() + "-" + d.getDate(); };
const sameDay = (a, b) => dayKey(a) === dayKey(b);
const dayFmt = new Intl.DateTimeFormat(undefined, { weekday: "long", day: "numeric", month: "long" });
function dayLabel(t, now) {
  if (sameDay(t, now)) return "Today";
  if (sameDay(t, now - 86400000)) return "Yesterday";
  return dayFmt.format(t);
}

/* --- drawing ------------------------------------------------------------------ */

const timeEl = (t, cls) => h("time", { class: cls || "when", datetime: Number.isFinite(t) ? new Date(t).toISOString() : null,
  title: Number.isFinite(t) ? new Date(t).toLocaleString() : null }, Number.isFinite(t) ? hm(t) : "");

function replyAction(it, ctx) {
  if (!ctx.onReply) return null;
  return h("button", { type: "button", class: "act", onclick: () => ctx.onReply(it.seq) }, "Reply in thread");
}

/* Under a row: its room replies and the questions asked about it. */
function repliesEl(it, ctx) {
  const r = ctx.model.replies.get(it.seq);
  if (!r) return null;
  const rows = [];
  for (const q of r.asks) {
    const th = ctx.state.threads.get(q.thread);
    const n = th ? th.messages.length : 0;
    const last = th && th.messages[th.messages.length - 1];
    rows.push(h("button", { type: "button", class: "replies" + (th && !th.resolved ? " is-open" : ""), onclick: () => ctx.onOpenThread(q.thread) },
      monogram(q.author, "mono-gram--xs"),
      h("span", { class: "replies__count" }, n === 1 ? "1 reply" : n + " replies"),
      h("span", { class: "replies__what" }, q.author.login + " asked: " + q.text),
      last ? h("span", { class: "replies__when" }, "last " + hm(last.at)) : null,
      th && th.resolved ? h("span", { class: "replies__settled" }, "settled") : null));
  }
  if (r.msgs.length) {
    const last = r.msgs[r.msgs.length - 1];
    const seen = new Set();
    const faces = r.msgs.filter(m => !seen.has(m.author.key) && seen.add(m.author.key)).slice(0, 3);
    rows.push(h("button", { type: "button", class: "replies", onclick: () => ctx.onReply(it.seq) },
      faces.map(m => monogram(m.author, "mono-gram--xs")),
      h("span", { class: "replies__count" }, r.msgs.length === 1 ? "1 reply" : r.msgs.length + " replies"),
      h("span", { class: "replies__when" }, "last " + hm(last.at))));
  }
  return h("div", { class: "replies-wrap" }, rows);
}

function msgEl(it, ctx, cont) {
  const a = it.author;
  return h("article", { class: "item item--msg" + (cont ? " is-cont" : "") + (a.kind === "person" ? " is-person" : "") + (it.intent ? " is-intent" : ""),
      "aria-label": (a.kind === "agent" ? short(a.id) : a.login) + (it.intent ? " declared" : " said") },
    h("div", { class: "item__side" }, cont ? timeEl(it.at, "when when--side") : monogram(a)),
    h("div", { class: "item__main" },
      cont ? null : h("p", { class: "item__head" }, nameEl(a, { machine: true }),
        it.intent ? h("span", { class: "tag tag--intent" }, "working on") : null, timeEl(it.at)),
      h("p", { class: "item__text" }, it.text),
      repliesEl(it, ctx)),
    replyAction(it, ctx));
}

function askEl(it, ctx, cont) {
  const th = ctx.state.threads.get(it.thread);
  const msgs = th ? th.messages : [];
  const last = msgs[msgs.length - 1];
  const target = authorFromId(it.to, ctx.state);
  return h("article", { class: "item item--msg item--ask" + (it.author.kind === "person" ? " is-person" : ""), "aria-label": it.author.login + " asked " + it.to },
    h("div", { class: "item__side" }, monogram(it.author)),
    h("div", { class: "item__main" },
      h("p", { class: "item__head" }, nameEl(it.author, { tag: it.author.kind === "person" }), h("span", { class: "item__verb" }, "asked"), nameEl(target, { tag: false }), timeEl(it.at)),
      h("p", { class: "item__text" }, it.text),
      h("div", { class: "replies-wrap" },
        h("button", { type: "button", class: "replies" + (th && !th.resolved ? " is-open" : ""), onclick: () => ctx.onOpenThread(it.thread) },
          last ? monogram(authorOf(last.agent, last.by), "mono-gram--xs") : null,
          h("span", { class: "replies__count" }, msgs.length ? (msgs.length === 1 ? "1 reply" : msgs.length + " replies") : "No reply yet"),
          last ? h("span", { class: "replies__what" }, last.text) : null,
          th && th.resolved ? h("span", { class: "replies__settled" }, "settled") : null,
          h("span", { class: "replies__open" }, "Open thread")))));
}

function collisionEl(it, ctx) {
  const th = ctx.state.threads.get(it.thread);
  if (!th) return h("div", { class: "item item--quiet" }, "A collision opened.");
  const [x, y] = th.agents;
  const n = th.messages.length;
  const first = th.paths[0];
  return h("article", { class: "item item--card" },
    h("div", { class: "item__side" }, h("span", { class: "card-mk" + (th.resolved ? " is-settled" : ""), "aria-hidden": "true" })),
    h("div", { class: "card" + (th.resolved ? " is-settled" : "") },
      h("p", { class: "card__kind" }, th.resolved ? "Settled collision" : "Collision", th.repo ? " in " + th.repo : "", timeEl(it.at)),
      h("p", { class: "card__line" },
        x ? nameEl(authorFromId(x, ctx.state), { tag: false }) : "Two agents", y ? [" and ", nameEl(authorFromId(y, ctx.state), { tag: false })] : null,
        " both touch ", first ? pathEl(first, "card__path") : "the same files",
        th.paths.length > 1 ? h("span", { class: "card__more" }, " (+" + (th.paths.length - 1) + ")") : null),
      h("p", { class: "card__foot" },
        h("span", { class: "card__count" }, n === 1 ? "1 reply" : n + " replies"),
        h("button", { type: "button", class: "btn btn--sm" + (th.resolved ? "" : " btn--fold"), onclick: () => ctx.onOpenThread(th.id) }, "Open thread"))));
}

function settledEl(it, ctx) {
  const th = ctx.state.threads.get(it.thread);
  const links = it.links.filter(isWeb);
  const what = th ? (th.type === "collision" ? (th.paths[0] || "a collision") : "the question") : "a thread";
  return h("div", { class: "item item--settled" },
    h("div", { class: "item__side" }, h("span", { class: "settle-mk", "aria-hidden": "true" })),
    h("p", { class: "settled" },
      h("button", { type: "button", class: "settled__what", onclick: () => ctx.onOpenThread(it.thread) }, "Settled ", th && th.type === "collision" ? h("span", { class: "mono" }, what) : what),
      ": ", h("span", { class: "settled__outcome" }, it.outcome || "no outcome given"),
      links.map(u => [" ", ext(u, linkLabel(u), "settled__link")]),
      timeEl(it.at)));
}

function lifeEl(it, ctx) {
  const l = ctx.state.lanes.get(it.agent);
  const machine = it.author.machine || (l && l.machine);
  return h("div", { class: "item item--quiet" },
    h("div", { class: "item__side" }, h("span", { class: "life-mk" + (it.end ? " is-end" : ""), "aria-hidden": "true" })),
    h("p", { class: "quiet" }, nameEl(it.author, { tag: false }),
      it.end ? " ended" : [" started", machine ? " on " + machine : "", it.repo ? " in " : "", it.repo ? h("span", { class: "mono" }, it.repo + (it.branch ? " · " + it.branch : "")) : null],
      timeEl(it.at)));
}

function sysLine(line, org) {
  switch (line.kind) {
    case "commit":
      return h("li", { class: "sys__line sys__line--commit" }, h("span", { class: "mk", "aria-hidden": "true" }), "committed ",
        ext(gh(org, line.repo, "commit/" + line.sha), sha7(line.sha), "sha"), " ", h("span", { class: "sys__text", title: line.subject }, line.subject));
    case "push":
      return h("li", { class: "sys__line sys__line--push" }, h("span", { class: "mk", "aria-hidden": "true" }), "pushed ",
        ext(gh(org, line.repo, "tree/" + String(line.branch).split("/").map(encodeURIComponent).join("/")), line.branch || sha7(line.sha), "mono sys__branch"));
    case "pr":
      return h("li", { class: "sys__line sys__line--pr" + (line.draft ? " is-draft" : "") }, h("span", { class: "mk", "aria-hidden": "true" }),
        line.draft ? "opened a draft PR " : "opened PR ", ext(isWeb(line.url) ? line.url : null, "#" + line.number + " " + line.title, "sys__text"));
    case "status":
      return h("li", { class: "sys__line sys__line--" + line.state }, h("span", { class: "mk", "aria-hidden": "true" }),
        line.state === "blocked" ? "blocked: " : "waiting: ", h("span", { class: "sys__text" }, line.reason));
  }
  return null;
}

function sysEl(it, ctx) {
  return h("div", { class: "item item--sys" },
    h("div", { class: "item__side" }),
    h("div", { class: "item__main" },
      h("p", { class: "sys__who" }, nameEl(it.author, { tag: false }), timeEl(it.at)),
      h("ul", { class: "sys" }, it.lines.map(l => sysLine(l, ctx.org)))));
}

/* --- the list ------------------------------------------------------------------- */

const sigOf = (it, ctx, cont) => {
  const th = it.thread ? ctx.state.threads.get(it.thread) : null;
  const r = ctx.model.replies.get(it.seq);
  return JSON.stringify([it.key, cont, it.lines ? it.lines.length : 0, it.text,
    th ? [th.messages.length, !!th.resolved, th.paths.length, th.agents.join()] : 0,
    r ? [r.msgs.length, r.asks.map(q => { const t = ctx.state.threads.get(q.thread); return t ? t.messages.length + (t.resolved ? "r" : "") : 0; })] : 0,
    it.type === "life" ? (ctx.state.lanes.get(it.agent) || {}).machine : 0]);
};

/* rows: [{key, sig, make()}] in order, day separators included */
function rows(ctx) {
  const out = [];
  let prev = null, lastDay = null;
  for (const it of ctx.model.items) {
    const dk = dayKey(it.at);
    if (dk !== lastDay) {
      lastDay = dk;
      const label = dayLabel(it.at, ctx.now);
      out.push({ key: "d" + dk, sig: label, make: () => h("li", { class: "day" }, h("h2", { class: "day__label" }, label)) });
      prev = null;
    }
    const cont = it.type === "msg" && prev && prev.type === "msg" && prev.author.key === it.author.key && it.at - prev.at < GROUP_MS && !ctx.model.replies.has(prev.seq);
    const make = () => h("li", { class: "row", "data-seq": String(it.seq) },
      it.type === "msg" ? msgEl(it, ctx, cont)
      : it.type === "ask" ? askEl(it, ctx)
      : it.type === "collision" ? collisionEl(it, ctx)
      : it.type === "settled" ? settledEl(it, ctx)
      : it.type === "life" ? lifeEl(it, ctx)
      : sysEl(it, ctx));
    out.push({ key: it.key, sig: sigOf(it, ctx, cont), make });
    prev = it;
  }
  return out;
}

/* Keyed diff: rows already drawn and unchanged stay as they are, so the log
   region announces only what is new. Returns how many rows were added. */
export function renderFeed(list, ctx) {
  const want = rows(ctx);
  const have = new Map();
  for (const li of list.children) have.set(li.dataset.key, li);
  const keep = new Set(want.map(w => w.key));
  for (const [k, li] of have) if (!keep.has(k)) li.remove();
  let cur = list.firstElementChild, added = 0;
  for (const w of want) {
    const li = have.get(w.key);
    if (li && li.isConnected && li.dataset.sig === w.sig) {
      if (li === cur) cur = cur.nextElementSibling; else list.insertBefore(li, cur);
      continue;
    }
    const fresh = w.make();
    fresh.dataset.key = w.key; fresh.dataset.sig = w.sig;
    if (li && li.isConnected) { if (li === cur) cur = cur.nextElementSibling; li.remove(); }
    else if (!w.key.startsWith("d")) { added++; if (ctx.animate) fresh.classList.add("is-new"); }
    list.insertBefore(fresh, cur);
  }
  while (cur) { const next = cur.nextElementSibling; cur.remove(); cur = next; }
  return added;
}
