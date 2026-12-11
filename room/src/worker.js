// The Worker in front of the room: GitHub sign-in, cookies, the dev header,
// and forwarding /api/* to the room's one Durable Object. Static files (the
// floor, room/public/) are served by Workers assets before this runs, except
// for /api/* and /auth/*, which come here first (wrangler.jsonc).

import { Room } from "./room.js";
import { fail, json } from "./http.js";
import { LOGIN_RE } from "./logic/events.js";
import {
  SESSION_COOKIE, STATE_COOKIE, SESSION_TTL_S, STATE_TTL_S,
  bearer, cookie, hashToken, isLoopback, memberLogin, parseCookies, parseMembers,
  randomId, sameOrigin, signSession, verifySession,
} from "./logic/auth.js";

export { Room };

const DEV_SECRET = "orgami-room-dev-secret-not-for-deploys";
const USER_AGENT = "orgami-room";

function devMode(env, url) {
  return env.ROOM_DEV === "1" && isLoopback(url.hostname);
}

// The cookie-signing secret, or a Response saying how to set one.
function secretOf(env, url) {
  if (env.ROOM_SECRET && env.ROOM_SECRET.length >= 32) return env.ROOM_SECRET;
  if (!env.ROOM_SECRET && devMode(env, url)) return DEV_SECRET;
  return fail(500, "ROOM_SECRET is missing or shorter than 32 characters: run `orgami room deploy`, or `openssl rand -hex 32 | npx wrangler secret put ROOM_SECRET`");
}

function nowS() {
  return Math.floor(Date.now() / 1000);
}

// Who is calling, as the room should see it: { via, login?, hash?, kind? },
// null for nobody, or a Response refusing the call.
async function caller(request, env, url) {
  const members = parseMembers(env.ROOM_MEMBERS);
  const dev = devMode(env, url);

  const auth = request.headers.get("authorization");
  if (auth) {
    const token = bearer(auth);
    if (!token) return fail(401, "send the agent token as Authorization: Bearer <token>");
    return { via: "token", hash: await hashToken(token) };
  }

  const devLogin = request.headers.get("x-orgami-login");
  if (devLogin) {
    if (!dev) return fail(403, "X-Orgami-Login works only under wrangler dev with ROOM_DEV=1: sign in on the floor or send a token");
    if (!LOGIN_RE.test(devLogin)) return fail(400, "X-Orgami-Login must be a GitHub login");
    // An empty member list in development lets any login in, so the three
    // parts can be tried with made-up logins.
    const login = members.length ? memberLogin(members, devLogin) : devLogin;
    if (!login) return fail(403, `${devLogin} is not in ROOM_MEMBERS`);
    const kind = (request.headers.get("x-orgami-kind") ?? "").toLowerCase() === "person" ? "person" : "agent";
    return { via: "dev", login, kind };
  }

  const value = parseCookies(request.headers.get("cookie"))[SESSION_COOKIE];
  if (value) {
    const secret = secretOf(env, url);
    if (secret instanceof Response) return secret;
    const signed = await verifySession(value, secret, nowS());
    // Membership is read again on every call, so taking a login out of
    // ROOM_MEMBERS shuts its sessions without waiting for the cookie to expire.
    const login = signed && memberLogin(members, signed);
    if (login) return { via: "cookie", login };
  }
  return null;
}

async function api(request, env, url) {
  const who = await caller(request, env, url);
  if (who instanceof Response) return who;
  if (!who) {
    return fail(401, `sign in at ${url.origin}/auth/login, or send Authorization: Bearer <token> (create one on the floor with "connect a machine")`);
  }

  // A cookie rides along on any request the browser makes, so a write or a
  // live socket opened with one must come from the room's own page.
  if (who.via === "cookie") {
    const unsafe = request.method !== "GET" && request.method !== "HEAD";
    const origin = request.headers.get("origin");
    if (unsafe && !sameOrigin(origin, request.url)) {
      return fail(403, `cross-origin write refused: use the floor at ${url.origin}`);
    }
    if (url.pathname === "/api/live" && origin && !sameOrigin(origin, request.url)) {
      return fail(403, `cross-origin live feed refused: open the floor at ${url.origin}`);
    }
  }

  // Only the Worker speaks x-room-*: whatever a client sent under that prefix
  // is dropped before the claim is attached.
  const headers = new Headers();
  for (const [k, v] of request.headers) if (!k.toLowerCase().startsWith("x-room-")) headers.set(k, v);
  headers.set("x-room-who", JSON.stringify(who));

  const stub = env.ROOM.get(env.ROOM.idFromName(env.ROOM_NAME || "room"));
  return stub.fetch(new Request(url.toString(), {
    method: request.method,
    headers,
    body: request.method === "GET" || request.method === "HEAD" ? null : request.body,
  }));
}

function redirect(location, cookies = []) {
  const headers = new Headers({ location, "cache-control": "no-store" });
  for (const c of cookies) headers.append("set-cookie", c);
  return new Response(null, { status: 302, headers });
}

