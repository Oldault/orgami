/* The floor: one sheet per person, folded into one panel per agent session,
   and a crease drawn between two panels while their agents share a path.
   The crease runs behind the sheets, so it shows in the gutters between
   them and joins the two tinted rows of the shared file. */
import { h, ext, ago, sha7, pathEl, isWeb, reducedMotion } from "./dom.js";
import { people, isLive, openCollisions } from "./fold.js";

const STATES = ["working", "waiting", "blocked", "idle", "done"];
const MAX_FILES = 6;
const MAX_TRAIL = 4;

let seenItems = new Map();   // lane id -> Set of item keys drawn last time
let seenCreases = new Set(); // thread ids whose crease was drawn last time

export function resetSeen() { seenItems = new Map(); seenCreases = new Set(); }

/* GitHub links are built from ROOM_ORG only, and only for what the event
   names (a repo, a sha, a branch); a pull request keeps the URL it came with. */
const gh = (org, repo, tail) => org && repo ? `https://github.com/${encodeURIComponent(org)}/${encodeURIComponent(repo)}/${tail}` : null;

function statusOf(l, now) {
  if (!isLive(l, now)) return { key: "ended", word: l.ended != null ? "ended" : "quiet" };
  const s = STATES.includes(l.state) ? l.state : "";
  return { key: s || "started", word: s || "started" };
}

/* Shared paths first, in the thread's own order, so the same file sits on
   the same row in both lanes and the crease between them runs level. */
function orderedPaths(l, shared) {
  const first = shared.filter(p => l.paths.includes(p));
  return [...first, ...l.paths.filter(p => !first.includes(p))];
}

function trail(l, org) {
  const items = [];
  for (const c of l.commits) items.push({ key: "c" + c.sha, t: c.seq ?? 0, el: () => h("li", { class: "trail__item trail__item--commit" + (c.pushed ? " is-pushed" : "") },
    h("span", { class: "mk", "aria-hidden": "true" }),
    ext(gh(org, c.repo, "commit/" + c.sha), sha7(c.sha), "sha"),
    h("span", { class: "trail__text", title: c.subject }, c.subject),
    h("span", { class: "sr-only" }, c.pushed ? " (pushed)" : " (not pushed yet)")) });
  for (const p of l.pushes) items.push({ key: "p" + p.sha + p.seq, t: p.seq ?? 0, el: () => h("li", { class: "trail__item trail__item--push" },
    h("span", { class: "mk", "aria-hidden": "true" }),
    h("span", { class: "trail__verb" }, "pushed"),
    ext(gh(org, p.repo, "tree/" + p.branch.split("/").map(encodeURIComponent).join("/")), p.branch, "trail__text mono")) });
  for (const p of l.prs) items.push({ key: "r" + p.number, t: p.seq ?? 0, el: () => h("li", { class: "trail__item trail__item--pr" + (p.draft ? " is-draft" : "") },
    h("span", { class: "mk", "aria-hidden": "true" }),
    ext(isWeb(p.url) ? p.url : null, "#" + p.number, "sha"),
    h("span", { class: "trail__text", title: p.title }, p.title),
    p.draft ? h("span", { class: "tag" }, "draft") : null) });
  return items.sort((a, b) => b.t - a.t);
}

