/* The tabs beside the floor: In flight, Map, Notes and Report, each a board
   the CLI publishes to the room (GET /api/board). A board the room does not
   hold has no tab; a room that holds none, or a Worker that predates boards
   (404), shows no tab bar and the floor is the page as before. The socket
   says when one board changes and only that tab is drawn again. The active
   tab lives in the hash, so a tab can be linked. */
import { h } from "./dom.js";
import { api, ApiError } from "./live.js";
import { KINDS, visibleTabs, tabFromHash, ageLine } from "./views/format.js";
import { renderNow } from "./views/now.js";
import { renderMap } from "./views/map.js";
import { renderNotes } from "./views/notes.js";
import { renderReport } from "./views/report.js";

const RENDER = { now: renderNow, map: renderMap, notes: renderNotes, report: renderReport };
const TITLE = { now: "Work in flight", map: "Map", notes: "Notes", report: "Weekly report" };

const timeFmt = new Intl.DateTimeFormat(undefined, { hour: "2-digit", minute: "2-digit", hour12: false });
const dayTimeFmt = new Intl.DateTimeFormat(undefined, { day: "numeric", month: "short", hour: "2-digit", minute: "2-digit", hour12: false });
const when = (t, now) => new Date(t).toDateString() === new Date(now).toDateString() ? timeFmt.format(t) : dayTimeFmt.format(t);

const isBoard = b => b && typeof b === "object" && b.data && typeof b.data === "object";

export function createBoard({ nav, view, feed, onFloor }) {
  let boards = Object.fromEntries(KINDS.map(k => [k, null]));
  let tabs = [];
  let active = "floor";

  function take(next) {
    for (const k of KINDS) boards[k] = isBoard(next && next[k]) ? next[k] : null;
  }

  function stale(k) { return !!boards[k] && ageLine(boards[k], k, Date.now(), when).stale; }

  function drawNav() {
    tabs = visibleTabs(boards);
    nav.hidden = !tabs.length;
    if (!tabs.length) { nav.replaceChildren(); return; }
    nav.replaceChildren(h("ul", { class: "tabs__list" }, tabs.map(t => h("li", {},
      h("a", { href: "#" + t.id, class: "tabs__tab", "aria-current": t.id === active ? "page" : null },
        t.label,
        t.id !== "floor" && stale(t.id) ? [h("span", { class: "tabs__stale mk", "aria-hidden": "true", title: "stale" }), h("span", { class: "sr-only" }, ", stale")] : null)))));
  }

  function ageEl() {
    const a = ageLine(boards[active], active, Date.now(), when);
    return h("p", { class: "board__age" + (a.stale ? " is-stale" : "") }, a.stale ? h("span", { class: "mk", "aria-hidden": "true" }) : null, a.text);
  }

  function drawView() {
    const floor = active === "floor";
    feed.classList.toggle("is-board", !floor);
    view.hidden = floor;
    if (floor) { view.replaceChildren(); return; }
    const top = view.scrollTop;
    let body;
    try { body = RENDER[active](boards[active].data); }
    catch (x) { body = [h("p", { class: "bd-none" }, "This board did not draw: " + (x && x.message ? x.message : "its data is not in the expected shape") + ".")]; }
    view.replaceChildren(h("div", { class: "board__in" },
      h("h2", { class: "board__title", id: "board-title" }, TITLE[active]),
      ageEl(),
      body));
    view.scrollTop = top;
  }

  function select(id, { focus = false } = {}) {
    const next = tabFromHash("#" + id, visibleTabs(boards));
    const was = active;
    active = next;
    drawNav();
    drawView();
    if (next !== was) {
      if (next === "floor") onFloor && onFloor();
      else { view.scrollTop = 0; if (focus) view.focus({ preventScroll: true }); }
    }
  }

  /* After new data: follow the hash (a linked tab may have just arrived, or
     the open one gone), else draw the tab bar and, when `kind` is the open
     tab or not given, the open view. Another tab's update leaves the open
     view, its scroll and its filter, alone. */
  function redraw(kind) {
    const want = tabFromHash(location.hash, visibleTabs(boards));
    if (want !== active) return select(want);
    drawNav();
    if (!kind || kind === active) drawView();
  }

  addEventListener("hashchange", () => {
    if (location.hash === "#composer-text") { select("floor"); return; }
    const id = location.hash.replace(/^#/, "");
    if (KINDS.includes(id) || id === "floor" || id === "") select(id || "floor", { focus: true });
  });
  /* ages move on their own: the line and the stale mark follow the clock */
  setInterval(() => {
    if (!tabs.length) return;
    drawNav();
    const p = active !== "floor" && view.querySelector(".board__age");
    if (p) p.replaceWith(ageEl());
  }, 30000);

  return {
    get active() { return active; },
    /* GET /api/board: all four at once. A 404 is a Worker without boards. */
    async load() {
      try { take((await api("GET", "/api/board") || {}).boards); }
      catch (x) { if (x instanceof ApiError && x.status === 404) take(null); else return; }
      redraw();
    },
    /* One board changed (the socket said so): fetch it, draw that tab only. */
    async update(kind) {
      if (!KINDS.includes(kind)) return;
      let b;
      try { b = await api("GET", "/api/board/" + kind); }
      catch (_) { return this.load(); }
      boards[kind] = isBoard(b) ? b : null;
      redraw(kind);
    },
    demo(next) { take(next); redraw(); },
    show(id) { if (id === "floor" && active !== "floor") { history.replaceState(null, "", location.pathname + location.search); select("floor"); } },
  };
}
