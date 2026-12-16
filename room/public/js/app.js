/* The floor of an orgami room, as a conversation: who is here on the left,
   the room's log as a feed in the middle, a thread on the right when one is
   open, and a box to write to the room or ask an agent.
   `?demo=1` runs the same page on demo/events.json with no server: the log
   plays into the feed (`&speed=4` faster), `&at=<n>` shows the first n events
   at once, `&theme=light|dark`. */
import { h, $, ms } from "./dom.js";
import { emptyState, apply, fromSnapshot, attachMessages, isLive, openThreads, lanesNow, ROOM } from "./fold.js";
import { buildFeed, renderFeed, short, setAvatars, monogram } from "./feed.js";
import { renderHere, refreshAges } from "./here.js";
import { createPane } from "./thread.js";
import { createComposer } from "./composer.js";
import { api, history as loadHistory, connectLive, ApiError } from "./live.js";
import { createConnect } from "./connect.js";
import { createBoard } from "./board.js";

const params = new URLSearchParams(location.search);
const DEMO = params.get("demo") === "1";
const WINDOW = 2000;   // events loaded behind the snapshot

/* --- theme ----------------------------------------------------------------- */
const THEME_KEY = "orgami-room-theme";
function setTheme(t) {
  if (t === "light" || t === "dark") document.documentElement.dataset.theme = t;
  else delete document.documentElement.dataset.theme;
}
setTheme(params.get("theme") || localStorage.getItem(THEME_KEY));
const darkNow = () => document.documentElement.dataset.theme
  ? document.documentElement.dataset.theme === "dark"
  : matchMedia("(prefers-color-scheme: dark)").matches;

/* --- page parts ------------------------------------------------------------ */
const el = {
  app: $("#app"), signin: $("#signin"), room: $("#room"), roomName: $("#room-name"), conn: $("#conn"), counts: $("#counts"), who: $("#who"),
  connectBtn: $("#connect-open"), themeBtn: $("#theme"), signout: $("#signout"), announce: $("#announce"), dialog: $("#connect"),
  here: $("#here"), hereToggle: $("#here-toggle"), filter: $("#filter"),
  scroll: $("#feed-scroll"), list: $("#feed-list"), log: $("#feed-log"), empty: $("#feed-empty"), pill: $("#new-pill"),
  composer: $("#composer"), composerOff: $("#composer-off"), pane: $("#pane"),
};

/* The other tabs: published boards beside the live floor. Coming back to the
   floor lands at the bottom of the feed, where the newest line is. */
const board = createBoard({ nav: $("#tabs"), view: $("#board"), feed: $(".feed"), onFloor: () => { toBottom = true; render(); } });

let history = [];          // the log, oldest first, by seq
const seqs = new Set();
let state = emptyState();
let snapshotSeen = false;
let org = null, me = null;
let conn = { state: "connecting" };
let filter = null;         // agent id the feed is narrowed to
let sel = null;            // {kind: "thread", id} | {kind: "reply", seq}
let opener = null;         // what had focus when the pane opened
let model = buildFeed([], state);
let unseen = 0;            // rows added while the reader was scrolled up
let loading = false;       // a bulk redraw: the log region should not read it all out
let toBottom = false;      // the reader just wrote: follow it down

const now = () => Date.now();

/* --- pictures ----------------------------------------------------------------
   A member's picture replaces their initial everywhere. When one changes, the
   feed is drawn again from scratch, quietly, so every row picks it up. */
let picsKey = "{}";
function takeAvatars(map) {
  const key = JSON.stringify(map || {});
  if (key === picsKey) return;
  picsKey = key;
  setAvatars(map);
  el.list.replaceChildren();
  loading = true;
  drawWho();
  render();
}

/* Cut to a centred square of 512 px, drawn with high-quality smoothing and
   kept as WebP at .92 (JPEG where the browser cannot write WebP): sharp at
   three times the largest size the floor draws it, and under the room's
   256 KB. */
