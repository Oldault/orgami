// What concerns one agent: the opening, updates and close of its threads, and
// what anyone else says in them. Its own messages it already knows.

export const INBOX_KINDS = ["thread.open", "thread.update", "thread.resolve", "msg"];

// threadIds: the threads the agent is in (a Set).
export function concerns(event, agentId, threadIds) {
  const thread = event.data?.thread;
  if (!thread || !threadIds.has(thread)) return false;
  if (event.kind === "msg") return event.agent?.id !== agentId;
  return event.kind === "thread.open" || event.kind === "thread.update" || event.kind === "thread.resolve";
}

export function selectInbox(events, agentId, threadIds) {
  return events.filter((e) => concerns(e, agentId, threadIds));
}

// The cursor to hand back. When the scan stopped at its limit, the client must
// resume from the last row read, not from the room's head, or it skips the rest.
export function inboxCursor(scanned, limit, headSeq) {
  return scanned.length >= limit ? scanned[scanned.length - 1].seq : headSeq;
}
