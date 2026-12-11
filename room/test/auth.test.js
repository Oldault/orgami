import { test } from "node:test";
import assert from "node:assert/strict";
import {
  hashToken, newToken, TOKEN_PREFIX, signSession, verifySession, parseMembers, memberLogin,
  parseCookies, cookie, bearer, isLoopback, sameOrigin, b64url, fromB64url, SESSION_COOKIE,
} from "../src/logic/auth.js";

const SECRET = "x".repeat(64);
const NOW = 1_800_000_000;

test("token hashing is SHA-256 hex", async () => {
  assert.equal(await hashToken("abc"), "ba7816bf8f01cfea414140de5dae2223b00361a396177a9cb410ff61f20015ad");
});

test("new tokens are prefixed, long and different each time", () => {
  const a = newToken();
  const b = newToken();
  assert.ok(a.startsWith(TOKEN_PREFIX));
  assert.equal(a.length, TOKEN_PREFIX.length + 43);
  assert.notEqual(a, b);
  assert.match(a, /^[A-Za-z0-9_-]+$/);
});

test("a signed session verifies and returns the login", async () => {
  const c = await signSession("alice", SECRET, NOW);
  assert.equal(await verifySession(c, SECRET, NOW + 60), "alice");
});

test("a session expires", async () => {
  const c = await signSession("alice", SECRET, NOW, 100);
  assert.equal(await verifySession(c, SECRET, NOW + 99), "alice");
  assert.equal(await verifySession(c, SECRET, NOW + 100), null);
});

test("a session signed with another secret, or edited, is refused", async () => {
  const c = await signSession("alice", SECRET, NOW);
  assert.equal(await verifySession(c, "y".repeat(64), NOW), null);
  const [payload, sig] = c.split(".");
  const forged = b64url(new TextEncoder().encode(JSON.stringify({ l: "mallory", e: NOW + 9999 })));
  assert.equal(await verifySession(`${forged}.${sig}`, SECRET, NOW), null);
  assert.equal(await verifySession(`${payload}.`, SECRET, NOW), null);
  assert.equal(await verifySession("garbage", SECRET, NOW), null);
  assert.equal(await verifySession("!!.!!", SECRET, NOW), null);
  assert.equal(await verifySession(undefined, SECRET, NOW), null);
});

test("base64url round-trips", () => {
  const bytes = Uint8Array.from([0, 250, 251, 252, 253, 254, 255]);
  assert.deepEqual(fromB64url(b64url(bytes)), bytes);
});

test("members are a comma list of logins, matched without case", () => {
  const m = parseMembers(" Oldault, bob ,, not a login ,");
  assert.deepEqual(m, ["Oldault", "bob"]);
  assert.equal(memberLogin(m, "oldault"), "Oldault");
  assert.equal(memberLogin(m, "carol"), null);
  assert.equal(memberLogin([], "bob"), null);
  assert.deepEqual(parseMembers(undefined), []);
});

test("cookies parse and are written HttpOnly, Secure, SameSite=Lax", () => {
  assert.deepEqual(parseCookies("a=1; b=x.y=z ; a=2"), { a: "1", b: "x.y=z" });
  const c = cookie(SESSION_COOKIE, "v", 60);
  assert.match(c, /^__Host-orgami-room=v; Path=\/; HttpOnly; Secure; SameSite=Lax; Max-Age=60$/);
});

test("bearer, loopback and origin checks", () => {
  assert.equal(bearer("Bearer abc"), "abc");
  assert.equal(bearer("bearer abc"), "abc");
  assert.equal(bearer("Basic abc"), null);
  assert.equal(bearer("Bearer"), null);
  assert.equal(isLoopback("localhost"), true);
  assert.equal(isLoopback("127.0.0.1"), true);
  assert.equal(isLoopback("room.example.workers.dev"), false);
  assert.equal(sameOrigin("https://r.dev", "https://r.dev/api/events"), true);
  assert.equal(sameOrigin("https://evil.dev", "https://r.dev/api/events"), false);
  assert.equal(sameOrigin(null, "https://r.dev/api/events"), false);
});