const PIC = 512;
async function squarePicture(file) {
  const bmp = await createImageBitmap(file);
  const side = Math.min(bmp.width, bmp.height);
  const canvas = document.createElement("canvas");
  canvas.width = canvas.height = Math.min(PIC, side);
  const g = canvas.getContext("2d");
  g.imageSmoothingEnabled = true; g.imageSmoothingQuality = "high";
  g.drawImage(bmp, (bmp.width - side) / 2, (bmp.height - side) / 2, side, side, 0, 0, canvas.width, canvas.height);
  bmp.close();
  const blob = type => new Promise(r => canvas.toBlob(r, type, 0.92));
  let out = await blob("image/webp");
  if (!out || out.type !== "image/webp") out = await blob("image/jpeg");
  return out;
}

async function uploadPicture(file) {
  if (!file || !me) return;
  try {
    const pic = await squarePicture(file);
    const res = await fetch("/api/avatars/" + encodeURIComponent(me), { method: "PUT", credentials: "same-origin", headers: { "content-type": pic.type }, body: pic });
    const data = await res.json().catch(() => null);
    if (!res.ok) throw new Error(data && data.error ? data.error : "the room answered " + res.status);
    takeAvatars(data.avatars);
    say("Your picture is set.");
  } catch (x) {
    say("The picture was not set: " + (x.message || "it could not be read"));
  }
}

function drawWho() {
  if (!me) return;
  if (DEMO) { el.who.replaceChildren(h("span", { class: "who__login" }, me), h("span", { class: "who__note" }, " in the demo")); return; }
  const input = h("input", { type: "file", accept: "image/png,image/jpeg,image/webp", class: "sr-only", tabindex: "-1",
    onchange: e => { const f = e.target.files && e.target.files[0]; e.target.value = ""; uploadPicture(f); } });
  el.who.replaceChildren(h("button", { type: "button", class: "who__pic", title: "Change your picture", onclick: () => input.click() },
    monogram({ kind: "person", login: me }, "mono-gram--s"), h("span", { class: "who__login" }, me), h("span", { class: "sr-only" }, ", change your picture")), input);
}

/* --- drawing ----------------------------------------------------------------- */
let queued = false;
function render() {
  if (queued) return;
  queued = true;
  requestAnimationFrame(() => { queued = false; draw(); });
}

function atBottom() { const s = el.scroll; return s.scrollHeight - s.scrollTop - s.clientHeight < 48; }

function draw() {
  const t = now();
  if (filter && !state.lanes.has(filter)) filter = null;
  model = buildFeed(history, state, { filter });
  const ctx = { model, state, org, now: t, animate: !loading && el.list.childElementCount > 0, onReply: openReply, onOpenThread: id => openThread(id) };

  const stick = toBottom || atBottom();
  toBottom = false;
  if (loading) el.log.setAttribute("aria-busy", "true");
  const added = renderFeed(el.list, ctx);
  if (loading) { el.log.removeAttribute("aria-busy"); loading = false; }
  drawEmpty();
  if (stick) { el.scroll.scrollTop = el.scroll.scrollHeight; unseen = 0; }
  else if (added) unseen += added;
  drawPill();

  renderHere(el.here, el.hereToggle, { state, now: t, filter, onFilter: setFilter });
  drawFilter();
  pane.render({ state, model, sel, canWrite: DEMO || !!me, writeNote: "Sign in to write in this thread." });
  el.room.classList.toggle("has-pane", !!sel);
  drawCounts(t);
  drawConn();
  const canWrite = DEMO || !!me;
  el.composer.hidden = !canWrite;
  el.composerOff.hidden = canWrite;
}

