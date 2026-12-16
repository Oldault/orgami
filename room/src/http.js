// JSON in and out. Every error body is {"error": "<what to do next>"}.

export function json(body, status = 200, headers = {}) {
  return new Response(JSON.stringify(body), {
    status,
    headers: { "content-type": "application/json; charset=utf-8", "cache-control": "no-store", ...headers },
  });
}

export function fail(status, error, extra = {}, headers = {}) {
  return json({ error, ...extra }, status, headers);
}

export const MAX_BODY = 64 * 1024;

const TOO_BIG = `the body is over ${MAX_BODY} bytes: send one event at a time, with text under 2,000 characters`;

// The parsed JSON body, or a Response to return as is. The size is counted in
// bytes, as the limit is stated, before anything is parsed.
export async function readJson(request, max = MAX_BODY, tooBig = TOO_BIG) {
  const declared = Number(request.headers.get("content-length") ?? 0);
  if (declared > max) return fail(413, tooBig);
  const bytes = await request.arrayBuffer();
  if (bytes.byteLength > max) return fail(413, tooBig);
  const raw = new TextDecoder().decode(bytes);
  if (!raw) return {};
  try {
    return JSON.parse(raw);
  } catch {
    return fail(400, "the body is not JSON: send Content-Type: application/json and a JSON object");
  }
}
