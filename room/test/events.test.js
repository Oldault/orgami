import { test } from "node:test";
import assert from "node:assert/strict";
import { validateEvent, cut, agentOwnedBy, isAgentId, isoSeconds, TEXT_MAX, PATHS_MAX } from "../src/logic/events.js";

const AGENT = { login: "Oldault", agent: true, person: false };
const PERSON = { login: "alice", agent: false, person: true };
const DEV = { login: "alice", agent: true, person: true };
const me = { id: "Oldault/ee8c87c9", machine: "fugaku" };

test("a files event keeps the contract's fields and drops the rest", () => {
  const { event, error } = validateEvent({
    kind: "files",
    agent: me,
    data: { repo: "mileszone", branch: "feat/x", paths: ["./engine/src/runtime.ts", "engine/src/runtime.ts", "a.ts"], diff: "secret" },
  }, AGENT);
  assert.equal(error, undefined);
  assert.deepEqual(event, {
    kind: "files",
    agent: { id: "Oldault/ee8c87c9", login: "Oldault", machine: "fugaku" },
    data: { repo: "mileszone", branch: "feat/x", paths: ["engine/src/runtime.ts", "a.ts"] },
  });
});

test("text is cut to 2,000 characters and paths to 300 entries", () => {
  const long = "x".repeat(5000);
  const paths = Array.from({ length: 400 }, (_, i) => `f${i}.ts`);
  const a = validateEvent({ kind: "intent", agent: me, data: { text: long } }, AGENT).event;
  assert.equal(a.data.text.length, TEXT_MAX);
  const b = validateEvent({ kind: "files", agent: me, data: { repo: "r", paths } }, AGENT).event;
  assert.equal(b.data.paths.length, PATHS_MAX);
  assert.equal(b.data.paths[299], "f299.ts");
});

test("cut never leaves half a surrogate pair", () => {
  const s = "a".repeat(1999) + "\u{1F600}";
  const c = cut(s);
  assert.equal(c.length, 1999);
  assert.equal(cut("short"), "short");
});

test("session.start keeps only the basename of cwd", () => {
  const { event } = validateEvent({ kind: "session.start", agent: me, data: { repo: "r", cwd: "/home/simon/Documents/mileszone/" } }, AGENT);
  assert.equal(event.data.cwd, "mileszone");
});

test("an agent id must start with the token's login", () => {
  const r = validateEvent({ kind: "intent", agent: { id: "mallory/12345678" }, data: { text: "hi" } }, AGENT);
  assert.equal(r.status, 403);
  assert.match(r.error, /must start with "Oldault\/"/);
});

test("the agent id prefix is case-insensitive and rewritten to the token's casing", () => {
  const { event } = validateEvent({ kind: "intent", agent: { id: "oldault/ee8c87c9" }, data: { text: "hi" } }, AGENT);
  assert.equal(event.agent.id, "Oldault/ee8c87c9");
  assert.equal(agentOwnedBy("OLDAULT/abc", "Oldault"), "Oldault/abc");
  assert.equal(agentOwnedBy("Oldaultx/abc", "Oldault"), null);
  assert.equal(agentOwnedBy("Oldault", "Oldault"), null);
});

test("agent ids are <login>/<session> with no spaces or extra slashes", () => {
  assert.equal(isAgentId("a/b"), true);
  assert.equal(isAgentId("a/b/c"), false);
  assert.equal(isAgentId("/b"), false);
  assert.equal(isAgentId("a/"), false);
  assert.equal(isAgentId("a/b c"), false);
  assert.equal(isAgentId("a\n/b"), false);
});

test("thread.open and thread.update are the room's own", () => {
  for (const kind of ["thread.open", "thread.update"]) {
    const r = validateEvent({ kind, agent: me, data: { thread: "t1" } }, AGENT);
    assert.equal(r.status, 400);
    assert.match(r.error, /written by the room itself/);
  }
});

test("unknown kinds and non-objects are refused with what to send", () => {
  assert.match(validateEvent({ kind: "nope", agent: me }, AGENT).error, /unknown kind "nope"/);
  assert.equal(validateEvent(null, AGENT).status, 400);
  assert.equal(validateEvent([1], AGENT).status, 400);
  assert.equal(validateEvent({ kind: "intent", agent: me, data: [1] }, AGENT).status, 400);
});

