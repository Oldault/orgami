// A lane is the fold of one agent's events. Pure: the clock is passed in.

export const LIVE_MS = 6 * 3600 * 1000;
// How long an ended lane stays on the floor after it stops being live.
export const RECENT_MS = 24 * 3600 * 1000;

// Pushed commits, pushes and pull requests are history the floor shows; they
// are capped so one long session cannot grow its lane without bound. Unpushed
// commits are never dropped, because their paths still count for collisions.
const KEEP_COMMITS = 50;
const KEEP_PUSHES = 20;
const KEEP_PRS = 20;

export function newLane(agent) {
  return {
    id: agent.id,
    login: agent.login,
    machine: agent.machine ?? null,
    repo: null,
    branch: null,
    cwd: null,
    title: null,
    intent: null,
    files: null,
    status: null,
    commits: [],
    pushes: [],
    prs: [],
    started_at: null,
    last_at: null,
    ended_at: null,
  };
}

function trimCommits(commits) {
  if (commits.length <= KEEP_COMMITS) return commits;
  const drop = commits.length - KEEP_COMMITS;
  let dropped = 0;
  // Oldest pushed commits go first; an unpushed one stays whatever its age.
  return commits.filter((c) => {
    if (dropped < drop && c.pushed) {
      dropped += 1;
      return false;
    }
    return true;
  });
}

function sameBranch(a, b) {
  return !a || !b || a === b;
}

// Whether an event of an agent the room has no lane for starts one. A
// session.end does not: it closes a lane, and one with nothing before it is a
// session that never worked in a repository of the team (a cron run outside
// any checkout), which would otherwise stay on the floor for a day as a lane
// with no repo, no branch and no state.
export function opensLane(event) {
  return event.kind !== "session.end";
}

// Returns a new lane; the one passed in is not changed.
export function foldLane(prev, event) {
  const lane = prev ? structuredClone(prev) : newLane(event.agent);
  const d = event.data ?? {};
  lane.last_at = event.at;
  if (event.agent?.machine) lane.machine = event.agent.machine;

  switch (event.kind) {
    case "session.start":
      // A resumed session reuses its id: it is live again from here.
      lane.started_at = event.at;
      lane.ended_at = null;
      lane.repo = d.repo ?? lane.repo;
      lane.branch = d.branch ?? lane.branch;
      lane.cwd = d.cwd ?? lane.cwd;
      lane.title = d.title ?? lane.title;
      break;
    case "session.end":
      lane.ended_at = event.at;
      break;
    case "intent":
      lane.intent = { text: d.text, at: event.at };
      break;
    case "files":
      lane.files = { repo: d.repo, branch: d.branch ?? null, paths: d.paths, at: event.at };
      lane.repo = d.repo;
      if (d.branch) lane.branch = d.branch;
      break;
    case "status":
      lane.status = { state: d.state, reason: d.reason ?? null, at: event.at };
      break;
    case "commit":
      lane.commits.push({
        seq: event.seq,
        at: event.at,
        repo: d.repo,
        branch: d.branch ?? null,
        sha: d.sha,
        subject: d.subject ?? null,
        paths: d.paths ?? [],
        pushed: false,
      });
      lane.commits = trimCommits(lane.commits);
      break;
    case "push":
      // A push carries the tip sha, not the list it sent, so every commit on
      // that repo and branch counts as pushed from here.
      for (const c of lane.commits) {
        if (c.repo === d.repo && sameBranch(c.branch, d.branch)) c.pushed = true;
      }
      lane.pushes.push({ seq: event.seq, at: event.at, repo: d.repo, branch: d.branch ?? null, sha: d.sha ?? null });
      lane.pushes = lane.pushes.slice(-KEEP_PUSHES);
      lane.commits = trimCommits(lane.commits);
      break;
    case "pr": {
      const pr = { seq: event.seq, at: event.at, repo: d.repo, number: d.number, url: d.url ?? null, title: d.title ?? null, draft: d.draft ?? false };
      lane.prs = lane.prs.filter((p) => !(p.repo === d.repo && p.number === d.number));
      lane.prs.push(pr);
      lane.prs = lane.prs.slice(-KEEP_PRS);
      break;
    }
    default:
      // msg, ask, thread.resolve: the agent is still there, nothing else moves.
      break;
  }
  return lane;
}

export function lastMs(lane) {
  return lane.last_at ? Date.parse(lane.last_at) : 0;
}

// Live from session.start until session.end or six hours without an event. A
// lane first seen through another kind (the hook was installed mid-session) is
// live too: the agent is plainly there. Only session.start brings an ended lane
// back, so a late event racing a session.end cannot revive it.
export function isLive(lane, nowMs) {
  return !lane.ended_at && nowMs - lastMs(lane) < LIVE_MS;
}

// When the lane stopped being live, or null while it is.
export function endedMs(lane, nowMs) {
  if (lane.ended_at) return Date.parse(lane.ended_at);
  const expiry = lastMs(lane) + LIVE_MS;
  return nowMs >= expiry ? expiry : null;
}

// A lane that never named a repository and has nothing to show: no intent,
// no files, no commits, pushes or pull requests, no status reason. Rooms
// written before opensLane hold such lanes, opened by a lone session.end or
// a turn's idle status from a session outside every checkout.
export function isHollow(lane) {
  return !lane.repo && !lane.intent && !lane.files && !lane.status?.reason
    && !lane.commits?.length && !lane.pushes?.length && !lane.prs?.length;
}

// The lanes the floor shows: live, or stopped within RECENT_MS, and an ended
// one only when it has something to show. Newest first.
export function recentLanes(lanes, nowMs) {
  return lanes
    .map((l) => ({ ...l, live: isLive(l, nowMs) }))
    .filter((l) => l.live || (nowMs - endedMs(l, nowMs) < RECENT_MS && !isHollow(l)))
    .sort((a, b) => lastMs(b) - lastMs(a));
}

// The paths an agent holds right now, per repo: its last `files` set plus the
// paths of commits it has not pushed yet.
export function lanePaths(lane) {
  const byRepo = new Map();
  const add = (repo, paths) => {
    if (!repo || !paths?.length) return;
    if (!byRepo.has(repo)) byRepo.set(repo, new Set());
    const set = byRepo.get(repo);
    for (const p of paths) set.add(p);
  };
  if (lane.files) add(lane.files.repo, lane.files.paths);
  for (const c of lane.commits) if (!c.pushed) add(c.repo, c.paths);
  return byRepo;
}
