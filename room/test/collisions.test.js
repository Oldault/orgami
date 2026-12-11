import { test } from "node:test";
import assert from "node:assert/strict";
import { compileHot, isHot, pairKey, planCollisions, sharedPaths, subjectFor, DEFAULT_HOT } from "../src/logic/collisions.js";
import { foldLane, LIVE_MS } from "../src/logic/lanes.js";

const T0 = Date.UTC(2026, 11, 11, 10, 0, 0);
const at = (ms) => new Date(ms).toISOString().replace(".000Z", "Z");
const hot = compileHot(DEFAULT_HOT);

// A lane for agent `id` that has said these events, all at time `ms`.
function lane(id, events, ms = T0) {
  const agent = { id, login: id.split("/")[0] };
  return events.reduce((l, [kind, data], i) => foldLane(l, { seq: i + 1, at: at(ms), kind, agent, data }), null);
}
const files = (repo, ...paths) => ["files", { repo, paths }];
const start = ["session.start", { repo: "r" }];

test("hot globs match like .gitignore lines", () => {
  assert.equal(isHot("package-lock.json", hot), true);
  assert.equal(isHot("web/package-lock.json", hot), true);
  assert.equal(isHot("yarn.lock", hot), true);
  assert.equal(isHot("deep/dir/Cargo.lock", hot), true);
  assert.equal(isHot("lockfile.ts", hot), false);
  assert.equal(isHot("package-lock.json.bak", hot), false);
  const custom = compileHot("docs/**, /CHANGELOG.md, src/*.gen.ts, ?.txt");
  assert.equal(isHot("docs/a/b.md", custom), true);
  assert.equal(isHot("CHANGELOG.md", custom), true);
  assert.equal(isHot("pkg/CHANGELOG.md", custom), false, "a leading slash anchors to the root");
  assert.equal(isHot("src/api.gen.ts", custom), true);
  assert.equal(isHot("src/sub/api.gen.ts", custom), false, "one * does not cross a slash");
  assert.equal(isHot("a.txt", custom), true);
  assert.equal(isHot("ab.txt", custom), false);
  assert.equal(isHot("a/b.ts", compileHot("a/**/b.ts")), true, "**/ may match nothing");
  assert.equal(isHot("a/x/y/b.ts", compileHot("a/**/b.ts")), true);
  assert.equal(isHot("a+b.ts", compileHot("a+b.ts")), true, "regex characters are literal");
  assert.deepEqual(compileHot(""), [], "an empty ROOM_HOT means nothing is hot");
});

test("two live agents sharing a path in one repo collide", () => {
  const a = lane("alice/1", [start, files("r", "engine/src/runtime.ts", "a.ts")]);
  const b = lane("bob/2", [start, files("r", "engine/src/runtime.ts", "b.ts")]);
  const s = sharedPaths([a, b], T0, hot);
  assert.equal(s.size, 1);
  const [only] = s.values();
  assert.deepEqual(only.agents, ["alice/1", "bob/2"]);
  assert.deepEqual(only.paths, ["engine/src/runtime.ts"]);
});

test("the same path in two repos is no collision", () => {
  const a = lane("alice/1", [files("one", "a.ts")]);
  const b = lane("bob/2", [files("two", "a.ts")]);
  assert.equal(sharedPaths([a, b], T0, hot).size, 0);
});

test("hot paths never collide", () => {
  const a = lane("alice/1", [files("r", "package-lock.json", "web/yarn.lock")]);
  const b = lane("bob/2", [files("r", "package-lock.json", "web/yarn.lock")]);
  assert.equal(sharedPaths([a, b], T0, hot).size, 0);
});

test("two sessions of one person collide like anyone else", () => {
  const a = lane("alice/1", [files("r", "x.ts")]);
  const b = lane("alice/2", [files("r", "x.ts")]);
  const plan = planCollisions({ lanes: [a, b], openThreads: [], nowMs: T0, hot });
  assert.equal(plan.open.length, 1);
  assert.deepEqual(plan.open[0].agents, ["alice/1", "alice/2"]);
});

test("unpushed commits count, pushed ones do not", () => {
  const a = lane("alice/1", [["commit", { repo: "r", branch: "x", sha: "aaaa", paths: ["c.ts"] }]]);
  const b = lane("bob/2", [files("r", "c.ts")]);
  assert.equal(sharedPaths([a, b], T0, hot).size, 1);
  const pushed = foldLane(a, { seq: 9, at: at(T0), kind: "push", agent: { id: "alice/1", login: "alice" }, data: { repo: "r", branch: "x" } });
  assert.equal(sharedPaths([pushed, b], T0, hot).size, 0);
});

test("a new overlap opens a thread with the contract's subject", () => {
  const a = lane("alice/1", [files("r", "b.ts", "a.ts", "c.ts")]);
  const b = lane("bob/2", [files("r", "c.ts", "a.ts")]);
  const plan = planCollisions({ lanes: [b, a], openThreads: [], nowMs: T0, hot });
  assert.deepEqual(plan.open.map((o) => [o.key, o.repo, o.paths, o.subject]), [
    [pairKey("bob/2", "alice/1", "r"), "r", ["a.ts", "c.ts"], "alice/1 and bob/2 both touch a.ts (+1)"],
  ]);
  assert.equal(subjectFor(["a/1", "b/1"], ["only.ts"]), "a/1 and b/1 both touch only.ts");
});