function drawEmpty() {
  const none = model.items.length === 0;
  el.empty.hidden = !none;
  if (!none) return;
  if (filter) {
    el.empty.replaceChildren(h("p", { class: "feed__empty-line" }, "Nothing from this agent in the loaded history."));
    return;
  }
  const line = DEMO ? "The demo is starting."
    : !snapshotSeen ? (conn.state === "retrying" ? "The room is not answering. Trying again." : "Reaching the room.")
    : "Nobody has said anything yet. Start Claude Code in a repository of the team, or write here.";
  el.empty.replaceChildren(...[h("p", { class: "feed__empty-line" }, line),
    !DEMO && snapshotSeen ? h("button", { type: "button", class: "btn btn--fold", onclick: () => connect.open() }, "Connect a machine") : null].filter(Boolean));
}

function drawPill() {
  el.pill.hidden = unseen === 0;
  el.pill.textContent = unseen === 1 ? "1 new" : unseen + " new";
}

function drawFilter() {
  if (!filter) { el.filter.hidden = true; return; }
  el.filter.hidden = false;
  el.filter.replaceChildren("Showing only ", h("span", { class: "mono" }, short(filter)), " · ",
    h("button", { type: "button", class: "link", onclick: () => setFilter(null) }, "show everyone"));
}

function drawCounts(t) {
  const live = [...state.lanes.values()].filter(l => isLive(l, t)).length;
  const open = openThreads(state).length;
  el.counts.replaceChildren(
    h("span", {}, live === 1 ? "1 agent live" : live + " agents live"),
    h("span", { class: open ? "counts__open" : "" }, open === 1 ? "1 open thread" : open ? open + " open threads" : "no open thread"));
}

function drawConn() {
  let word, key;
  if (DEMO) { word = "demo"; key = "demo"; }
  else if (conn.state === "live") { word = "live"; key = "live"; }
  else if (conn.state === "retrying") { word = "reconnecting"; key = "retry"; }
  else if (conn.state === "signed-out") { word = "signed out"; key = "retry"; }
  else { word = "connecting"; key = "retry"; }
  el.conn.className = "conn conn--" + key;
  el.conn.replaceChildren(h("span", { class: "mk", "aria-hidden": "true" }), word);
}

function say(text) {
  el.announce.textContent = "";
  requestAnimationFrame(() => { el.announce.textContent = text; });
}

/* --- selection ---------------------------------------------------------------- */
function setFilter(id) {
  board.show("floor");
  filter = id;
  loading = true;
  el.list.replaceChildren();
  unseen = 0;
  draw();
  el.scroll.scrollTop = el.scroll.scrollHeight;
  closeHereOnPhone();
}

function openPane(next) {
  if (!sel) opener = document.activeElement;
  sel = next;
  draw();
  pane.focusTitle();
}
function openThread(id) { openPane({ kind: "thread", id }); }
function openReply(seq) {
  const p = model.bySeq.get(seq);
  if (p && p.type === "ask") return openThread(p.thread);
  openPane({ kind: "reply", seq });
  pane.focusText();
}
function closePane() {
  if (!sel) return;
  sel = null;
  draw();
  if (opener && opener.isConnected) opener.focus({ preventScroll: true });
  opener = null;
}

const phone = () => matchMedia("(max-width: 959px)").matches;
function closeHereOnPhone() {
  if (!phone()) return;
  el.hereToggle.setAttribute("aria-expanded", "false");
  el.room.classList.remove("here-open");
}
el.hereToggle.addEventListener("click", () => {
  const open = el.hereToggle.getAttribute("aria-expanded") !== "true";
  el.hereToggle.setAttribute("aria-expanded", String(open));
  el.room.classList.toggle("here-open", open);
});

/* --- writing -------------------------------------------------------------------- */
const pane = createPane(el.pane, {
  onClose: closePane,
  onOpenThread: id => openThread(id),
  onSend: (thread, text, reply_to) => post("msg", { thread, text, ...(reply_to != null ? { reply_to } : {}) }),
  onAsk: (to, text, reply_to) => post("ask", { to, text, ...(reply_to != null ? { reply_to } : {}) }),
  onResolve: (thread, outcome) => post("thread.resolve", { thread, outcome }),
});

