/* In flight: `orgami now --json` as a page. Trunks first, then the open work
   by zone, then what the read could not see. Titles are quoted as their
   authors wrote them, never summarised. */
import { h, ext } from "../dom.js";
import { trunkText } from "./format.js";

const arr = x => Array.isArray(x) ? x : [];

function trunk(t) {
  const name = [t.repo, t.branch].filter(Boolean).join(" ");
  const sha = t.head && typeof t.head.sha === "string" ? t.head.sha.slice(0, 7) : null;
  return h("li", { class: "bd-row bd-trunk bd-trunk--" + (["green", "red", "running", "no-ci"].includes(t.state) ? t.state : "unknown") },
    h("span", { class: "mk", "aria-hidden": "true" }),
    h("span", { class: "bd-row__main" },
      h("span", { class: "bd-row__name mono" }, name || "trunk"),
      " ", h("span", { class: "bd-row__text" }, trunkText(t)),
      sha && t.head.url ? [" · ", ext(t.head.url, "head commit")] : null,
      t.first_red && t.first_red.url ? [" · ", ext(t.first_red.url, "first red", "")] : null));
}

/* A pull request is its number on the left; a branch with no PR has no
   number, so its name is the link and the left says what it is. */
function work(w) {
  const pr = w.type === "pr";
  const title = w.quoted && typeof w.quoted.title === "string" && w.quoted.title.trim() ? w.quoted.title : null;
  const files = Number(w.files_total) || 0;
  const notes = [
    !pr ? "no PR" : null,
    w.draft ? "draft" : null,
    w.unrelated ? "compared against no trunk" : null,
    arr(w.extra_zones).length ? "+" + arr(w.extra_zones).length + (arr(w.extra_zones).length === 1 ? " zone" : " zones") : null,
  ].filter(Boolean);
  return h("li", { class: "bd-row bd-work" },
    h("span", { class: "bd-work__ref mono" + (pr ? "" : " bd-work__ref--branch") }, pr ? ext(w.url, w.ref || "PR") : "branch"),
    h("span", { class: "bd-row__main" },
      pr && title ? h("q", { class: "bd-work__title" }, title)
        : pr ? h("span", { class: "bd-work__title mono" }, w.branch || "")
        : h("span", { class: "bd-work__title mono" }, ext(w.url, w.branch || w.ref || "?")),
      h("span", { class: "bd-row__meta" },
        [w.author_name || w.author || null, w.age ? w.age + " ago" : null, files === 1 ? "1 file" : files + " files", ...notes].filter(Boolean).join(" · "),
        pr && title && w.branch ? [" · ", h("span", { class: "mono" }, w.branch)] : null)));
}

export function renderNow(data) {
  const d = data || {};
  const head = d.header || {};
  const win = head.window || {};
  const out = [];
  if (win.hours) out.push(h("p", { class: "bd-lede" }, `Pushed work from the last ${win.hours} h${win.since_text ? ", since " + win.since_text : ""}, read from ${arr(head.sources).join(", ") || "GitHub"}.`));
  const trunks = arr(d.trunks);
  if (trunks.length) out.push(h("section", { class: "bd-sec", "aria-labelledby": "bd-trunks" },
    h("h2", { id: "bd-trunks", class: "bd-h" }, trunks.length === 1 ? "Trunk" : "Trunks"),
    h("ul", { class: "bd-list" }, trunks.map(trunk))));
  const groups = arr(d.groups).filter(g => arr(g.work).length);
  if (groups.length) out.push(...groups.map((g, i) => h("section", { class: "bd-sec", "aria-labelledby": "bd-zone-" + i },
    h("h2", { id: "bd-zone-" + i, class: "bd-h" }, h("span", { class: "mono" }, g.zone || "elsewhere"), h("span", { class: "bd-h__n" }, String(g.work.length))),
    h("ul", { class: "bd-list" }, g.work.map(work)))));
  else out.push(h("p", { class: "bd-none" }, "No open pull request or pushed branch in the window."));
  const limits = arr(d.limits).filter(x => typeof x === "string" && x);
  if (limits.length) out.push(h("section", { class: "bd-sec bd-limits", "aria-labelledby": "bd-limits" },
    h("h2", { id: "bd-limits", class: "bd-h" }, "What this cannot see"),
    h("ul", { class: "bd-plain" }, limits.map(l => h("li", {}, l)))));
  return out;
}
