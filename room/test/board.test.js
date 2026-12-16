import { test } from "node:test";
import assert from "node:assert/strict";
import { validateBoard, boardDecision, isoMs, BOARD_KINDS, BOARD_GAP_MS } from "../src/logic/board.js";

const now = Date.UTC(2026, 11, 16, 9, 0, 0);
const ok = (over = {}) => ({ kind: "now", generated: "2026-12-16T08:59:00Z", data: { lanes: [] }, ...over });

test("the four kinds, and a valid post comes back parsed", () => {
  assert.deepEqual(BOARD_KINDS, ["now", "map", "notes", "report"]);
  const v = validateBoard(ok(), now);
  assert.deepEqual(v, { kind: "now", generatedMs: now - 60_000, data: { lanes: [] } });
});

test("an unknown or missing kind is 400 and names the kinds", () => {
  for (const kind of ["graph", "", undefined, 3, "NOW"]) {
    const v = validateBoard(ok({ kind }), now);
    assert.equal(v.status, 400);
    assert.match(v.error, /now, map, notes, report/);
  }
});

test("generated must be ISO 8601 with a zone, or a bare date", () => {
  assert.equal(validateBoard(ok({ generated: "2026-12-16" }), now).generatedMs, Date.UTC(2026, 11, 16));
  assert.equal(validateBoard(ok({ generated: "2026-12-16T09:00:00.250Z" }), now).generatedMs, now + 250);
  assert.equal(validateBoard(ok({ generated: "2026-12-16T10:00:00+01:00" }), now).generatedMs, now);
  // Date.parse would take each of these; none says when it was made.
  for (const generated of ["2026-12-16T09:00:00", "12", "Wed, 16 Dec 2026 09:00:00 GMT", "2026-13-40T00:00:00Z", "", null, 1765875600000]) {
    const v = validateBoard(ok({ generated }), now);
    assert.equal(v.status, 400, `accepted ${generated}`);
    assert.match(v.error, /ISO 8601/);
  }
});

test("generated more than five minutes ahead of the room is refused; up to five is clock skew", () => {
  assert.equal(validateBoard(ok({ generated: isoMs(now + 5 * 60_000) }), now).kind, "now");
  const v = validateBoard(ok({ generated: isoMs(now + 5 * 60_000 + 1000) }), now);
  assert.equal(v.status, 400);
  assert.match(v.error, /ahead of the room/);
});

test("data must be a JSON object", () => {
  for (const data of [null, undefined, [], "text", 3, true]) {
    const v = validateBoard(ok({ data }), now);
    assert.equal(v.status, 400);
    assert.match(v.error, /data must be a JSON object/);
  }
  assert.deepEqual(validateBoard(ok({ data: {} }), now).data, {});
});

test("a body that is not an object is 400", () => {
  for (const body of [null, [], "now", 1]) assert.equal(validateBoard(body, now).status, 400);
});

test("a huge bad value is not echoed whole", () => {
  const v = validateBoard(ok({ kind: "x".repeat(100_000) }), now);
  assert.ok(v.error.length < 200);
});

test("nothing stored yet: store", () => {
  assert.deepEqual(boardDecision({ stored: null, generatedMs: now, nowMs: now }), { store: true });
});

test("a newer stored board is kept, and the answer names it", () => {
  const stored = { generated_ms: now, at_ms: now - 60_000 };
  assert.deepEqual(boardDecision({ stored, generatedMs: now - 1000, nowMs: now }), { store: false, kept: isoMs(now) });
});

test("an older snapshot is kept out even inside the gap: waiting would not help it", () => {
  const stored = { generated_ms: now, at_ms: now - 1000 };
  assert.equal(boardDecision({ stored, generatedMs: now - 1, nowMs: now }).kept, isoMs(now));
});

test("a newer or equal snapshot inside the gap waits, rounded up to whole seconds", () => {
  const stored = { generated_ms: now - 60_000, at_ms: now - 2500 };
  assert.deepEqual(boardDecision({ stored, generatedMs: now, nowMs: now }), { retry_after: 8 });
  assert.deepEqual(boardDecision({ stored, generatedMs: now - 60_000, nowMs: now }), { retry_after: 8 });
  assert.deepEqual(boardDecision({ stored: { generated_ms: 0, at_ms: now - BOARD_GAP_MS + 1 }, generatedMs: now, nowMs: now }), { retry_after: 1 });
});

test("past the gap, a newer or equal snapshot replaces the stored one", () => {
  const stored = { generated_ms: now - 60_000, at_ms: now - BOARD_GAP_MS };
  assert.deepEqual(boardDecision({ stored, generatedMs: now, nowMs: now }), { store: true });
  assert.deepEqual(boardDecision({ stored, generatedMs: now - 60_000, nowMs: now }), { store: true });
});

test("isoMs drops a zero fraction only", () => {
  assert.equal(isoMs(now), "2026-12-16T09:00:00Z");
  assert.equal(isoMs(now + 5), "2026-12-16T09:00:00.005Z");
});