const composer = createComposer(el.composer, {
  targets() {
    const t = now();
    const { live } = lanesNow(state, t);
    const out = live.map(l => ({ id: l.id, kind: "agent", label: l.login, note: [l.machine, l.intent].filter(Boolean).join(" · ") }));
    const logins = new Map();
    for (const l of live) logins.set(l.login, (logins.get(l.login) || 0) + 1);
    for (const [login, n] of logins) out.push({ id: login, kind: "person", label: login, note: n === 1 ? "their live agent" : "their " + n + " live agents" });
    return out;
  },
  onSend(p) {
    toBottom = true;
    if (p.kind === "ask") return post("ask", { to: p.to, text: p.text });
    return post("msg", { thread: ROOM, text: p.text });
  },
});

async function post(kind, data) {
  if (DEMO) return demoPost(kind, data);
  const res = await api("POST", "/api/events", { kind, data });
  /* the event comes back on the socket too; taking the reply now draws it at once */
  if (res && res.seq === state.seq + 1) take(res);
  return res;
}

/* --- incoming events ------------------------------------------------------------ */
function addToHistory(list) {
  let added = false;
  for (const ev of list) {
    if (!ev || typeof ev.seq !== "number" || seqs.has(ev.seq)) continue;
    seqs.add(ev.seq);
    history.push(ev);
    added = true;
  }
  if (added) history.sort((a, b) => a.seq - b.seq);
  return added;
}

/* One event, live: fold it, keep it, draw. */
function take(ev) {
  if (!ev || typeof ev.seq !== "number" || seqs.has(ev.seq)) return;
  if (ev.seq > state.seq) apply(state, ev);
  else { addToHistory([ev]); rebuildFromHistory(); render(); return; }
  addToHistory([ev]);
  announceFor(ev);
  render();
}

function rebuildFromHistory() {
  /* an event older than the fold arrived (the history load): fold its messages in */
  attachMessages(state, history);
}

function announceFor(ev) {
  const d = ev.data || {};
  if (ev.kind === "thread.open" && d.type === "collision") say("Collision: " + (d.subject || "two agents share a file"));
  if (ev.kind === "thread.resolve") say("Settled: " + (d.outcome || "the thread is resolved"));
}

/* --- demo ---------------------------------------------------------------------- */
let demoSeq = 0, demoThreads = 0;

async function startDemo() {
  el.signin.hidden = true; el.app.hidden = false;
  let doc;
  try { doc = await (await fetch("demo/events.json")).json(); }
  catch (_) { el.empty.hidden = false; el.empty.replaceChildren(h("p", { class: "feed__empty-line" }, "The demo log did not load: demo/events.json is missing.")); return; }
  org = doc.org || null; me = doc.me || null;
  el.roomName.textContent = doc.room || "demo";
  document.title = (doc.room || "demo") + ", the floor (demo)";
  el.who.replaceChildren(h("span", { class: "who__login" }, me || ""), h("span", { class: "who__note" }, " in the demo"));
  el.signout.hidden = true;

  /* the log is moved so its last event is a minute ago: it reads as today */
  const events = (doc.events || []).slice().sort((a, b) => a.seq - b.seq);
  const last = events.length ? ms(events[events.length - 1].at) : now();
  const shift = now() - 60000 - last;
  for (const e of events) e.at = new Date(ms(e.at) + shift).toISOString();
  demoSeq = events.length ? events[events.length - 1].seq : 0;
  demoThreads = events.filter(e => e.kind === "thread.open").length;
  demoBoards();

  const at = params.get("at");
  if (at != null) {
    const n = Math.max(0, Math.min(events.length, Number(at) || 0));
    loading = true;
    for (const e of events.slice(0, n)) { apply(state, e); addToHistory([e]); }
    demoSeq = Math.max(demoSeq, n ? events[n - 1].seq : 0);
    draw();
    el.scroll.scrollTop = el.scroll.scrollHeight;
    return;
  }
  const speed = Math.max(1, Math.min(32, Number(params.get("speed")) || 1));
  const step = 400 / speed;
  let i = 0;
  draw();
  const tick = () => {
    if (i >= events.length) return;
    /* each event lands now, in order: the clock of the demo is the reader's */
    const e = events[i++];
    take(e);
    setTimeout(tick, step);
  };
  setTimeout(tick, step);
}