function laneEl(l, ctx, creasesFor) {
  const now = ctx.now;
  const st = statusOf(l, now);
  const mine = creasesFor.get(l.id) || [];
  const shared = mine.flatMap(c => c.paths);
  const sharedSet = new Set(shared);
  const prev = seenItems.get(l.id) || new Set();
  const next = new Set();
  const known = seenItems.has(l.id);
  const fresh = key => { next.add(key); return ctx.animate && known && !prev.has(key); };

  const files = orderedPaths(l, shared);
  const shownFiles = files.slice(0, Math.max(MAX_FILES, mine.length ? shared.length : 0));
  const partnerOf = th => th.agents.find(a => a !== l.id);
  const partnerText = th => {
    const p = ctx.state.lanes.get(partnerOf(th));
    return p ? `${p.id}${p.machine ? " on " + p.machine : ""}` : partnerOf(th);
  };

  const fileItems = shownFiles.map(p => {
    const th = mine.find(c => c.paths.includes(p));
    const isNew = fresh("f" + p);
    if (th) {
      return h("li", { class: "file is-shared" + (isNew ? " is-new" : "") },
        h("button", { type: "button", class: "file__band", dataset: { band: th.id, lane: l.id },
          "aria-label": `${p}, also touched by ${partnerText(th)}. Open the thread.`,
          onclick: () => ctx.onSelectThread(th.id, true) },
          h("span", { class: "mk", "aria-hidden": "true" }), pathEl(p)));
    }
    return h("li", { class: "file" + (isNew ? " is-new" : "") }, h("span", { class: "mk", "aria-hidden": "true" }), pathEl(p));
  });
  const more = files.length - shownFiles.length;

  const items = trail(l, ctx.org);
  const trailItems = items.slice(0, MAX_TRAIL).map(it => {
    const el = it.el();
    if (fresh(it.key)) el.classList.add("is-new");
    return el;
  });
  seenItems.set(l.id, next);

  const live = isLive(l, now);
  const label = `${l.id}${l.machine ? " on " + l.machine : ""}, ${st.word}${mine.length ? ", in a collision" : ""}`;
  return h("article", {
      class: `lane lane--${st.key}` + (mine.length ? " is-creased" : "") + (live ? "" : " is-ended") + (ctx.animate && !known ? " is-new" : ""),
      tabindex: "-1", "aria-label": label, dataset: { lane: l.id } },
    h("header", { class: "lane__head" },
      h("p", { class: "lane__status" },
        h("span", { class: "state state--" + st.key }, h("span", { class: "mk", "aria-hidden": "true" }), st.word),
        l.reason && live ? h("span", { class: "lane__reason", title: l.reason }, l.reason) : null,
        h("span", { class: "lane__ago", title: "since its last event", dataset: l.last != null ? { t: String(l.last) } : null }, ago(l.last, now))),
      h("p", { class: "lane__where" },
        h("span", { class: "lane__machine" }, l.machine || "machine unknown"),
        h("span", { class: "lane__session mono", title: l.id }, l.session)),
      h("p", { class: "lane__branch mono", title: [l.repo, l.branch].filter(Boolean).join(" ") },
        l.repo ? h("span", { class: "lane__repo" }, l.repo + " ") : null, l.branch || "no branch yet"),
      h("p", { class: "lane__intent" + (l.intent ? "" : " is-empty"), title: l.intent || null },
        l.intent || "No intent said yet")),
    h("section", { class: "lane__files", "aria-label": "files" },
      h("h3", { class: "lane__label" }, files.length ? (files.length === 1 ? "1 file" : files.length + " files") : "No files changed"),
      fileItems.length ? h("ul", { class: "files" }, fileItems) : null,
      more > 0 ? h("p", { class: "lane__more" }, "and " + more + " more") : null),
    items.length ? h("section", { class: "lane__trail", "aria-label": "commits, pushes and pull requests" },
      h("h3", { class: "lane__label" }, "Shipped"),
      h("ul", { class: "trail" }, trailItems),
      items.length > MAX_TRAIL ? h("p", { class: "lane__more" }, "and " + (items.length - MAX_TRAIL) + " earlier") : null) : null);
}

export function renderFloor(root, overlay, ctx) {
  const now = ctx.now;
  const groups = people(ctx.state, now);
  const open = openCollisions(ctx.state).filter(th => th.agents.every(a => ctx.state.lanes.has(a)));
  const creasesFor = new Map();
  for (const th of open) for (const a of th.agents) {
    if (!creasesFor.has(a)) creasesFor.set(a, []);
    creasesFor.get(a).push(th);
  }

  /* FLIP: where every lane was, so a lane that moves to sit beside its
     partner slides there instead of jumping. */
  const before = new Map();
  if (ctx.animate && !reducedMotion()) for (const el of root.querySelectorAll("[data-lane].lane")) before.set(el.dataset.lane, el.getBoundingClientRect());
  const focused = document.activeElement && root.contains(document.activeElement) ? focusKey(document.activeElement) : null;

  const sheets = groups.map(g => {
    const live = g.lanes.filter(l => isLive(l, now)).length;
    const machines = [...new Set(g.lanes.map(l => l.machine).filter(Boolean))];
    return h("section", { class: "sheet", "aria-label": g.login },
      h("header", { class: "sheet__head" },
        h("h2", { class: "sheet__who" }, g.login),
        h("p", { class: "sheet__meta" },
          live === g.lanes.length ? (live === 1 ? "1 session" : live + " sessions") : `${live} live, ${g.lanes.length - live} ended`,
          machines.length ? h("span", { class: "sheet__machines" }, " on " + machines.join(", ")) : null)),
      h("div", { class: "sheet__lanes" }, g.lanes.map(l => laneEl(l, ctx, creasesFor))));
  });

  if (!sheets.length) {
    root.replaceChildren(h("div", { class: "floor__empty" },
      h("p", { class: "floor__empty-line" }, ctx.emptyText || "Nobody's agent is in the room yet."),
      ctx.emptyAction || null));
    for (const c of overlay.children) c.replaceChildren();
    return;
  }
  root.replaceChildren(...sheets);

  if (focused) {
    const el = root.querySelector(focused);
    if (el) el.focus({ preventScroll: true });
  }
  const lanes = [...root.querySelectorAll(".lane")];
  const current = lanes.find(el => el.dataset.lane === ctx.focusLane) || lanes[0];
  if (current) current.tabIndex = 0;

  if (before.size) {
    for (const el of lanes) {
      const r0 = before.get(el.dataset.lane);
      if (!r0) continue;
      const r1 = el.getBoundingClientRect();
      const dx = r0.left - r1.left, dy = r0.top - r1.top;
      if (Math.abs(dx) > 2 || Math.abs(dy) > 2) {
        el.animate([{ transform: `translate(${dx}px, ${dy}px)` }, { transform: "none" }],
          { duration: 420, easing: "cubic-bezier(.2,.7,.2,1)" });
      }
    }
  }
  drawCreases(root, overlay, open, ctx);
}

