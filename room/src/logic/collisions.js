// When two live agents touch the same file. Pure: lanes, threads and the clock
// come in, a list of what to write comes out, and room.js writes it.

import { isLive, lanePaths } from "./lanes.js";

export const DEFAULT_HOT = "package-lock.json,*.lock";

// ROOM_HOT globs read like .gitignore lines: a pattern without a slash matches
// the file name at any depth (`*.lock` is `web/yarn.lock` too), one with a
// slash matches from the repo root, and `**` crosses directories.
export function compileHot(spec) {
  return String(spec ?? DEFAULT_HOT)
    .split(",")
    .map((s) => s.trim())
    .filter(Boolean)
    .map((glob) => {
      const anchored = glob.includes("/");
      let re = "";
      for (let i = 0; i < glob.length; i++) {
        const c = glob[i];
        if (c === "*" && glob[i + 1] === "*") {
          // "**/" may also match nothing, so a/**/b is a/b too.
          if (glob[i + 2] === "/") {
            re += "(?:.*/)?";
            i += 2;
          } else {
            re += ".*";
            i += 1;
          }
        } else if (c === "*") re += "[^/]*";
        else if (c === "?") re += "[^/]";
        else re += c.replace(/[.+^${}()|[\]\\]/g, "\\$&");
      }
      return { anchored, re: new RegExp(`^${re.replace(/^\//, "")}$`) };
    });
}

export function isHot(path, hot) {
  const base = path.slice(path.lastIndexOf("/") + 1);
  return hot.some((h) => h.re.test(h.anchored ? path.replace(/^\//, "") : base));
}

// One key per pair and repo. Agent ids and repo names are validated without
// newlines, so the separator cannot be forged.
export function pairKey(a, b, repo) {
  const [x, y] = [a, b].sort();
  return `${x}\n${y}\n${repo}`;
}

export function subjectFor(agents, paths) {
  const more = paths.length > 1 ? ` (+${paths.length - 1})` : "";
  return `${agents[0]} and ${agents[1]} both touch ${paths[0]}${more}`;
}

// Every pair of live agents that shares a non-hot path in one repo, keyed by
// pairKey, with the shared paths sorted.
export function sharedPaths(lanes, nowMs, hot) {
  const live = lanes.filter((l) => isLive(l, nowMs)).sort((a, b) => (a.id < b.id ? -1 : 1));
  const held = live.map((l) => [l.id, lanePaths(l)]);
  const out = new Map();
  for (let i = 0; i < held.length; i++) {
    for (let j = i + 1; j < held.length; j++) {
      const [a, pa] = held[i];
      const [b, pb] = held[j];
      for (const [repo, setA] of pa) {
        const setB = pb.get(repo);
        if (!setB) continue;
        const shared = [...setA].filter((p) => setB.has(p) && !isHot(p, hot)).sort();
        if (shared.length) out.set(pairKey(a, b, repo), { key: pairKey(a, b, repo), agents: [a, b], repo, paths: shared });
      }
    }
  }
  return out;
}

function sameList(a, b) {
  return a.length === b.length && a.every((x, i) => x === b[i]);
}

// What the room must write now.
//
// lanes:       every lane that might be live
// openThreads: open threads, { id, type, pair_key?, agents, paths }
// settled:     { pair_key: paths } — overlaps someone already settled
//
// A thread someone resolved while the overlap is still there would reopen on
// the very next event, and the agents would settle the same thing forever. So a
// settled overlap stays quiet until it gains a path it did not have, or goes
// away entirely (then the memory is cleared and the next overlap is new).
export function planCollisions({ lanes, openThreads, settled = {}, nowMs, hot }) {
  const live = new Set(lanes.filter((l) => isLive(l, nowMs)).map((l) => l.id));
  const shared = sharedPaths(lanes, nowMs, hot);
  const plan = { open: [], update: [], resolve: [], settleClear: [] };
  const covered = new Set();

  for (const t of openThreads) {
    if (!t.agents.some((a) => live.has(a))) {
      plan.resolve.push({ thread: t.id, outcome: "ended", key: t.pair_key ?? null });
      continue;
    }
    if (t.type !== "collision") continue;
    covered.add(t.pair_key);
    const now = shared.get(t.pair_key)?.paths ?? [];
    if (!sameList(now, t.paths ?? [])) plan.update.push({ thread: t.id, paths: now });
  }

  for (const [key, s] of shared) {
    if (covered.has(key)) continue;
    const done = settled[key];
    if (done && s.paths.every((p) => done.includes(p))) continue;
    plan.open.push({ ...s, subject: subjectFor(s.agents, s.paths) });
  }

  for (const key of Object.keys(settled)) {
    if (!shared.has(key)) plan.settleClear.push(key);
  }
  return plan;
}