/* demo/board.json is moved like the log: its newest board five minutes ago,
   the others as far behind it as they were, so a stale one stays stale. */
async function demoBoards() {
  let doc;
  try { doc = await (await fetch("demo/board.json")).json(); } catch (_) { return; }
  const boards = (doc && doc.boards) || {};
  const list = Object.values(boards).filter(b => b && typeof b === "object");
  const times = list.map(b => ms(b.generated)).filter(t => t != null);
  if (times.length) {
    const shift = now() - 5 * 60000 - Math.max(...times);
    for (const b of list) for (const k of ["generated", "at"]) if (ms(b[k]) != null) b[k] = new Date(ms(b[k]) + shift).toISOString();
  }
  board.demo(boards);
}

function demoEvent(partial) {
  demoSeq = Math.max(demoSeq, state.seq) + 1;
  const ev = { seq: demoSeq, at: new Date().toISOString(), ...partial };
  take(ev);
  return ev;
}

function demoPost(kind, data) {
  const person = { agent: null, by: me || "you" };
  if (kind === "msg") return demoEvent({ kind, ...person, data });
  if (kind === "thread.resolve") {
    const th = state.threads.get(data.thread);
    if (th && th.resolved) return Promise.reject(new Error(`thread ${data.thread} is already resolved: nothing to do, or say more with a msg`));
    return demoEvent({ kind, ...person, data });
  }
  if (kind === "ask") {
    const t = now();
    const { live } = lanesNow(state, t);
    const targets = data.to.includes("/") ? live.filter(l => l.id.toLowerCase() === data.to.toLowerCase()).map(l => l.id)
      : live.filter(l => l.login.toLowerCase() === data.to.toLowerCase()).map(l => l.id);
    if (!targets.length) {
      return Promise.reject(new Error(data.to.includes("/") ? `no agent ${data.to} live in this room: ask an agent id from the list on the left`
        : `${data.to} has no live agent to ask: write in the room instead`));
    }
    const thread = "t" + (++demoThreads + 100);
    const ask = demoEvent({ kind: "ask", ...person, data: { ...data, thread } });
    const lane = state.lanes.get(targets[0]);
    demoEvent({ kind: "thread.open", agent: null, data: { thread, type: "ask", subject: data.text, agents: targets, to: data.to, by: person.by,
      ...(data.reply_to != null ? { reply_to: data.reply_to } : {}), ...(lane && lane.repo ? { repo: lane.repo } : {}) } });
    setTimeout(() => {
      const l = state.lanes.get(targets[0]);
      if (!l) return;
      demoEvent({ kind: "msg", agent: { id: l.id, login: l.login, machine: l.machine }, data: { thread,
        text: l.intent ? `Seen. I'm in the middle of "${l.intent}". I'll answer properly before my next commit.` : "Seen. I'll answer before my next commit." } });
    }, 1500);
    return Promise.resolve({ ...ask, thread });
  }
  return Promise.resolve(null);
}

/* --- live ---------------------------------------------------------------------- */
function showSignin(message) {
  el.app.hidden = true; el.signin.hidden = false;
  const note = $("#signin-note");
  note.textContent = message || "";
  note.hidden = !message;
  document.title = "Sign in to the room";
}

