/* The weekly report: its markdown read by format.js into blocks and built
   here node by node. No string of it is ever parsed as HTML. */
import { h, isWeb, ext } from "../dom.js";
import { parseMarkdown } from "./format.js";

function inl(tokens) {
  return tokens.map(t => {
    if (t.t === "text") return t.v;
    if (t.t === "code") return h("code", {}, t.v);
    if (t.t === "strong") return h("strong", {}, inl(t.kids));
    if (t.t === "em") return h("em", {}, inl(t.kids));
    if (t.t === "link") return t.href && isWeb(t.href) ? h("a", { href: t.href, target: "_blank", rel: "noopener noreferrer" }, inl(t.kids)) : inl(t.kids);
    return null;
  });
}

function block(b) {
  if (b.type === "h") return h("h" + Math.min(6, b.level + 1), { class: "md-h md-h" + b.level }, inl(b.kids));
  if (b.type === "p") return h("p", {}, inl(b.kids));
  if (b.type === "quote") return h("blockquote", {}, inl(b.kids));
  if (b.type === "ul" || b.type === "ol") return h(b.type, {}, b.items.map(i => h("li", {}, inl(i))));
  if (b.type === "code") return h("pre", {}, h("code", {}, b.text));
  if (b.type === "hr") return h("hr");
  return null;
}

export function renderReport(data) {
  const d = data || {};
  const blocks = parseMarkdown(typeof d.markdown === "string" ? d.markdown : "");
  return [
    d.week || isWeb(d.url) ? h("p", { class: "bd-lede" }, d.week ? "Week " + d.week + "." : "", isWeb(d.url) ? [" Also published at ", ext(d.url, d.url.replace(/^https:\/\//, ""))] : null) : null,
    blocks.length ? h("div", { class: "md" }, blocks.map(block)) : h("p", { class: "bd-none" }, "The report came with no text."),
  ];
}
