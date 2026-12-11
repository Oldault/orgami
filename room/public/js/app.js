/* The floor of an orgami room: who is in, live; the lanes, the creases, the
   threads, the replay. `?demo=1` runs the same page on demo/events.json with
   no server. Extra demo knobs, for recordings and checks: `&at=<n>` stops at
   the n-th event, `&speed=4|16`, `&theme=light|dark`. */
import { h, $, ago, clock } from "./dom.js";
import { emptyState, apply, foldAll, fromSnapshot, attachMessages, isLive, openCollisions, threadList } from "./fold.js";
import { renderFloor, drawCreases, laneKeys } from "./floor.js";
import { renderThreads } from "./thread.js";
import { createReplay } from "./replay.js";
import { api, history as loadHistory, connectLive, ApiError } from "./live.js";
import { createConnect } from "./connect.js";

const params = new URLSearchParams(location.search);
const DEMO = params.get("demo") === "1";
const WINDOW = 2000;   // events loaded behind the snapshot, for replay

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
  app: $("#app"), signin: $("#signin"), sheets: $("#sheets"), creases: $("#creases"), floor: $("#floor"),
  tlist: $("#tlist"), tpanel: $("#tpanel"), threads: $("#threads"), replay: $("#replay"),
  room: $("#room-name"), conn: $("#conn"), counts: $("#counts"), who: $("#who"),
  connectBtn: $("#connect-open"), themeBtn: $("#theme"), signout: $("#signout"), announce: $("#announce"),
  dialog: $("#connect"),
};

let history = [];          // the log, oldest first, by seq
const seqs = new Set();
let liveState = emptyState();
let snapshotSeq = 0;
let snapshotSeen = false;
let org = null, me = null;
let selected = null, userPicked = false;
let focusLane = null;
let conn = { state: "connecting" };
let replayCache = { index: 0, state: emptyState() };
let lastAgesAt = 0;

const replay = createReplay(el.replay, {
  onSeek(index, animate, t) {
    if (animate === null) { if (Math.abs((t ?? 0) - lastAgesAt) >= 1000) { lastAgesAt = t; ages(t); } return; }
    render(!!animate);
  },
  onLive() { render(false); },
  onPlayState() { drawConn(); },
  /* the demo plays as if live: no "back to live" while it runs */
  quietPlay: DEMO, liveText: DEMO ? "Skip to the end" : "Back to live", endText: DEMO ? "end of the demo" : "live",
});

function stateAt(index) {
  if (replayCache.index > index) replayCache = { index: 0, state: emptyState() };
  for (let i = replayCache.index; i < index; i++) apply(replayCache.state, history[i]);
  replayCache.index = index;
  return replayCache.state;
}

function current() {
  if (replay.atLive) {
    const now = DEMO ? (liveState.clock ?? Date.now()) : Date.now();
    return { state: liveState, now, live: true };
  }
  const state = stateAt(replay.index);
  return { state, now: replay.clock ?? state.clock, live: false };
}

/* --- thread selection -------------------------------------------------------
   The newest open collision is shown unless the reader picked a thread; a
   thread that does not exist yet at the replayed point is not shown. */
function pickThread(state) {
  if (selected && state.threads.has(selected) && (userPicked || !state.threads.get(selected).resolved)) return selected;
  const open = openCollisions(state).sort((a, b) => (b.opened ?? 0) - (a.opened ?? 0));
  if (open.length) return open[0].id;
  if (selected && state.threads.has(selected)) return selected;
  const any = threadList(state);
  return any.length ? any[0].id : null;
}

function selectThread(id, byUser) {
  selected = id; userPicked = !!byUser;
  render(false);
  if (byUser) {
    const title = $("#thread-title");
    if (title) {
      if (matchMedia("(max-width: 960px)").matches) el.threads.scrollIntoView({ behavior: matchMedia("(prefers-reduced-motion: reduce)").matches ? "auto" : "smooth", block: "start" });
      title.focus({ preventScroll: true });
    }
  }
}

