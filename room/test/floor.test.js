import { test } from "node:test";
import assert from "node:assert/strict";
import { emptyState, apply, fromSnapshot, lanesNow } from "../public/js/fold.js";

const T0 = Date.UTC(2026, 11, 16, 9, 0, 0);
const at = (ms) => new Date(ms).toISOString().replace(".000Z", "Z");

test("the floor leaves out an ended lane with nothing to show", () => {
  const s = fromSnapshot({
    seq: 3,
    lanes: [
      { id: "b/1", login: "b", repo: null, branch: null, status: null, intent: null, files: null, commits: [], pushes: [], prs: [],
        last_at: at(T0), ended_at: at(T0), live: false },
      { id: "b/2", login: "b", repo: "r", branch: "main", status: { state: "idle" }, intent: null, files: null, commits: [], pushes: [], prs: [],
        last_at: at(T0), ended_at: at(T0), live: false },
    ],
    threads: [],
  });
  // A session.end the page hears live, for an agent it has no lane for.
  apply(s, { seq: 4, at: at(T0), kind: "session.end", agent: { id: "b/3", login: "b" }, data: {} });
  const { live, ended } = lanesNow(s, T0 + 1000);
  assert.deepEqual(live.map((l) => l.id), []);
  assert.deepEqual(ended.map((l) => l.id), ["b/2"]);
});

test("a live lane is listed even before it says anything", () => {
  const s = emptyState();
  apply(s, { seq: 1, at: at(T0), kind: "status", agent: { id: "c/1", login: "c" }, data: { state: "idle" } });
  assert.deepEqual(lanesNow(s, T0 + 1000).live.map((l) => l.id), ["c/1"]);
});