test("an open thread is reused and updated when the shared set changes", () => {
  const key = pairKey("alice/1", "bob/2", "r");
  const open = [{ id: "t1", type: "collision", pair_key: key, agents: ["alice/1", "bob/2"], paths: ["a.ts"] }];
  const a = lane("alice/1", [files("r", "a.ts", "b.ts")]);
  const b = lane("bob/2", [files("r", "a.ts", "b.ts")]);
  const plan = planCollisions({ lanes: [a, b], openThreads: open, nowMs: T0, hot });
  assert.deepEqual(plan.open, []);
  assert.deepEqual(plan.update, [{ thread: "t1", paths: ["a.ts", "b.ts"] }]);
  const same = planCollisions({ lanes: [a, b], openThreads: [{ ...open[0], paths: ["a.ts", "b.ts"] }], nowMs: T0, hot });
  assert.deepEqual(same.update, [], "no update when nothing changed");
});

test("an open thread whose overlap went away gets an empty update and stays open", () => {
  const key = pairKey("alice/1", "bob/2", "r");
  const open = [{ id: "t1", type: "collision", pair_key: key, agents: ["alice/1", "bob/2"], paths: ["a.ts"] }];
  const a = lane("alice/1", [files("r", "a.ts")]);
  const b = lane("bob/2", [files("r", "z.ts")]);
  const plan = planCollisions({ lanes: [a, b], openThreads: open, nowMs: T0, hot });
  assert.deepEqual(plan.update, [{ thread: "t1", paths: [] }]);
  assert.deepEqual(plan.resolve, []);
});

test("when one agent ends the thread stays open; when both have, it resolves as ended", () => {
  const key = pairKey("alice/1", "bob/2", "r");
  const open = [{ id: "t1", type: "collision", pair_key: key, agents: ["alice/1", "bob/2"], paths: ["a.ts"] }];
  const a = lane("alice/1", [files("r", "a.ts")]);
  const b = lane("bob/2", [files("r", "a.ts")]);
  const bEnded = foldLane(b, { seq: 5, at: at(T0), kind: "session.end", agent: { id: "bob/2", login: "bob" }, data: {} });
  const one = planCollisions({ lanes: [a, bEnded], openThreads: open, nowMs: T0 + 1000, hot });
  assert.deepEqual(one.resolve, []);
  assert.deepEqual(one.update, [{ thread: "t1", paths: [] }]);
  const aEnded = foldLane(a, { seq: 6, at: at(T0), kind: "session.end", agent: { id: "alice/1", login: "alice" }, data: {} });
  const both = planCollisions({ lanes: [aEnded, bEnded], openThreads: open, nowMs: T0 + 1000, hot });
  assert.deepEqual(both.resolve, [{ thread: "t1", outcome: "ended", key }]);
});

test("six hours of silence ends a thread as surely as session.end", () => {
  const key = pairKey("alice/1", "bob/2", "r");
  const open = [{ id: "t1", type: "collision", pair_key: key, agents: ["alice/1", "bob/2"], paths: ["a.ts"] }];
  const a = lane("alice/1", [files("r", "a.ts")], T0);
  const b = lane("bob/2", [files("r", "a.ts")], T0);
  assert.deepEqual(planCollisions({ lanes: [a, b], openThreads: open, nowMs: T0 + LIVE_MS - 1, hot }).resolve, []);
  assert.equal(planCollisions({ lanes: [a, b], openThreads: open, nowMs: T0 + LIVE_MS, hot }).resolve.length, 1);
});

test("an ask thread resolves as ended once none of its agents is live", () => {
  const open = [{ id: "t2", type: "ask", agents: ["alice/1"], paths: [] }];
  const a = lane("alice/1", [start], T0);
  assert.deepEqual(planCollisions({ lanes: [a], openThreads: open, nowMs: T0, hot }).resolve, []);
  assert.equal(planCollisions({ lanes: [a], openThreads: open, nowMs: T0 + LIVE_MS, hot }).resolve[0].outcome, "ended");
});

test("a settled overlap stays quiet until it gains a path, and is forgotten once it goes", () => {
  const key = pairKey("alice/1", "bob/2", "r");
  const a = lane("alice/1", [files("r", "a.ts", "b.ts")]);
  const b = lane("bob/2", [files("r", "a.ts")]);
  const quiet = planCollisions({ lanes: [a, b], openThreads: [], settled: { [key]: ["a.ts"] }, nowMs: T0, hot });
  assert.deepEqual(quiet.open, []);
  assert.deepEqual(quiet.settleClear, []);
  const b2 = lane("bob/2", [files("r", "a.ts", "b.ts")]);
  const grown = planCollisions({ lanes: [a, b2], openThreads: [], settled: { [key]: ["a.ts"] }, nowMs: T0, hot });
  assert.deepEqual(grown.open.map((o) => o.paths), [["a.ts", "b.ts"]]);
  const b3 = lane("bob/2", [files("r", "z.ts")]);
  const gone = planCollisions({ lanes: [a, b3], openThreads: [], settled: { [key]: ["a.ts"] }, nowMs: T0, hot });
  assert.deepEqual(gone.settleClear, [key]);
});

test("three agents on one file make three pair threads", () => {
  const ls = ["a/1", "b/1", "c/1"].map((id) => lane(id, [files("r", "x.ts")]));
  const plan = planCollisions({ lanes: ls, openThreads: [], nowMs: T0, hot });
  assert.deepEqual(plan.open.map((o) => o.agents.join("+")).sort(), ["a/1+b/1", "a/1+c/1", "b/1+c/1"]);
});