/* --- drawing ----------------------------------------------------------------- */
function render(animate) {
  const { state, now, live } = current();
  selected = pickThread(state);
  const canWrite = DEMO || (live && !!me);
  renderFloor(el.sheets, el.creases, {
    state, now, org, animate, selected, focusLane,
    onSelectThread: selectThread,
    emptyText: DEMO ? "Nobody's agent is in the room yet."
      : !snapshotSeen ? (conn.state === "retrying" ? "The room is not answering. Trying again." : "Reaching the room.")
      : "No agent is in the room yet. Connect a machine, then start Claude Code in a repository of the team.",
    emptyAction: DEMO || !snapshotSeen ? null : h("button", { type: "button", class: "btn btn--fold", onclick: () => connect.open() }, "Connect a machine"),
  });
  renderThreads(el.tlist, el.tpanel, {
    state, selected, animate, canWrite,
    writeNote: live ? "Sign in to write in this thread." : "You are looking at the past. Go back to live to write.",
    onSelect: selectThread, redraw: () => render(false),
    onSend: send, onResolve: resolve,
  });
  drawCounts(state, now);
  drawConn();
}

function ages(now) {
  for (const a of el.sheets.querySelectorAll(".lane__ago[data-t]")) a.textContent = ago(Number(a.dataset.t), now);
}

function drawCounts(state, now) {
  const lanes = [...state.lanes.values()];
  const live = lanes.filter(l => isLive(l, now)).length;
  const open = openCollisions(state).length;
  el.counts.replaceChildren(
    h("span", {}, live === 1 ? "1 agent live" : live + " agents live"),
    h("span", { class: open ? "counts__open" : "" }, open === 1 ? "1 open collision" : open ? open + " open collisions" : "no open collision"));
}

