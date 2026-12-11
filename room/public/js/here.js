/* Who's here: the live agents as a short list, the ones that ended today
   folded away under them. Picking an agent filters the feed to it. */
import { h, ago } from "./dom.js";
import { lanesNow, isLive } from "./fold.js";
import { nameEl, authorOf, monogram } from "./feed.js";

const STATES = ["working", "waiting", "blocked", "idle", "done"];
let endedOpen = false;

function stateOf(l, now) {
  if (!isLive(l, now)) return { key: "ended", word: "ended" };
  const s = STATES.includes(l.state) ? l.state : "";
  return { key: s || "started", word: s || "started" };
}

function agentEl(l, ctx) {
  const st = stateOf(l, ctx.now);
  const on = ctx.filter === l.id;
  const where = [l.repo, l.branch].filter(Boolean).join(" · ");
  const n = l.paths.length;
  return h("li", {}, h("button", {
      type: "button", "data-id": l.id, class: "agent" + (on ? " is-on" : "") + (st.key === "ended" ? " is-ended" : ""), "aria-pressed": String(on),
      title: on ? "Show everyone" : "Show only " + l.id, onclick: () => ctx.onFilter(on ? null : l.id) },
    h("span", { class: "agent__top" },
      h("span", { class: "agent__face" }, monogram(authorOf({ id: l.id, login: l.login }), "mono-gram--s"),
        h("span", { class: "state state--" + st.key, title: st.word }, h("span", { class: "mk", "aria-hidden": "true" }), h("span", { class: "sr-only" }, st.word + ", "))),
      nameEl(authorOf({ id: l.id, login: l.login }), { tag: false }),
      h("span", { class: "agent__ago", "data-t": l.last != null ? String(l.last) : null }, ago(l.last, ctx.now))),
    h("span", { class: "agent__where" }, l.machine ? h("span", { class: "agent__machine" }, l.machine) : null,
      where ? h("span", { class: "agent__branch mono" }, where) : null),
    h("span", { class: "agent__intent" + (l.intent ? "" : " is-empty") }, l.intent || "Has not said what it is doing yet"),
    st.key === "waiting" || st.key === "blocked" ? (l.reason ? h("span", { class: "agent__reason" }, st.word + ": " + l.reason) : null) : null,
    h("span", { class: "agent__files" }, n === 0 ? "no file open" : n === 1 ? "1 file" : n + " files")));
}

/* opts: {state, now, filter, onFilter(id|null)} */
export function renderHere(root, toggle, opts) {
  const { live, ended } = lanesNow(opts.state, opts.now);
  toggle.textContent = live.length === 1 ? "1 live" : live.length + " live";
  const details = h("details", { class: "ended", ontoggle: e => { endedOpen = e.target.open; } },
    h("summary", {}, "Ended ", h("span", { class: "ended__n" }, String(ended.length))),
    h("ul", { class: "agents" }, ended.map(l => agentEl(l, opts))));
  if (endedOpen) details.open = true;
  const had = document.activeElement && root.contains(document.activeElement) ? document.activeElement.dataset.id : null;
  root.replaceChildren(...[
    h("h2", { class: "here__title" }, "Who's here", h("span", { class: "here__n" }, String(live.length))),
    live.length ? h("ul", { class: "agents" }, live.map(l => agentEl(l, opts)))
      : h("p", { class: "here__empty" }, "No agent is live. They show up here when Claude Code starts in a repository of the team."),
    ended.length ? details : null].filter(Boolean));
  if (had) { const b = root.querySelector(`[data-id="${CSS.escape(had)}"]`); if (b) b.focus({ preventScroll: true }); }
}

export function refreshAges(root, now) {
  for (const a of root.querySelectorAll(".agent__ago[data-t]")) a.textContent = ago(Number(a.dataset.t), now);
}
