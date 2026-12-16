import { test } from "node:test";
import assert from "node:assert/strict";
import { foldLane, isHollow, isLive, lanePaths, opensLane, recentLanes, LIVE_MS } from "../src/logic/lanes.js";

const T0 = Date.UTC(2026, 11, 11, 10, 0, 0);
const at = (ms) => new Date(ms).toISOString().replace(".000Z", "Z");
const agent = { id: "a/1", login: "a", machine: "m1" };
let seq = 0;
const ev = (kind, data = {}, ms = T0) => ({ seq: ++seq, at: at(ms), kind, agent, data });

function fold(events) {
  return events.reduce((lane, e) => foldLane(lane, e), null);
}

test("a lane folds start, intent, files and status", () => {
  const lane = fold([
    ev("session.start", { repo: "r", branch: "main", cwd: "r", title: "fix" }),
    ev("intent", { text: "fixing the runtime" }),
    ev("files", { repo: "r", branch: "feat/x", paths: ["a.ts"] }),
    ev("files", { repo: "r", branch: "feat/x", paths: ["b.ts"] }),
    ev("status", { state: "blocked", reason: "tests" }),
  ]);
  assert.equal(lane.id, "a/1");
  assert.equal(lane.machine, "m1");
  assert.equal(lane.intent.text, "fixing the runtime");
  assert.deepEqual(lane.files.paths, ["b.ts"], "files replaces the last set");
  assert.equal(lane.branch, "feat/x");
  assert.deepEqual(lane.status, { state: "blocked", reason: "tests", at: at(T0) });
  assert.equal(lane.started_at, at(T0));
});

test("folding does not change the lane passed in", () => {
  const a = fold([ev("session.start", { repo: "r" })]);
  const b = foldLane(a, ev("intent", { text: "x" }));
  assert.equal(a.intent, null);
  assert.equal(b.intent.text, "x");
});

test("unpushed commits hold their paths until a push on that branch", () => {
  let lane = fold([
    ev("session.start", { repo: "r" }),
    ev("files", { repo: "r", paths: ["a.ts"] }),
    ev("commit", { repo: "r", branch: "x", sha: "aaaa", subject: "one", paths: ["c.ts"] }),
    ev("commit", { repo: "r", branch: "y", sha: "bbbb", subject: "two", paths: ["d.ts"] }),
  ]);
  assert.deepEqual([...lanePaths(lane).get("r")].sort(), ["a.ts", "c.ts", "d.ts"]);
  lane = foldLane(lane, ev("push", { repo: "r", branch: "x", sha: "aaaa" }));
  assert.deepEqual([...lanePaths(lane).get("r")].sort(), ["a.ts", "d.ts"]);
  assert.equal(lane.pushes.length, 1);
});

test("an empty files set clears the files but not unpushed commits", () => {
  const lane = fold([
    ev("files", { repo: "r", paths: ["a.ts"] }),
    ev("commit", { repo: "r", sha: "aaaa", paths: ["c.ts"] }),
    ev("files", { repo: "r", paths: [] }),
  ]);
  assert.deepEqual([...lanePaths(lane).get("r")], ["c.ts"]);
});

test("paths are kept per repo", () => {
  const lane = fold([
    ev("files", { repo: "one", paths: ["a.ts"] }),
    ev("commit", { repo: "two", sha: "abcd", paths: ["a.ts"] }),
  ]);
  const p = lanePaths(lane);
  assert.deepEqual([...p.keys()].sort(), ["one", "two"]);
});

test("commits beyond fifty drop the oldest pushed ones, never an unpushed one", () => {
  let lane = fold([ev("commit", { repo: "r", branch: "keep", sha: "0000", paths: ["keep.ts"] })]);
  for (let i = 1; i <= 60; i++) {
    lane = foldLane(lane, ev("commit", { repo: "r", branch: "b", sha: `${1000 + i}`, paths: [`f${i}`] }));
    lane = foldLane(lane, ev("push", { repo: "r", branch: "b", sha: `${1000 + i}` }));
  }
  assert.ok(lane.commits.length <= 51);
  assert.ok(lane.commits.some((c) => c.sha === "0000" && !c.pushed));
  assert.equal(lane.pushes.length, 20);
});

test("a pull request is updated in place, not duplicated", () => {
  const lane = fold([
    ev("pr", { repo: "r", number: 7, title: "draft", draft: true }),
    ev("pr", { repo: "r", number: 7, title: "ready", draft: false }),
  ]);
  assert.equal(lane.prs.length, 1);
  assert.equal(lane.prs[0].title, "ready");
});

test("live until session.end, or six hours without an event", () => {
  const lane = fold([ev("session.start", { repo: "r" }, T0)]);
  assert.equal(isLive(lane, T0 + LIVE_MS - 1000), true);
  assert.equal(isLive(lane, T0 + LIVE_MS), false);
  const ended = foldLane(lane, ev("session.end", {}, T0 + 1000));
  assert.equal(isLive(ended, T0 + 2000), false);
});

test("only session.start brings an ended lane back", () => {
  let lane = fold([ev("session.start", {}, T0), ev("session.end", {}, T0 + 1000)]);
  lane = foldLane(lane, ev("status", { state: "idle" }, T0 + 2000));
  assert.equal(isLive(lane, T0 + 3000), false, "a late status does not revive it");
  lane = foldLane(lane, ev("session.start", {}, T0 + 4000));
  assert.equal(isLive(lane, T0 + 5000), true);
});

test("a lane first seen without session.start is live", () => {
  const lane = fold([ev("files", { repo: "r", paths: ["a"] }, T0)]);
  assert.equal(isLive(lane, T0 + 1000), true);
});

test("the floor shows live lanes and those stopped in the last day", () => {
  const live = fold([ev("session.start", {}, T0)]);
  const ended = { ...fold([ev("session.start", { repo: "r" }, T0 - 3600_000), ev("session.end", {}, T0 - 3600_000)]), id: "a/2" };
  const old = { ...fold([ev("session.start", {}, T0 - 40 * 3600_000)]), id: "a/3" };
  const shown = recentLanes([old, ended, live], T0 + 1000);
  assert.deepEqual(shown.map((l) => [l.id, l.live]), [["a/1", true], ["a/2", false]]);
});

test("a session.end opens no lane; any other event does", () => {
  assert.equal(opensLane(ev("session.end")), false);
  for (const kind of ["session.start", "intent", "files", "status", "commit", "msg", "ask"]) {
    assert.equal(opensLane(ev(kind)), true, kind);
  }
});

test("an ended lane that never named a repository is left off the floor", () => {
  const lone = { ...fold([ev("session.end", {}, T0)]), id: "a/2" };
  const idle = { ...fold([ev("status", { state: "idle" }, T0), ev("session.end", {}, T0)]), id: "a/3" };
  const said = { ...fold([ev("intent", { text: "x" }, T0), ev("session.end", {}, T0)]), id: "a/4" };
  const real = { ...fold([ev("session.start", { repo: "r" }, T0), ev("session.end", {}, T0)]), id: "a/5" };
  assert.equal(isHollow(lone), true);
  assert.equal(isHollow(idle), true, "an idle status alone says nothing");
  assert.equal(isHollow(said), false, "an intent is something to show");
  assert.equal(isHollow(real), false);
  const shown = recentLanes([lone, idle, said, real], T0 + 1000).map((l) => l.id);
  assert.deepEqual(shown.sort(), ["a/4", "a/5"]);
  const live = fold([ev("status", { state: "idle" }, T0)]);
  assert.deepEqual(recentLanes([live], T0 + 1000).map((l) => l.id), ["a/1"], "a live one stays, whatever it holds");
});
