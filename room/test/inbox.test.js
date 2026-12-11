import { test } from "node:test";
import assert from "node:assert/strict";
import { concerns, selectInbox, inboxCursor } from "../src/logic/inbox.js";

const me = "alice/1";
const mine = new Set(["t1", "t3"]);
const e = (seq, kind, data, agent = null, by) => ({ seq, kind, data, agent: agent ? { id: agent } : null, ...(by ? { by } : {}) });

test("the inbox holds its threads' lifecycle and what others say in them", () => {
  const events = [
    e(1, "files", { repo: "r", paths: ["a"] }, me),
    e(2, "thread.open", { thread: "t1", type: "collision" }),
    e(3, "msg", { thread: "t1", text: "mine" }, me),
    e(4, "msg", { thread: "t1", text: "theirs" }, "bob/2"),
    e(5, "msg", { thread: "t1", text: "a person" }, null, "carol"),
    e(6, "thread.open", { thread: "t2", type: "collision" }),
    e(7, "msg", { thread: "t2", text: "not my thread" }, "bob/2"),
    e(8, "thread.update", { thread: "t1", paths: [] }),
    e(9, "ask", { thread: "t3", to: me, text: "?" }, "bob/2"),
    e(10, "thread.resolve", { thread: "t1", outcome: "ok" }, me),
  ];
  assert.deepEqual(selectInbox(events, me, mine).map((x) => x.seq), [2, 4, 5, 8, 10]);
});

test("an event without a thread never concerns anyone", () => {
  assert.equal(concerns(e(1, "msg", {}, "bob/2"), me, mine), false);
});

test("the cursor is the room's head unless the scan stopped at its limit", () => {
  assert.equal(inboxCursor([{ seq: 4 }, { seq: 9 }], 500, 42), 42);
  assert.equal(inboxCursor([{ seq: 4 }, { seq: 9 }], 2, 42), 9);
  assert.equal(inboxCursor([], 500, 42), 42);
});
