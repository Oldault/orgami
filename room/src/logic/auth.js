// Who is asking: members, agent tokens, signed cookies. WebCrypto only, so the
// same code runs in the Worker and under `node --test`.

import { LOGIN_RE } from "./events.js";

export const SESSION_COOKIE = "__Host-orgami-room";
export const STATE_COOKIE = "__Host-orgami-room-state";
export const SESSION_TTL_S = 7 * 24 * 3600;
export const STATE_TTL_S = 600;
// Agent tokens carry a prefix so a secret screen (lib/secrets.tsv) and anyone
// reading a leaked log can tell what they are.
export const TOKEN_PREFIX = "orgami_room_";

const enc = new TextEncoder();

export function b64url(bytes) {
  let s = "";
  for (const b of bytes) s += String.fromCharCode(b);
  return btoa(s).replace(/\+/g, "-").replace(/\//g, "_").replace(/=+$/, "");
}

export function fromB64url(str) {
  const s = atob(str.replace(/-/g, "+").replace(/_/g, "/"));
  return Uint8Array.from(s, (c) => c.charCodeAt(0));
}

export function hex(bytes) {
  return [...bytes].map((b) => b.toString(16).padStart(2, "0")).join("");
}

export function randomId(bytes = 6) {
  return hex(crypto.getRandomValues(new Uint8Array(bytes)));
}

export function newToken() {
  return TOKEN_PREFIX + b64url(crypto.getRandomValues(new Uint8Array(32)));
}

// Tokens are 256 random bits, so a plain SHA-256 is enough: there is nothing
// to brute-force that a slow hash would protect.
export async function hashToken(token) {
  return hex(new Uint8Array(await crypto.subtle.digest("SHA-256", enc.encode(token))));
}

export function parseMembers(spec) {
  return String(spec ?? "")
    .split(",")
    .map((s) => s.trim())
    .filter((s) => LOGIN_RE.test(s));
}

// The member's login as ROOM_MEMBERS spells it, or null. GitHub logins are
// case-insensitive.
export function memberLogin(members, login) {
  if (typeof login !== "string") return null;
  const l = login.toLowerCase();
  return members.find((m) => m.toLowerCase() === l) ?? null;
}

async function hmacKey(secret) {
  return crypto.subtle.importKey("raw", enc.encode(secret), { name: "HMAC", hash: "SHA-256" }, false, ["sign", "verify"]);
}

// "<payload>.<signature>", payload = base64url JSON {l: login, e: expiry in
// epoch seconds}. The expiry is inside the signature, so a stolen cookie dies
// on time even if the browser would keep it.
export async function signSession(login, secret, nowS, ttlS = SESSION_TTL_S) {
  const payload = b64url(enc.encode(JSON.stringify({ l: login, e: nowS + ttlS })));
  const sig = new Uint8Array(await crypto.subtle.sign("HMAC", await hmacKey(secret), enc.encode(payload)));
  return `${payload}.${b64url(sig)}`;
}

// The login, or null when the cookie is malformed, forged or expired.
export async function verifySession(value, secret, nowS) {
  if (typeof value !== "string") return null;
  const dot = value.indexOf(".");
  if (dot < 1) return null;
  const payload = value.slice(0, dot);
  let sig;
  let body;
  try {
    sig = fromB64url(value.slice(dot + 1));
    body = JSON.parse(new TextDecoder().decode(fromB64url(payload)));
  } catch {
    return null;
  }
  // verify() compares in constant time; comparing strings here would not.
  const ok = await crypto.subtle.verify("HMAC", await hmacKey(secret), sig, enc.encode(payload));
  if (!ok || typeof body?.l !== "string" || typeof body?.e !== "number") return null;
  if (body.e <= nowS) return null;
  return body.l;
}

export function parseCookies(header) {
  const out = {};
  for (const part of String(header ?? "").split(";")) {
    const i = part.indexOf("=");
    if (i < 0) continue;
    const k = part.slice(0, i).trim();
    if (k && !(k in out)) out[k] = part.slice(i + 1).trim();
  }
  return out;
}

export function cookie(name, value, maxAge) {
  // __Host- cookies must be Secure, Path=/ and carry no Domain; browsers treat
  // http://localhost as secure, so `wrangler dev` still works.
  return `${name}=${value}; Path=/; HttpOnly; Secure; SameSite=Lax; Max-Age=${maxAge}`;
}

export function bearer(header) {
  const m = /^Bearer\s+(\S+)$/i.exec(header ?? "");
  return m ? m[1] : null;
}

// ROOM_DEV is honoured only on a loopback host: a deploy that set it by mistake
// still refuses a forged X-Orgami-Login from the internet.
export function isLoopback(hostname) {
  return hostname === "localhost" || hostname === "127.0.0.1" || hostname === "[::1]" || hostname === "::1";
}

// A cookie-authenticated write must come from the room's own page. Browsers
// send Origin on every POST and DELETE; a missing one is refused too.
export function sameOrigin(originHeader, requestUrl) {
  return typeof originHeader === "string" && originHeader === new URL(requestUrl).origin;
}