function focusKey(el) {
  if (el.dataset.band) return `[data-band="${CSS.escape(el.dataset.band)}"][data-lane="${CSS.escape(el.dataset.lane)}"]`;
  if (el.dataset.lane) return `.lane[data-lane="${CSS.escape(el.dataset.lane)}"]`;
  return null;
}

/* The crease: a line under the shared file's row in one lane, across the
   gutter, and under the same row in the other, pressed in from the middle
   outwards the first time it is drawn, with a diamond in the gutter that
   opens the thread. Drawn only where the two rows sit level, side by side
   (desktop); on a phone the tinted rows carry it alone. */
export function drawCreases(root, overlay, open, ctx) {
  const svg = overlay.querySelector("svg");
  const nodes = overlay.querySelector(".creases__nodes");
  svg.replaceChildren();
  nodes.replaceChildren();
  /* layout boxes, not painted ones: a lane sliding into place (FLIP) or a
     row fading in must not tilt the crease, so offsets, which ignore transforms */
  const frame = overlay.offsetParent;
  const rect = el => {
    let x = 0, y = 0, n = el;
    while (n && n !== frame) { x += n.offsetLeft; y += n.offsetTop; n = n.offsetParent; }
    return { left: x, top: y, right: x + el.offsetWidth, bottom: y + el.offsetHeight };
  };
  const drawn = new Set();
  for (const th of open) {
    const bands = th.agents.map(a => root.querySelector(`.file__band[data-band="${CSS.escape(th.id)}"][data-lane="${CSS.escape(a)}"]`));
    if (bands.some(b => !b) || !frame) continue;
    let [ra, rb] = bands.map(rect);
    let [ea, eb] = bands;
    if (ra.left > rb.left) { [ra, rb] = [rb, ra]; [ea, eb] = [eb, ea]; }
    if (Math.abs(ra.bottom - rb.bottom) > 6 || rb.left < ra.right - 1) continue;   // not level and side by side
    const y = Math.round(Math.max(ra.bottom, rb.bottom)) - 0.5;
    const x1 = ra.right, x2 = rb.left;
    const sameSheet = ea.closest(".sheet") === eb.closest(".sheet");
    const mid = sameSheet ? x2 : (x1 + x2) / 2;
    const pressed = ctx.animate && !seenCreases.has(th.id) && !reducedMotion();
    drawn.add(th.id);
    const g = h("g", { class: "crease" + (pressed ? " is-pressing" : "") });
    g.append(
      h("line", { class: "crease__line", x1: mid, y1: y, x2: ra.left, y2: y, pathLength: "1" }),
      h("line", { class: "crease__line", x1: mid, y1: y, x2: rb.right, y2: y, pathLength: "1" }));
    svg.append(g);
    const extra = th.paths.length > 1 ? ` and ${th.paths.length - 1} more` : "";
    nodes.append(h("button", { type: "button", class: "crease__node" + (pressed ? " is-pressing" : "") + (ctx.selected === th.id ? " is-selected" : ""),
      style: { left: mid + "px", top: y + "px" }, title: th.subject || th.paths[0],
      "aria-label": `Collision on ${th.paths[0] || "a shared file"}${extra}. Open the thread.`,
      onclick: () => ctx.onSelectThread(th.id, true) }));
  }
  seenCreases = new Set([...seenCreases].filter(id => open.some(th => th.id === id)).concat([...drawn]));
  svg.setAttribute("width", root.scrollWidth);
  svg.setAttribute("height", root.scrollHeight);
}

/* Arrow keys move between lanes; Enter on a lane in a collision opens its thread. */
export function laneKeys(root, onEnter) {
  root.addEventListener("keydown", e => {
    const lane = e.target.closest && e.target.closest(".lane");
    if (!lane || e.target !== lane) return;
    const lanes = [...root.querySelectorAll(".lane")];
    const i = lanes.indexOf(lane);
    let j = null;
    if (e.key === "ArrowRight" || e.key === "ArrowDown") j = Math.min(lanes.length - 1, i + 1);
    else if (e.key === "ArrowLeft" || e.key === "ArrowUp") j = Math.max(0, i - 1);
    else if (e.key === "Home") j = 0;
    else if (e.key === "End") j = lanes.length - 1;
    else if (e.key === "Enter") {
      const band = lane.querySelector(".file__band");
      if (band) { e.preventDefault(); band.click(); }
      return;
    }
    if (j == null) return;
    e.preventDefault();
    lanes.forEach(el => { el.tabIndex = -1; });
    lanes[j].tabIndex = 0;
    lanes[j].focus();
    onEnter && onEnter(lanes[j].dataset.lane);
  });
}
