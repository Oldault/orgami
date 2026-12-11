// What may enter the log, and in what shape. Pure: no storage, no clock.
//
// Only the fields the contract names per kind are kept. Anything else a client
// sends is dropped rather than stored, because the room promises what leaves a
// machine (docs/room.md, Privacy), and an unknown field is a way round that list.

export const TEXT_MAX = 2000;
export const PATHS_MAX = 300;
export const LINKS_MAX = 20;

export const STATES = ["working", "waiting", "blocked", "idle", "done"];

// "!" marks a required field. The types are the checkers below.
const SCHEMA = {
  "session.start": { repo: "text", branch: "text", cwd: "basename", title: "text" },
  intent: { text: "text!" },
  files: { repo: "text!", branch: "text", paths: "paths!" },
  commit: { repo: "text!", branch: "text", sha: "sha!", subject: "text", paths: "paths" },
  push: { repo: "text!", branch: "text", sha: "sha" },
  pr: { repo: "text!", number: "count!", url: "url", title: "text", draft: "bool" },
  status: { state: "state!", reason: "text" },
  "session.end": {},
  msg: { thread: "thread!", text: "text!", reply_to: "count" },
  ask: { to: "to!", text: "text!", reply_to: "count" },
  "thread.resolve": { thread: "thread!", outcome: "text!", links: "urls" },
};

export const KINDS = Object.keys(SCHEMA).concat(["thread.open", "thread.update"]);
// What a signed-in person may write. Everything else describes a session, and a
// person has none.
export const PERSON_KINDS = new Set(["msg", "ask", "thread.resolve"]);
// The room's own channel: a thread every member reads and nobody resolves. A
// message in it wakes no agent; to reach one, ask it.
export const ROOM_THREAD = "room";
// Written by the room alone: a client that could forge them could open or close
// a collision nobody had.
export const SERVER_KINDS = new Set(["thread.open", "thread.update"]);

export const LOGIN_RE = /^[A-Za-z0-9](?:[A-Za-z0-9-]{0,38})$/;
const SESSION_RE = /^[A-Za-z0-9._-]{1,64}$/;
const THREAD_RE = /^[A-Za-z0-9._-]{1,64}$/;
const SHA_RE = /^[0-9a-fA-F]{4,64}$/;

// Cut without splitting a surrogate pair, so a cut emoji never becomes an
// unpaired half that some JSON readers reject.
export function cut(s, max = TEXT_MAX) {
  if (s.length <= max) return s;
  let end = max;
  const c = s.charCodeAt(end - 1);
  if (c >= 0xd800 && c <= 0xdbff) end -= 1;
  return s.slice(0, end);
}

export function isAgentId(id) {
  if (typeof id !== "string") return false;
  const i = id.indexOf("/");
  return i > 0 && LOGIN_RE.test(id.slice(0, i)) && SESSION_RE.test(id.slice(i + 1));
}

// An agent id belongs to a login when it starts with "<login>/". GitHub logins
// are case-insensitive, so the comparison is too; the stored id is rewritten to
// the token's casing so one session never shows as two lanes.
export function agentOwnedBy(id, login) {
  if (!isAgentId(id) || typeof login !== "string") return null;
  const i = id.indexOf("/");
  if (id.slice(0, i).toLowerCase() !== login.toLowerCase()) return null;
  return `${login}/${id.slice(i + 1)}`;
}

class Refused extends Error {
  constructor(status, message) {
    super(message);
    this.status = status;
  }
}

function text(v, name, required) {
  if (v === undefined || v === null || v === "") {
    if (required) throw new Refused(400, `data.${name} is required: send it as a non-empty string`);
    return undefined;
  }
  if (typeof v !== "string") throw new Refused(400, `data.${name} must be a string`);
  return cut(v);
}

