// The board: the latest copy of each of orgami's other outputs (work in flight,
// the map, notes, the weekly report), published by `orgami room board` so the
// floor can show them beside the room. One snapshot per kind, replaced whole;
// none of it enters the event log, which is history, not state.

export const BOARD_KINDS = ["now", "map", "notes", "report"];
// A map of a large organization is the biggest of the four; the room's own
// events stay under the 64 KiB general limit.
export const BOARD_MAX = 512 * 1024;
// Ahead of the room's clock by more than this is a wrong clock or a made-up
// date, and once stored it would outrank every honest snapshot after it.
export const BOARD_FUTURE_MS = 5 * 60 * 1000;
// A hook or a loop publishing on every change would otherwise rewrite a large
// row and wake every floor many times a second.
export const BOARD_GAP_MS = 10 * 1000;

// A date, or a date and time with its zone: a time without a zone would be
// read in whatever zone the room runs in.
const ISO_RE = /^\d{4}-\d{2}-\d{2}(T\d{2}:\d{2}(:\d{2}(\.\d{1,9})?)?(Z|[+-]\d{2}:?\d{2}))?$/;

// Milliseconds as ISO 8601 UTC, without the fraction when it is zero, like
// the event log's timestamps.
export function isoMs(ms) {
  return new Date(ms).toISOString().replace(".000Z", "Z");
}

// A bad value is echoed in the error, but never a whole 512 KiB of it.
function shown(v) {
  return String(JSON.stringify(v ?? null)).slice(0, 60);
}

// { kind, generatedMs, data } or { status, error }.
export function validateBoard(body, nowMs) {
  if (body === null || typeof body !== "object" || Array.isArray(body)) {
    return { status: 400, error: 'send {"kind": ..., "generated": ..., "data": {...}} as a JSON object' };
  }
  const { kind, generated, data } = body;
  if (typeof kind !== "string" || !BOARD_KINDS.includes(kind)) {
    return { status: 400, error: `kind must be one of ${BOARD_KINDS.join(", ")}: got ${shown(kind)}` };
  }
  const generatedMs = typeof generated === "string" && ISO_RE.test(generated) ? Date.parse(generated) : NaN;
  if (!Number.isFinite(generatedMs)) {
    return { status: 400, error: `generated must be an ISO 8601 date with its zone, like 2026-12-16T09:00:00Z: got ${shown(generated)}` };
  }
  if (generatedMs - nowMs > BOARD_FUTURE_MS) {
    return { status: 400, error: `generated ${generated} is more than 5 minutes ahead of the room (${isoMs(nowMs)}): check the publishing machine's clock` };
  }
  if (data === null || typeof data !== "object" || Array.isArray(data)) {
    return { status: 400, error: "data must be a JSON object: the output as orgami wrote it" };
  }
  return { kind, generatedMs, data };
}

// What to do with a valid post, given the stored board of that kind (null, or
// { generated_ms, at_ms }): { store: true }, { store: false, kept } when the
// stored one is newer, or { retry_after } in whole seconds. An older snapshot
// is answered before the gap is checked: it would not be stored anyway, so
// telling its sender to wait and send it again would be wrong.
export function boardDecision({ stored, generatedMs, nowMs, gapMs = BOARD_GAP_MS }) {
  if (!stored) return { store: true };
  if (stored.generated_ms > generatedMs) return { store: false, kept: isoMs(stored.generated_ms) };
  const wait = stored.at_ms + gapMs - nowMs;
  if (wait > 0) return { retry_after: Math.max(1, Math.ceil(wait / 1000)) };
  return { store: true };
}