test("a person sends msg, ask and thread.resolve only, as by: login", () => {
  const ok = validateEvent({ kind: "msg", data: { thread: "t1", text: "you go first" } }, PERSON);
  assert.deepEqual(ok.event, { kind: "msg", agent: null, data: { thread: "t1", text: "you go first" }, by: "alice" });
  const r = validateEvent({ kind: "files", data: { repo: "r", paths: [] } }, PERSON);
  assert.equal(r.status, 400);
  const asAgent = validateEvent({ kind: "msg", agent: { id: "alice/1" }, data: { thread: "t1", text: "x" } }, PERSON);
  assert.equal(asAgent.status, 403);
});

test("a person may ask, about a seq, as by: login", () => {
  const ok = validateEvent({ kind: "ask", data: { to: "bob/2", text: "rebase now?", reply_to: 7 } }, PERSON);
  assert.deepEqual(ok.event, { kind: "ask", agent: null, data: { to: "bob/2", text: "rebase now?", reply_to: 7 }, by: "alice" });
  assert.equal(validateEvent({ kind: "intent", data: { text: "x" } }, PERSON).status, 400);
});

test("the room channel is a thread id like any other to validation", () => {
  assert.ok(validateEvent({ kind: "msg", data: { thread: "room", text: "standup in five" } }, PERSON).event);
});

test("a token without agent is told to send one", () => {
  const r = validateEvent({ kind: "intent", data: { text: "x" } }, AGENT);
  assert.equal(r.status, 400);
  assert.match(r.error, /Oldault\/<session>/);
});

test("the dev identity can post both ways", () => {
  assert.ok(validateEvent({ kind: "msg", data: { thread: "t1", text: "x" } }, DEV).event);
  assert.ok(validateEvent({ kind: "intent", agent: { id: "alice/1" }, data: { text: "x" } }, DEV).event);
});

test("required fields and types are checked per kind", () => {
  const bad = [
    ["files", { repo: "r" }, /paths is required/],
    ["files", { paths: [] }, /repo is required/],
    ["files", { repo: "r", paths: "a.ts" }, /array/],
    ["commit", { repo: "r", sha: "zz" }, /hex commit sha/],
    ["pr", { repo: "r", number: 0 }, /positive integer/],
    ["pr", { repo: "r", number: 3, url: "javascript:alert(1)" }, /http or https/],
    ["pr", { repo: "r", number: 3, draft: "yes" }, /true or false/],
    ["status", { state: "sleeping" }, /one of working/],
    ["msg", { thread: "t 1", text: "x" }, /thread id/],
    ["msg", { thread: "t1" }, /text is required/],
    ["ask", { to: "not a login!", text: "x" }, /agent id .* or a GitHub login/],
    ["thread.resolve", { thread: "t1", outcome: "ok", links: ["ftp://x"] }, /http or https/],
    ["intent", { text: 42 }, /must be a string/],
  ];
  for (const [kind, data, re] of bad) {
    const r = validateEvent({ kind, agent: me, data }, AGENT);
    assert.equal(r.status, 400, `${kind} ${JSON.stringify(data)}`);
    assert.match(r.error, re);
  }
});

test("a resolve keeps up to 20 links, a commit sha is lower-cased", () => {
  const links = Array.from({ length: 30 }, (_, i) => `https://github.com/o/r/pull/${i}`);
  const r = validateEvent({ kind: "thread.resolve", agent: me, data: { thread: "t1", outcome: "A first", links } }, AGENT);
  assert.equal(r.event.data.links.length, 20);
  const c = validateEvent({ kind: "commit", agent: me, data: { repo: "r", sha: "ABCDEF1", paths: ["a"] } }, AGENT);
  assert.equal(c.event.data.sha, "abcdef1");
});

test("session.end carries an empty data object", () => {
  const r = validateEvent({ kind: "session.end", agent: me, data: { anything: 1 } }, AGENT);
  assert.deepEqual(r.event.data, {});
});

test("at is ISO 8601 UTC to the second", () => {
  assert.equal(isoSeconds(Date.UTC(2026, 11, 11, 10, 40, 0, 789)), "2026-12-11T10:40:00Z");
});
