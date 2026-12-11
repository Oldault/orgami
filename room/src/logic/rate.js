// 600 events per agent per hour, over a sliding window: a fixed clock hour
// would let an agent send 1,200 in two minutes across the boundary.

export const RATE_LIMIT = 600;
export const RATE_WINDOW_MS = 3600 * 1000;

// With `count` events inside the window, the one whose ageing out frees a slot
// is this many rows from the oldest (0-based). Only meaningful when count >= limit.
export function pivotOffset(count, limit = RATE_LIMIT) {
  return count - limit;
}

// pivotMs: the time of the event at pivotOffset, oldest first.
// Returns { ok: true } or { ok: false, retry_after } in whole seconds, at least 1.
export function rateDecision({ count, pivotMs, nowMs, limit = RATE_LIMIT, windowMs = RATE_WINDOW_MS }) {
  if (count < limit) return { ok: true };
  const wait = Math.ceil((pivotMs + windowMs - nowMs) / 1000);
  return { ok: false, retry_after: Math.max(1, wait) };
}