async function login(request, env, url) {
  // Development sign-in without a GitHub app: /auth/login?login=<login>.
  const devLogin = url.searchParams.get("login");
  if (devLogin && devMode(env, url)) {
    if (!LOGIN_RE.test(devLogin)) return fail(400, "login must be a GitHub login");
    const members = parseMembers(env.ROOM_MEMBERS);
    const name = members.length ? memberLogin(members, devLogin) : devLogin;
    if (!name) return fail(403, `${devLogin} is not in ROOM_MEMBERS`);
    const secret = secretOf(env, url);
    if (secret instanceof Response) return secret;
    return redirect("/", [cookie(SESSION_COOKIE, await signSession(name, secret, nowS()), SESSION_TTL_S)]);
  }

  if (!env.GITHUB_CLIENT_ID) {
    return fail(500, "GITHUB_CLIENT_ID is not set: run `orgami room deploy`, which creates the GitHub OAuth app settings, or `npx wrangler secret put GITHUB_CLIENT_ID`");
  }
  const state = randomId(16);
  const authorize = new URL("https://github.com/login/oauth/authorize");
  authorize.searchParams.set("client_id", env.GITHUB_CLIENT_ID);
  authorize.searchParams.set("redirect_uri", `${url.origin}/auth/callback`);
  authorize.searchParams.set("state", state);
  // No scope: the public profile is all the room reads, to learn the login.
  authorize.searchParams.set("scope", "");
  authorize.searchParams.set("allow_signup", "false");
  return redirect(authorize.toString(), [cookie(STATE_COOKIE, state, STATE_TTL_S)]);
}

async function callback(request, env, url) {
  const clear = cookie(STATE_COOKIE, "", 0);
  const code = url.searchParams.get("code");
  const state = url.searchParams.get("state");
  const expected = parseCookies(request.headers.get("cookie"))[STATE_COOKIE];
  if (!code || !state || !expected || state !== expected) {
    return fail(400, `the sign-in expired or did not start here: start again at ${url.origin}/auth/login`, {}, { "set-cookie": clear });
  }
  if (!env.GITHUB_CLIENT_ID || !env.GITHUB_CLIENT_SECRET) {
    return fail(500, "GITHUB_CLIENT_ID or GITHUB_CLIENT_SECRET is not set: run `orgami room deploy`");
  }
  const secret = secretOf(env, url);
  if (secret instanceof Response) return secret;

  const exchange = await fetch("https://github.com/login/oauth/access_token", {
    method: "POST",
    headers: { accept: "application/json", "content-type": "application/json", "user-agent": USER_AGENT },
    body: JSON.stringify({
      client_id: env.GITHUB_CLIENT_ID,
      client_secret: env.GITHUB_CLIENT_SECRET,
      code,
      redirect_uri: `${url.origin}/auth/callback`,
    }),
  });
  const grant = exchange.ok ? await exchange.json().catch(() => ({})) : {};
  if (!grant.access_token) {
    return fail(502, `GitHub refused the sign-in code (${grant.error ?? exchange.status}): start again at ${url.origin}/auth/login, and check the OAuth app's callback URL is ${url.origin}/auth/callback`, {}, { "set-cookie": clear });
  }
  const user = await fetch("https://api.github.com/user", {
    headers: { authorization: `Bearer ${grant.access_token}`, accept: "application/vnd.github+json", "user-agent": USER_AGENT },
  });
  const profile = user.ok ? await user.json().catch(() => ({})) : {};
  // The GitHub token is used for this one call and never stored.
  if (typeof profile.login !== "string") {
    return fail(502, `GitHub did not say who signed in (${user.status}): start again at ${url.origin}/auth/login`, {}, { "set-cookie": clear });
  }
  const name = memberLogin(parseMembers(env.ROOM_MEMBERS), profile.login);
  if (!name) {
    return fail(403, `${profile.login} is not a member of this room: ask its owner to add the login to ROOM_MEMBERS and run \`orgami room deploy\``, {}, { "set-cookie": clear });
  }
  return redirect("/", [clear, cookie(SESSION_COOKIE, await signSession(name, secret, nowS()), SESSION_TTL_S)]);
}

async function auth(request, env, url) {
  const route = `${request.method} ${url.pathname}`;
  if (route === "GET /auth/login") return login(request, env, url);
  if (route === "GET /auth/callback") return callback(request, env, url);
  if (route === "POST /auth/logout") {
    if (!sameOrigin(request.headers.get("origin"), request.url)) {
      return fail(403, `cross-origin sign-out refused: sign out from the floor at ${url.origin}`);
    }
    return json({ ok: true }, 200, { "set-cookie": cookie(SESSION_COOKIE, "", 0) });
  }
  return fail(404, "the sign-in routes are GET /auth/login, GET /auth/callback and POST /auth/logout");
}

export default {
  async fetch(request, env) {
    const url = new URL(request.url);
    try {
      if (url.pathname.startsWith("/auth/")) return await auth(request, env, url);
      if (url.pathname.startsWith("/api/")) return await api(request, env, url);
      return env.ASSETS.fetch(request);
    } catch (err) {
      console.error(err?.stack ?? err);
      return fail(500, "the room hit an error: try again, and if it repeats read `npx wrangler tail` for the stack");
    }
  },
};