async function startLive() {
  let who;
  try { who = await api("GET", "/api/whoami"); }
  catch (x) {
    if (x instanceof ApiError && (x.status === 401 || x.status === 403)) return showSignin(x.status === 403 ? x.message : "");
    return showSignin("The room did not answer: " + (x.message || "network error") + ". Reload to try again.");
  }
  if (!who || who.kind === "agent") return showSignin("This page is for people. Sign in with GitHub.");
  me = who.login;
  el.signin.hidden = true; el.app.hidden = false;
  el.roomName.textContent = who.room || "room";
  document.title = (who.room || "room") + ", the floor";
  drawWho();
  board.load();

  let loaded = false;
  connectLive({
    onStatus(s) {
      conn = s;
      if (s.state === "signed-out") { startLive(); return; }
      render();
    },
    async onState(snap) {
      /* a reconnect: boards may have been published while the socket was down */
      if (loaded) board.load();
      org = snap.org || org;
      const snapshotSeq = Number(snap.seq) || 0;
      snapshotSeen = true;
      takeAvatars(snap.avatars);
      const fresh = fromSnapshot(snap);
      attachMessages(fresh, history);
      for (const ev of history) if (ev.seq > snapshotSeq) apply(fresh, ev);
      state = fresh;
      render();
      try {
        const after = loaded ? (history.length ? history[history.length - 1].seq : 0) : Math.max(0, snapshotSeq - WINDOW);
        const got = await loadHistory(after, snapshotSeq);
        if (!loaded) loading = true;
        addToHistory(got);
        loaded = true;
        attachMessages(state, history);
        for (const ev of got) if (ev.seq > state.seq) apply(state, ev);
        render();
      } catch (x) {
        say("The history did not load: " + x.message);
      }
    },
    onAvatars: takeAvatars,
    onBoard: m => board.update(m.kind),
    async onEvent(ev) {
      if (typeof ev.seq !== "number") return;
      if (ev.seq > state.seq + 1 && state.seq > 0) {
        try { for (const g of await loadHistory(state.seq, ev.seq - 1)) take(g); } catch (_) { /* the next snapshot fills it */ }
      }
      take(ev);
    },
  });
  setInterval(() => refreshAges(el.here, now()), 15000);
}

/* --- chrome -------------------------------------------------------------------- */
const connect = createConnect(el.dialog, { demo: DEMO });
el.connectBtn.addEventListener("click", () => connect.open());
el.themeBtn.addEventListener("click", () => {
  const next = darkNow() ? "light" : "dark";
  setTheme(next);
  localStorage.setItem(THEME_KEY, next);
  el.themeBtn.setAttribute("aria-pressed", String(next === "dark"));
});
el.themeBtn.setAttribute("aria-pressed", String(darkNow()));
el.signout.addEventListener("submit", async e => {
  e.preventDefault();
  try { await fetch("/auth/logout", { method: "POST", credentials: "same-origin" }); } finally { location.reload(); }
});
el.pill.addEventListener("click", () => {
  el.scroll.scrollTo({ top: el.scroll.scrollHeight, behavior: matchMedia("(prefers-reduced-motion: reduce)").matches ? "auto" : "smooth" });
});
el.scroll.addEventListener("scroll", () => { if (unseen && atBottom()) { unseen = 0; drawPill(); } }, { passive: true });
document.addEventListener("keydown", e => {
  if (e.key === "Escape" && sel && !el.dialog.open) { e.preventDefault(); closePane(); return; }
  const t = e.target;
  const typing = t && (t.tagName === "INPUT" || t.tagName === "TEXTAREA" || t.isContentEditable);
  if (typing || e.metaKey || e.ctrlKey || e.altKey) return;
  if (e.key === "/" && !el.composer.hidden && board.active === "floor") { e.preventDefault(); composer.focus(); }
});
/* the day labels say "Today": redraw when the day turns */
setInterval(() => { if (!DEMO || model.items.length) render(); }, 60000);

if (DEMO) startDemo(); else startLive();
