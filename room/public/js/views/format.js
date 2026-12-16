/* The boards' pure half: tabs, ages and staleness, the trunk line, evidence
   links, the map's grouping, note filtering and a small markdown reader. No
   DOM here, so node tests every rule the views draw. */
import { isWeb } from "../dom.js";

export const TABS = [
  { id: "floor", label: "Floor" },
  { id: "now", label: "In flight" },
  { id: "map", label: "Map" },
  { id: "notes", label: "Notes" },
  { id: "report", label: "Report" },
];
export const KINDS = ["now", "map", "notes", "report"];

/* Work in flight moves by the hour; the map, the notes and the report by the
   day. Past this a board says it is stale, in words. */
// The map and the report are made weekly (the timer runs on Fridays) and the
// notes board is as old as its newest note, so a day would mark them stale most
// of the week; eight days is the weekly cadence plus a machine that was off.
export const STALE_MS = { now: 3600e3, map: 8 * 86400e3, notes: 8 * 86400e3, report: 8 * 86400e3 };
const STALE_WORDS = { now: "more than an hour old, so it may not be what is in flight now", map: "more than a week old", notes: "more than a week old", report: "more than a week old" };

/* A board the room does not hold is null and its tab is not drawn. With no
   board at all there is no tab bar: the floor is the page, as before. */
export function visibleTabs(boards) {
  const have = KINDS.filter(k => boards && boards[k] && typeof boards[k] === "object");
  return have.length ? TABS.filter(t => t.id === "floor" || have.includes(t.id)) : [];
}

