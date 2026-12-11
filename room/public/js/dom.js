/* Tiny DOM helpers, shared by every part of the floor. Everything the room
   says (intents, messages, subjects, paths) reaches the page through
   textContent, never innerHTML: it is another session's words, drawn as text. */

/* Only web links become hrefs; anything else (javascript:, data:) is dropped,
   the same rule lib/web/00-shell.js applies. */
export const isWeb = url => typeof url === "string" && /^https:\/\/[^\s]+$/i.test(url.trim());
const safeAttr = (k, v) => (k !== "href" && k !== "src") || /^(https?:\/\/|#|\/|\?)/i.test(String(v).trim());

export function h(tag, attrs, ...kids) {
  const el = tag === "svg" || tag === "line" || tag === "g" || tag === "path" || tag === "circle" || tag === "rect"
    ? document.createElementNS("http://www.w3.org/2000/svg", tag)
    : document.createElement(tag);
  if (attrs) {
    for (const [k, v] of Object.entries(attrs)) {
      if (v == null || v === false) continue;
      if (!safeAttr(k, v)) continue;
      if (k === "class") el.setAttribute("class", v);
      else if (k === "text") el.textContent = v;
      else if (k.startsWith("on") && typeof v === "function") el.addEventListener(k.slice(2), v);
      else if (k === "dataset") Object.assign(el.dataset, v);
      else if (k === "style" && typeof v === "object") for (const [p, x] of Object.entries(v)) el.style.setProperty(p, x);
      else el.setAttribute(k, v === true ? "" : v);
    }
  }
  append(el, kids);
  return el;
}

export function append(el, kids) {
  for (const k of kids) {
    if (k == null || k === false) continue;
    if (Array.isArray(k)) { append(el, k); continue; }
    el.append(k instanceof Node ? k : document.createTextNode(String(k)));
  }
  return el;
}

/* A link when the URL is a web link, plain text otherwise: never an anchor
   that looks clickable and goes nowhere. */
export function ext(url, text, cls) {
  return isWeb(url)
    ? h("a", { href: url, target: "_blank", rel: "noopener noreferrer", class: cls || null }, text)
    : h("span", { class: cls || null }, text);
}

export const $ = (sel, root = document) => root.querySelector(sel);

/* --- time ------------------------------------------------------------- */
export const ms = iso => { const t = Date.parse(iso); return Number.isNaN(t) ? null : t; };

const clockFmt = new Intl.DateTimeFormat(undefined, { hour: "2-digit", minute: "2-digit", second: "2-digit", hour12: false });
const shortFmt = new Intl.DateTimeFormat(undefined, { hour: "2-digit", minute: "2-digit", hour12: false });
const dayFmt = new Intl.DateTimeFormat(undefined, { day: "numeric", month: "short" });
export const clock = t => t == null ? "" : clockFmt.format(t);
export const hm = t => t == null ? "" : shortFmt.format(t);
export const dayOf = t => t == null ? "" : dayFmt.format(t);

/* "12s", "4m", "2h", "3d": how long ago, on the clock the floor is drawn at
   (the reader's in live, the replay's when scrubbing). */
export function ago(t, now) {
  if (t == null || now == null) return "";
  const s = Math.max(0, Math.round((now - t) / 1000));
  if (s < 60) return s + "s";
  if (s < 3600) return Math.floor(s / 60) + "m";
  if (s < 86400) return Math.floor(s / 3600) + "h";
  return Math.floor(s / 86400) + "d";
}

export const sha7 = s => String(s || "").slice(0, 7);

/* "engine/src/runtime.ts" -> ["engine/src/", "runtime.ts"] */
export function splitPath(p) {
  const s = String(p || "");
  const i = s.lastIndexOf("/");
  return i < 0 ? ["", s] : [s.slice(0, i + 1), s.slice(i + 1)];
}

export function pathEl(p, cls) {
  const [dir, base] = splitPath(p);
  return h("span", { class: "path " + (cls || ""), title: p },
    dir ? h("span", { class: "path__dir" }, dir) : null,
    h("span", { class: "path__base" }, base));
}

export const reducedMotion = () => matchMedia("(prefers-reduced-motion: reduce)").matches;
