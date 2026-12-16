/* Notes, each quoted whole with its author and date under it, as every page
   that quotes a note does. A text box and the tags narrow the list here in
   the page; the board itself is never asked again. */
import { h } from "../dom.js";
import { filterNotes, noteTags, noteDate } from "./format.js";

const view = { q: "", tag: null };

function note(n) {
  const where = [n.repo, n.topic].filter(Boolean).join(" · ");
  const tags = Array.isArray(n.tags) ? n.tags : [];
  return h("li", { class: "bd-note" },
    where || tags.length ? h("p", { class: "bd-note__where" }, where ? h("span", { class: "mono" }, where) : null, tags.map(t => h("span", { class: "tag" }, t))) : null,
    h("figure", { class: "bd-note__fig" },
      h("blockquote", { class: "bd-note__body" }, String(n.body || "")),
      h("figcaption", { class: "bd-note__by" }, [n.author || "unknown", noteDate(n.date)].filter(Boolean).join(", "))));
}

export function renderNotes(data) {
  const all = Array.isArray(data && data.notes) ? data.notes.filter(n => n && typeof n === "object") : [];
  if (!all.length) return [h("p", { class: "bd-none" }, "No note recorded yet.")];
  const tags = noteTags(all);
  if (view.tag && !tags.some(t => t.tag === view.tag)) view.tag = null;
  const list = h("ol", { class: "bd-notes" });
  const count = h("p", { class: "bd-count", role: "status" });
  const draw = () => {
    const shown = filterNotes(all, view.q, view.tag);
    list.replaceChildren(...shown.map(note));
    count.textContent = shown.length === all.length ? (all.length === 1 ? "1 note" : all.length + " notes")
      : shown.length ? `${shown.length} of ${all.length} notes` : "No note matches.";
    for (const b of tagBar.querySelectorAll("button")) b.setAttribute("aria-pressed", String(b.dataset.tag === view.tag));
  };
  const input = h("input", { type: "search", class: "bd-search", id: "bd-notes-q", placeholder: "Filter notes", autocomplete: "off", spellcheck: "false",
    oninput: e => { view.q = e.target.value; draw(); } });
  input.value = view.q;
  const tagBar = h("div", { class: "bd-tags", role: "group", "aria-label": "Tags" },
    tags.map(t => h("button", { type: "button", class: "bd-tagbtn", dataset: { tag: t.tag }, "aria-pressed": "false",
      onclick: () => { view.tag = view.tag === t.tag ? null : t.tag; draw(); } }, t.tag, h("span", { class: "bd-h__n" }, String(t.count)))));
  const out = [
    h("div", { class: "bd-filter" }, h("label", { class: "sr-only", for: "bd-notes-q" }, "Filter notes by text"), input, tags.length ? tagBar : null),
    count, list,
  ];
  draw();
  return out;
}