export function tabFromHash(hash, tabs) {
  const id = String(hash || "").replace(/^#/, "");
  return tabs.some(t => t.id === id) ? id : "floor";
}

export function agoText(ms) {
  const m = Math.max(0, Math.floor(ms / 60000));
  if (m < 1) return "under a minute ago";
  if (m < 60) return m + " min ago";
  const h = Math.floor(m / 60);
  if (h < 48) return h + " h ago";
  return Math.floor(h / 24) + " days ago";
}

/* {stale, text} for the line every board carries. `when` formats the
   generation time for the reader; tests pass a fixed one. */
export function ageLine(b, kind, now, when) {
  const t = Date.parse(b && b.generated);
  const by = b && typeof b.by === "string" && b.by ? b.by : "an unknown sender";
  if (Number.isNaN(t)) return { stale: true, text: `From ${by}, with no generation time: how old this is cannot be told.` };
  const stale = now - t > STALE_MS[kind];
  const head = `as of ${when(t, now)}, ${agoText(now - t)}, from ${by}`;
  return { stale, text: stale ? `Stale: ${head}. It is ${STALE_WORDS[kind]}.` : head[0].toUpperCase() + head.slice(1) + "." };
}

const sha7 = s => typeof s === "string" && s ? s.slice(0, 7) : "?";
const plural = (n, one, many) => n + " " + (n === 1 ? one : many);
const label = x => typeof x === "string" ? x : x && typeof x.name === "string" ? x.name : JSON.stringify(x);

/* The trunk line, worded as `orgami now` words it (lib/now.jq _now_trunk_text). */
export function trunkText(t) {
  const failing = Array.isArray(t.failing) && t.failing.length ? " · failing: " + t.failing.map(label).join(", ") : "";
  const read = Number(t.read) || 0;
  const flips = Number(t.flips) >= 2 ? ` · changed state ${t.flips} times in the last ${read} commits read` : "";
  const head = sha7(t.head && t.head.sha);
  let s;
  if (t.state === "green") s = `green at ${head}`;
  else if (t.state === "running") s = `running at ${head}`;
  else if (t.state === "red") {
    if (t.deploy === true) s = `deploy red at ${sha7((t.first_red && t.first_red.sha) || (t.head && t.head.sha))}${failing}`;
    else if (!t.last_green) s = `red for all ${read} first-parent commits read${failing}`;
    else {
      const fr = t.first_red || {};
      const u = Number(t.unchecked_between) || 0;
      s = `red: first red ${sha7(fr.sha)}`
        + (fr.pr != null ? ` (#${fr.pr}${t.merged_by_name ? ", merged by " + t.merged_by_name : ""})` : "")
        + ` after last green ${sha7(t.last_green.sha)}`
        + (u > 0 ? ", " + plural(u, "unchecked commit", "unchecked commits") + " between" : "")
        + failing;
    }
  } else if (t.state === "no-ci") s = `no CI reported on GitHub: none of the ${read} commits read carries a check or a status, so trunk health cannot be read`;
  else s = `unknown at ${head}: no settled check in the ${read} commits read`;
  return s + flips;
}

/* Evidence as a link: a URL stays itself, a `path:line` becomes a GitHub blob
   link only when the graph gives the repository's own github.com URL. The
   line is the one the scan read; HEAD may have moved since. Anything else
   stays text. */
export function evidenceHref(ev, repoUrl) {
  const e = typeof ev === "string" ? ev.trim() : "";
  if (!e) return null;
  if (/^https?:/i.test(e)) return isWeb(e) ? e : null;
  const base = typeof repoUrl === "string" ? repoUrl.trim().replace(/\/+$/, "") : "";
  if (!/^https:\/\/github\.com\/[A-Za-z0-9._-]+\/[A-Za-z0-9._-]+$/.test(base)) return null;
  const m = /^([^\s:#?]+?)(?::(\d+)(?:-(\d+))?)?$/.exec(e);
  if (!m || m[1].startsWith("/") || m[1].split("/").some(p => p === ".." || p === "")) return null;
  const path = m[1].split("/").map(encodeURIComponent).join("/");
  return `${base}/blob/HEAD/${path}` + (m[2] ? `#L${m[2]}` + (m[3] ? `-L${m[3]}` : "") : "");
}

const EDGE_ORDER = ["calls", "depends-on", "deploys-to", "reaches", "uses", "written-in"];
const EDGE_WORDS = { calls: "Calls", "depends-on": "Depends on", "deploys-to": "Deploys to", reaches: "Reaches", uses: "Uses", "written-in": "Written in" };
export const edgeWord = k => EDGE_WORDS[k] || String(k || "related").replace(/-/g, " ").replace(/^./, c => c.toUpperCase());

/* The graph as reading order: one entry per node that has edges (repos
   first), its edges by kind, each with the target's name and its evidence. */
export function mapModel(data) {
  const g = (data && data.graph) || {};
  const repos = Array.isArray(data && data.repos) ? data.repos : [];
  const nodes = new Map((Array.isArray(g.nodes) ? g.nodes : []).filter(n => n && n.id).map(n => [n.id, n]));
  const info = new Map(repos.filter(r => r && r.name).map(r => [r.name, r]));
  const node = id => nodes.get(id) || { id, kind: String(id).split(":")[0], name: String(id).replace(/^[^:]*:/, ""), meta: {} };
  const groups = new Map();
  const group = n => {
    if (!groups.has(n.id)) {
      const r = n.kind === "repo" ? info.get(n.name) : null;
      const meta = { ...((r && r.meta) || {}), ...(n.meta || {}) };
      groups.set(n.id, { id: n.id, kind: n.kind, name: n.name, url: isWeb(meta.url) ? meta.url : null, description: meta.description || null,
        frameworks: (r && Array.isArray(r.frameworks)) ? r.frameworks : [], kinds: new Map() });
    }
    return groups.get(n.id);
  };
  for (const n of nodes.values()) if (n.kind === "repo") group(n);
  for (const e of Array.isArray(g.edges) ? g.edges : []) {
    if (!e || !e.from || !e.to) continue;
    const from = group(node(e.from)), to = node(e.to);
    if (!from.kinds.has(e.kind)) from.kinds.set(e.kind, []);
    from.kinds.get(e.kind).push({ to: to.name, toKind: to.kind, evidence: typeof e.evidence === "string" ? e.evidence : "", href: evidenceHref(e.evidence, from.url) });
  }
  const rank = k => { const i = EDGE_ORDER.indexOf(k); return i < 0 ? EDGE_ORDER.length : i; };
  return [...groups.values()]
    .sort((a, b) => (a.kind === "repo" ? 0 : 1) - (b.kind === "repo" ? 0 : 1) || String(a.name).localeCompare(String(b.name)))
    .map(gr => ({ ...gr, kinds: [...gr.kinds.entries()].sort((a, b) => rank(a[0]) - rank(b[0]) || String(a[0]).localeCompare(String(b[0])))
      .map(([kind, edges]) => ({ kind, edges: edges.sort((a, b) => String(a.to).localeCompare(String(b.to))) })) }));
}

/* --- notes ---------------------------------------------------------------- */
export const noteDate = d => { const s = String(d || ""); return /^\d{4}-\d{2}-\d{2}/.test(s) ? s.slice(0, 10) : s; };

export function noteTags(notes) {
  const n = new Map();
  for (const note of notes) for (const t of Array.isArray(note.tags) ? note.tags : []) n.set(t, (n.get(t) || 0) + 1);
  return [...n.entries()].sort((a, b) => b[1] - a[1] || String(a[0]).localeCompare(String(b[0]))).map(([tag, count]) => ({ tag, count }));
}

/* Every word of the query must appear somewhere in the note; a tag, when
   chosen, must be one of its tags. */
export function filterNotes(notes, q, tag) {
  const words = String(q || "").toLowerCase().split(/\s+/).filter(Boolean);
  return notes.filter(n => {
    const tags = Array.isArray(n.tags) ? n.tags : [];
    if (tag && !tags.includes(tag)) return false;
    const hay = [n.body, n.topic, n.repo, n.author, ...tags].filter(x => x != null).join("\n").toLowerCase();
    return words.every(w => hay.includes(w));
  });
}

/* --- markdown --------------------------------------------------------------
   The subset a weekly report uses: headings, paragraphs, lists, quotes,
   fenced code, rules, and inline bold, italic, code and links. The result is
   data the report view turns into nodes; nothing here is ever HTML. A link
   keeps an href only when it is https; otherwise its words stay, unlinked. */
const INLINE = /`([^`\n]+)`|\[([^\]\n]+)\]\(\s*([^)\s]+)(?:\s+"[^"\n]*")?\s*\)|\*\*(?=\S)(.+?)\*\*|__(?=\S)(.+?)__|\*(?=[^\s*])(.+?)\*|(?<![A-Za-z0-9])_(?=[^\s_])(.+?)_(?![A-Za-z0-9])|(https:\/\/[^\s<>]*[^\s<>.,;:!?)\]'"*_])/g;

export function inline(src, inLink = false) {
  const s = String(src == null ? "" : src);
  const out = [];
  const rx = new RegExp(INLINE.source, "g");
  let last = 0, m;
  const text = v => { if (!v) return; const p = out[out.length - 1]; if (p && p.t === "text") p.v += v; else out.push({ t: "text", v }); };
  while ((m = rx.exec(s))) {
    text(s.slice(last, m.index));
    if (m[1] != null) out.push({ t: "code", v: m[1] });
    else if (m[2] != null) {
      if (inLink) text(m[0]);
      else out.push({ t: "link", href: isWeb(m[3]) ? m[3] : null, kids: inline(m[2], true) });
    }
    else if (m[4] != null || m[5] != null) out.push({ t: "strong", kids: inline(m[4] ?? m[5], inLink) });
    else if (m[6] != null || m[7] != null) out.push({ t: "em", kids: inline(m[6] ?? m[7], inLink) });
    else if (m[8] != null) { if (inLink) text(m[8]); else out.push({ t: "link", href: m[8], kids: [{ t: "text", v: m[8] }] }); }
    last = rx.lastIndex;
  }
  text(s.slice(last));
  return out;
}

export function parseMarkdown(md) {
  const lines = String(md == null ? "" : md).replace(/\r\n?/g, "\n").split("\n");
  const blocks = [];
  let para = null, list = null, quote = null;
  const flush = () => {
    if (para) blocks.push({ type: "p", kids: inline(para.join(" ")) });
    if (quote) blocks.push({ type: "quote", kids: inline(quote.join(" ")) });
    if (list) blocks.push({ type: list.ordered ? "ol" : "ul", items: list.items.map(i => inline(i)) });
    para = list = quote = null;
  };
  for (let i = 0; i < lines.length; i++) {
    const line = lines[i];
    let m;
    if (/^\s*```/.test(line)) {
      flush();
      const code = [];
      for (i++; i < lines.length && !/^\s*```/.test(lines[i]); i++) code.push(lines[i]);
      blocks.push({ type: "code", text: code.join("\n") });
      continue;
    }
    if (!line.trim()) { flush(); continue; }
    if ((m = /^\s{0,3}(#{1,6})\s+(.*?)\s*#*\s*$/.exec(line))) { flush(); blocks.push({ type: "h", level: m[1].length, kids: inline(m[2]) }); continue; }
    if (/^\s{0,3}([-*_])(\s*\1){2,}\s*$/.test(line)) { flush(); blocks.push({ type: "hr" }); continue; }
    if ((m = /^\s*>\s?(.*)$/.exec(line))) { if (!quote) { flush(); quote = []; } quote.push(m[1]); continue; }
    const ul = /^\s*[-*+]\s+(.*)$/.exec(line), ol = /^\s*\d+[.)]\s+(.*)$/.exec(line);
    if (ul || ol) {
      const ordered = !!ol;
      if (!list || list.ordered !== ordered) { flush(); list = { ordered, items: [] }; }
      list.items.push((ul || ol)[1]);
      continue;
    }
    if (list && /^\s+\S/.test(line)) { list.items[list.items.length - 1] += " " + line.trim(); continue; }
    if (!para) { flush(); para = []; }
    para.push(line.trim());
  }
  flush();
  return blocks;
}