const CHECK = {
  text,
  basename(v, name, req) {
    const t = text(v, name, req);
    if (t === undefined) return undefined;
    // The contract asks for the basename only: a full path names a home
    // directory, which is more than the room needs to show a lane.
    const parts = t.split(/[\\/]/).filter(Boolean);
    return parts.length ? parts[parts.length - 1] : undefined;
  },
  paths(v, name, req) {
    if (v === undefined || v === null) {
      if (req) throw new Refused(400, `data.${name} is required: send the whole current set as an array of repo-relative paths (an empty array clears it)`);
      return undefined;
    }
    if (!Array.isArray(v)) throw new Refused(400, `data.${name} must be an array of strings`);
    const seen = new Set();
    for (const p of v) {
      if (typeof p !== "string") throw new Refused(400, `data.${name} must be an array of strings`);
      const clean = cut(p.replace(/^(\.\/)+/, ""));
      if (clean && !seen.has(clean)) seen.add(clean);
      if (seen.size >= PATHS_MAX) break;
    }
    return [...seen];
  },
  sha(v, name, req) {
    if (v === undefined || v === null || v === "") {
      if (req) throw new Refused(400, `data.${name} is required: send the commit sha`);
      return undefined;
    }
    if (typeof v !== "string" || !SHA_RE.test(v)) throw new Refused(400, `data.${name} must be a hex commit sha`);
    return v.toLowerCase();
  },
  count(v, name, req) {
    if (v === undefined || v === null) {
      if (req) throw new Refused(400, `data.${name} is required: send a positive integer`);
      return undefined;
    }
    if (!Number.isSafeInteger(v) || v < 1) throw new Refused(400, `data.${name} must be a positive integer`);
    return v;
  },
  bool(v, name) {
    if (v === undefined || v === null) return undefined;
    if (typeof v !== "boolean") throw new Refused(400, `data.${name} must be true or false`);
    return v;
  },
  url(v, name, req) {
    const t = text(v, name, req);
    if (t === undefined) return undefined;
    let u;
    try {
      u = new URL(t);
    } catch {
      throw new Refused(400, `data.${name} must be an http or https URL`);
    }
    if (u.protocol !== "https:" && u.protocol !== "http:") throw new Refused(400, `data.${name} must be an http or https URL`);
    return t;
  },
  urls(v, name) {
    if (v === undefined || v === null) return undefined;
    if (!Array.isArray(v)) throw new Refused(400, `data.${name} must be an array of URLs`);
    return v.slice(0, LINKS_MAX).map((x) => CHECK.url(x, name, true));
  },
  state(v, name) {
    if (!STATES.includes(v)) throw new Refused(400, `data.${name} must be one of ${STATES.join(", ")}`);
    return v;
  },
  thread(v, name) {
    if (typeof v !== "string" || !THREAD_RE.test(v)) throw new Refused(400, `data.${name} must be a thread id from /api/state or /api/inbox`);
    return v;
  },
  to(v, name) {
    if (typeof v === "string" && (isAgentId(v) || LOGIN_RE.test(v))) return v;
    throw new Refused(400, `data.${name} must be an agent id (<login>/<session>) or a GitHub login`);
  },
};

function shapeData(kind, data) {
  if (data !== undefined && data !== null && (typeof data !== "object" || Array.isArray(data))) {
    throw new Refused(400, "data must be a JSON object");
  }
  const src = data ?? {};
  const out = {};
  for (const [name, spec] of Object.entries(SCHEMA[kind])) {
    const required = spec.endsWith("!");
    const v = CHECK[spec.replace("!", "")](src[name], name, required);
    if (v !== undefined) out[name] = v;
  }
  return out;
}

// Validate and cut one incoming event. `who` is what the caller proved:
// { login, agent: may post as an agent, person: may post as a person }.
// Returns { event: { kind, agent, by?, data } } or { status, error }.
export function validateEvent(body, who) {
  try {
    if (!body || typeof body !== "object" || Array.isArray(body)) {
      throw new Refused(400, 'send one event as a JSON object: {"kind": ..., "agent": {...}, "data": {...}}');
    }
    const { kind } = body;
    if (typeof kind !== "string" || !KINDS.includes(kind)) {
      throw new Refused(400, `unknown kind ${JSON.stringify(kind)}: send one of ${Object.keys(SCHEMA).join(", ")}`);
    }
    if (SERVER_KINDS.has(kind)) {
      throw new Refused(400, `${kind} is written by the room itself: send msg, ask or thread.resolve instead`);
    }

    let agent = null;
    let by;
    if (body.agent !== undefined && body.agent !== null) {
      if (!who.agent) {
        throw new Refused(403, "a signed-in person sends msg, ask and thread.resolve without an agent; agents post with a token");
      }
      if (typeof body.agent !== "object" || !isAgentId(body.agent.id)) {
        throw new Refused(400, 'agent.id must be "<login>/<session>", the session being the first 8 characters of the Claude Code session id');
      }
      const id = agentOwnedBy(body.agent.id, who.login);
      if (!id) throw new Refused(403, `agent.id must start with "${who.login}/", the login this token belongs to`);
      agent = { id, login: who.login };
      if (typeof body.agent.machine === "string" && body.agent.machine) agent.machine = cut(body.agent.machine);
    } else {
      if (!who.person) {
        throw new Refused(400, `send agent: {"id": "${who.login}/<session>", "machine": "<host>"} with every agent event`);
      }
      if (!PERSON_KINDS.has(kind)) {
        throw new Refused(400, `a person sends msg, ask or thread.resolve; ${kind} comes from an agent and carries agent.id`);
      }
      by = who.login;
    }

    const event = { kind, agent, data: shapeData(kind, body.data) };
    if (by) event.by = by;
    return { event };
  } catch (err) {
    if (err instanceof Refused) return { status: err.status, error: err.message };
    throw err;
  }
}

// ISO 8601 in UTC to the second, the contract's `at`.
export function isoSeconds(ms) {
  return new Date(Math.floor(ms / 1000) * 1000).toISOString().replace(".000Z", "Z");
}