function drawConn() {
  let word, key;
  if (DEMO && (replay.atLive || replay.playing)) { word = "demo"; key = "demo"; }
  else if (!replay.atLive) { word = replay.playing ? "replaying" : "paused in the past"; key = "replay"; }
  else if (DEMO) { word = "demo"; key = "demo"; }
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

/* Collisions opening and settling are said aloud, once, as they happen. */
function announceFor(ev, state) {
  if (ev.kind === "thread.open" && ev.data && ev.data.type === "collision") say("Collision: " + (ev.data.subject || "two agents share a file"));
  if (ev.kind === "thread.resolve" && ev.data) say("Settled: " + (ev.data.outcome || "the thread is resolved"));
}

/* --- writing ----------------------------------------------------------------- */
async function send(thread, text) {
  if (DEMO) return demoAppend({ kind: "msg", agent: null, data: { thread, text, by: me || "you" } });
  await api("POST", "/api/events", { kind: "msg", data: { thread, text } });
}
async function resolve(thread, outcome) {
  if (DEMO) return demoAppend({ kind: "thread.resolve", agent: null, data: { thread, outcome, by: me || "you" } });
  await api("POST", "/api/events", { kind: "thread.resolve", data: { thread, outcome } });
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
  if (added) {
    history.sort((a, b) => a.seq - b.seq);
    replayCache = { index: 0, state: emptyState() };
  }
  return added;
}

function takeLive(ev) {
  if (!ev || typeof ev.seq !== "number" || ev.seq <= liveState.seq) return;
  apply(liveState, ev);
  addToHistory([ev]);
  replay.setEvents(history);
  if (replay.atLive) { announceFor(ev, liveState); render(true); }
}

/* --- demo ---------------------------------------------------------------------- */
async function startDemo() {
  el.signin.hidden = true; el.app.hidden = false;
  let doc;
  try { doc = await (await fetch("demo/events.json")).json(); }
  catch (_) { el.sheets.replaceChildren(h("p", { class: "floor__empty-line" }, "The demo log did not load: demo/events.json is missing.")); return; }
  org = doc.org || null; me = doc.me || null;
  el.room.textContent = doc.room || "demo";
  el.who.replaceChildren(h("span", { class: "who__login" }, me || ""), h("span", { class: "who__note" }, " in the demo"));
  el.signout.hidden = true;
  addToHistory(doc.events || []);
  liveState = foldAll(history);
  replay.setEvents(history);
  const at = params.get("at");
  const speed = Number(params.get("speed"));
  if ([1, 4, 16].includes(speed)) replay.setSpeed(speed);
  if (at != null) { replay.seek(Math.max(0, Math.min(history.length, Number(at) || 0)), false); return; }
  replay.seek(0, false);
  if (params.get("autoplay") !== "0") replay.start();
}

function demoAppend(partial) {
  /* At the end of the demo a message goes after the last event; in the
     middle, it goes in at the replayed moment and the demo plays on with it. */
  if (replay.atLive) {
    const last = history[history.length - 1];
    const t = Math.max(Date.parse(last ? last.at : new Date().toISOString()) + 1000, liveState.clock ?? 0);
    takeLive({ seq: (last ? last.seq : 0) + 1, at: new Date(t).toISOString(), ...partial });
    return;
  }
  const i = replay.index;
  const prev = history[i - 1];
  const t = Math.max(replay.clock ?? 0, prev ? Date.parse(prev.at) : 0);
  history.splice(i, 0, { seq: 0, at: new Date(t).toISOString(), ...partial });
  history.forEach((e, k) => { e.seq = k + 1; });
  seqs.clear();
  for (const e of history) seqs.add(e.seq);
  liveState = foldAll(history);
  replayCache = { index: 0, state: emptyState() };
  replay.setEvents(history, { follow: false });
  replay.seek(i + 1, true);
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
  el.room.textContent = who.room || "room";
  document.title = (who.room || "room") + ", the floor";
  el.who.replaceChildren(h("span", { class: "who__login" }, me));

  let loaded = false;
  connectLive({
    onStatus(s) {
      conn = s;
      if (s.state === "signed-out") { startLive(); return; }
      if (!snapshotSeen) render(false); else drawConn();
    },
    async onState(snap) {
      org = snap.org || snap.room_org || snap.ROOM_ORG || (snap.config && snap.config.org) || org;
      snapshotSeq = Number(snap.seq) || 0;
      snapshotSeen = true;
      const fresh = fromSnapshot(snap);
      attachMessages(fresh, history);
      for (const ev of history) if (ev.seq > snapshotSeq) apply(fresh, ev);
      liveState = fresh;
      render(false);
      try {
        const after = loaded ? (history.length ? history[history.length - 1].seq : 0) : Math.max(0, snapshotSeq - WINDOW);
        const got = await loadHistory(after, snapshotSeq);
        addToHistory(got);
        loaded = true;
        attachMessages(liveState, history);
        for (const ev of got) if (ev.seq > liveState.seq) apply(liveState, ev);
        replay.setEvents(history);
        render(false);
      } catch (x) {
        say("The history did not load: " + x.message);
      }
    },
    async onEvent(ev) {
      if (typeof ev.seq !== "number") return;
      if (ev.seq > liveState.seq + 1 && liveState.seq > 0) {
        try { for (const g of await loadHistory(liveState.seq, ev.seq - 1)) takeLive(g); } catch (_) { /* the next snapshot fills it */ }
      }
      takeLive(ev);
    },
  });
  setInterval(() => { if (replay.atLive) ages(Date.now()); }, 10000);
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
laneKeys(el.sheets, id => { focusLane = id; });
document.addEventListener("keydown", e => {
  const t = e.target;
  const typing = t && (t.tagName === "INPUT" || t.tagName === "TEXTAREA" || t.isContentEditable);
  if (typing || e.metaKey || e.ctrlKey || e.altKey) return;
  if (e.key === "k" || (e.key === " " && t === document.body)) { e.preventDefault(); replay.toggle(); }
});
new ResizeObserver(() => {
  const { state } = current();
  drawCreases(el.sheets, el.creases, openCollisions(state).filter(th => th.agents.every(a => state.lanes.has(a))), { animate: false, selected, onSelectThread: selectThread });
}).observe(el.sheets);

if (DEMO) startDemo(); else startLive();
