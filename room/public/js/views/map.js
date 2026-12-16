/* The map as a list: each repository, what it talks to by kind of edge, and
   the file:line or URL each edge was read from. */
import { h, ext } from "../dom.js";
import { mapModel, edgeWord } from "./format.js";

function edge(e) {
  return h("li", { class: "bd-edge" },
    h("span", { class: "bd-edge__to" }, e.to),
    e.evidence
      ? (e.href ? ext(e.href, e.evidence, "bd-edge__ev mono") : h("span", { class: "bd-edge__ev mono" }, e.evidence))
      : h("span", { class: "bd-edge__ev bd-edge__ev--none" }, "no evidence recorded"));
}

export function renderMap(data) {
  const groups = mapModel(data);
  const g = (data && data.graph) || {};
  const out = [h("p", { class: "bd-lede" },
    "What each repository was found to talk to in committed configuration. A missing edge means not found there, not that nothing is connected.",
    groups.some(r => r.url) ? " File links open the default branch now, which may have moved since the scan." : "")];
  if (!groups.length) { out.push(h("p", { class: "bd-none" }, "The map holds no repository yet.")); return out; }
  groups.forEach((r, i) => {
    const sub = [r.description, r.frameworks.length ? r.frameworks.join(", ") : null].filter(Boolean).join(" · ");
    out.push(h("section", { class: "bd-sec bd-repo", "aria-labelledby": "bd-repo-" + i },
      h("h2", { id: "bd-repo-" + i, class: "bd-repo__name" }, r.url ? ext(r.url, r.name) : r.name,
        r.kind !== "repo" ? h("span", { class: "tag" }, r.kind) : null),
      sub ? h("p", { class: "bd-repo__sub" }, sub) : null,
      r.kinds.length ? r.kinds.map(k => h("div", { class: "bd-kind" },
        h("h3", { class: "bd-h" }, edgeWord(k.kind), h("span", { class: "bd-h__n" }, String(k.edges.length))),
        h("ul", { class: "bd-edges" }, k.edges.map(edge))))
        : h("p", { class: "bd-none" }, "No edge found in its committed configuration.")));
  });
  if (g.org) out.push(h("p", { class: "bd-foot" }, "Organization ", h("span", { class: "mono" }, String(g.org)), g.generated ? ", scanned " + String(g.generated).slice(0, 10) + "." : "."));
  return out;
}
