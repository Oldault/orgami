/* The composer under the feed. Enter sends, Shift+Enter is a new line. A
   message that starts with "@<agent id or login> " is a question to that
   agent (or to that person's live agents): it wakes them in their watch.
   Anything else goes to the room's own channel, which wakes nobody. Built
   once: the draft survives every redraw of the page around it. */
import { h } from "./dom.js";
import { short } from "./feed.js";

const MAX = 2000;

/* opts: {targets() -> [{id, kind: "agent"|"person", label, note}], onSend({kind, to, text}) -> Promise} */
export function createComposer(root, opts) {
  const text = h("textarea", { id: "composer-text", class: "composer__text", rows: "1", maxlength: String(MAX),
    placeholder: "Write to the room, or @ an agent to ask it", "aria-label": "Message to the room",
    "aria-autocomplete": "list", "aria-controls": "mention-list", autocomplete: "off" });
  const hint = h("p", { class: "composer__hint", id: "composer-hint", "aria-live": "polite" });
  const err = h("p", { class: "composer__error", role: "alert" });
  const send = h("button", { type: "submit", class: "btn btn--fold composer__send" }, "Send");
  const list = h("ul", { class: "mentions", id: "mention-list", role: "listbox", "aria-label": "Agents and people", hidden: true });
  const form = h("form", { class: "composer__form" },
    h("div", { class: "composer__box" }, list, text, send),
    h("div", { class: "composer__under" }, hint, h("span", { class: "composer__keys" }, "Enter sends, Shift+Enter for a new line"), err));
  text.setAttribute("aria-describedby", "composer-hint");
  root.replaceChildren(form);

  let options = [], active = 0, mention = null, busy = false;

  /* "@tbrandt/8a41f2 rest": the target as typed, resolved against who is here */
  function resolveTarget(raw) {
    const t = raw.toLowerCase();
    const all = opts.targets();
    const exact = all.find(o => o.id.toLowerCase() === t);
    if (exact) return exact;
    const pre = all.filter(o => o.kind === "agent" && o.id.toLowerCase().startsWith(t) && t.includes("/"));
    return pre.length === 1 ? pre[0] : null;
  }
  function parse(v) {
    const m = /^@(\S+)\s+([\s\S]*)$/.exec(v);
    if (!m) return { kind: "msg", text: v.trim() };
    const target = resolveTarget(m[1]);
    if (!target) return { kind: "msg", text: v.trim() };
    return { kind: "ask", to: target.id, target, text: m[2].trim() };
  }
  function drawHint() {
    const p = parse(text.value);
    if (p.kind === "ask") {
      hint.replaceChildren(h("span", { class: "chip" },
        "Asking ", h("span", { class: p.target.kind === "agent" ? "mono" : "" }, p.target.kind === "agent" ? short(p.target.id) : p.target.id),
        p.target.kind === "agent" ? ": it gets this in its watch" : ": their live agents get this in their watch"));
    } else hint.replaceChildren();
  }
  function fit() { text.style.height = "auto"; text.style.height = Math.min(text.scrollHeight + 2, 180) + "px"; }

  /* --- the @ list --- */
  function closeList() { list.hidden = true; mention = null; text.removeAttribute("aria-activedescendant"); }
  function drawList() {
    list.replaceChildren(...options.map((o, i) => h("li", { id: "mention-" + i, role: "option", class: "mentions__item" + (i === active ? " is-active" : ""),
        "aria-selected": String(i === active), onmousedown: e => { e.preventDefault(); pick(i); } },
      h("span", { class: o.kind === "agent" ? "mono mentions__id" : "mentions__id" }, o.kind === "agent" ? short(o.id) : o.id),
      o.note ? h("span", { class: "mentions__note" }, o.note) : null)));
    list.hidden = !options.length;
    if (options.length) text.setAttribute("aria-activedescendant", "mention-" + active); else text.removeAttribute("aria-activedescendant");
  }
  function lookup() {
    const before = text.value.slice(0, text.selectionStart);
    const m = /(^|\s)@([^\s@]*)$/.exec(before);
    if (!m) return closeList();
    const q = m[2].toLowerCase();
    mention = { start: before.length - m[2].length - 1, end: text.selectionStart };
    options = opts.targets().filter(o => o.id.toLowerCase().includes(q) || (o.label || "").toLowerCase().includes(q)).slice(0, 8);
    active = 0;
    drawList();
  }
  function pick(i) {
    const o = options[i];
    if (!o || !mention) return;
    const v = text.value;
    const ins = "@" + o.id + " ";
    text.value = v.slice(0, mention.start) + ins + v.slice(mention.end);
    const caret = mention.start + ins.length;
    text.setSelectionRange(caret, caret);
    closeList(); drawHint(); fit();
    text.focus();
  }

  text.addEventListener("input", () => { err.textContent = ""; lookup(); drawHint(); fit(); });
  text.addEventListener("blur", () => setTimeout(closeList, 100));
  text.addEventListener("keydown", e => {
    if (!list.hidden && options.length) {
      if (e.key === "ArrowDown") { e.preventDefault(); active = (active + 1) % options.length; drawList(); return; }
      if (e.key === "ArrowUp") { e.preventDefault(); active = (active - 1 + options.length) % options.length; drawList(); return; }
      if (e.key === "Enter" || e.key === "Tab") { e.preventDefault(); pick(active); return; }
      if (e.key === "Escape") { e.preventDefault(); e.stopPropagation(); closeList(); return; }
    }
    if (e.key === "Enter" && !e.shiftKey && !e.isComposing) { e.preventDefault(); form.requestSubmit(); }
  });
  form.addEventListener("submit", async e => {
    e.preventDefault();
    if (busy) return;
    const v = text.value;
    const p = parse(v);
    if (!p.text) { err.textContent = p.kind === "ask" ? "Write the question after the name." : ""; text.focus(); return; }
    busy = true; send.disabled = true; text.readOnly = true; send.textContent = "Sending"; err.textContent = "";
    try {
      await opts.onSend(p);
      text.value = ""; drawHint(); fit();
    } catch (x) {
      err.textContent = x.message || "Not sent. Try again.";
    } finally {
      busy = false; send.disabled = false; text.readOnly = false; send.textContent = "Send";
      text.focus();
    }
  });

  return {
    focus() { text.focus(); },
    insert(s) { text.value = s + text.value; text.focus(); text.setSelectionRange(s.length, s.length); drawHint(); fit(); },
  };
}
