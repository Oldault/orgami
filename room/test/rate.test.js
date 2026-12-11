import { test } from "node:test";
import assert from "node:assert/strict";
import { rateDecision, pivotOffset, RATE_LIMIT, RATE_WINDOW_MS } from "../src/logic/rate.js";

const now = 10_000_000;

test("under the limit passes", () => {
  assert.deepEqual(rateDecision({ count: RATE_LIMIT - 1, pivotMs: 0, nowMs: now }), { ok: true });
});

test("at the limit, retry_after is when the oldest counted event leaves the window", () => {
  // 600 events, the oldest 20 minutes ago: it leaves the hour in 40 minutes.
  const r = rateDecision({ count: 600, pivotMs: now - 20 * 60_000, nowMs: now });
  assert.deepEqual(r, { ok: false, retry_after: 2400 });
});

test("over the limit, enough events must age out to get back under it", () => {
  // 605 in the window: six must leave before one more fits, so the pivot is
  // the sixth oldest, at offset 5.
  assert.equal(pivotOffset(605), 5);
  assert.equal(pivotOffset(600), 0);
});

test("retry_after rounds up and is never below one second", () => {
  assert.equal(rateDecision({ count: 600, pivotMs: now - RATE_WINDOW_MS + 1, nowMs: now }).retry_after, 1);
  assert.equal(rateDecision({ count: 600, pivotMs: now - RATE_WINDOW_MS - 5000, nowMs: now }).retry_after, 1);
  assert.equal(rateDecision({ count: 600, pivotMs: now - RATE_WINDOW_MS + 1500, nowMs: now }).retry_after, 2);
});

test("a custom limit and window", () => {
  assert.deepEqual(rateDecision({ count: 3, pivotMs: now - 1000, nowMs: now, limit: 3, windowMs: 10_000 }), { ok: false, retry_after: 9 });
});
