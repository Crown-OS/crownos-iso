import { fetchFromBucket } from "./bucket.js";

// A single object commits both responses. Clients fetching separately verify the pair
// and retry if promotion fell between requests.
export async function catalogResponse(request, env, name) {
  const headers = {
    "Access-Control-Allow-Origin": "*",
    "Access-Control-Expose-Headers": "X-CrownOS-Signature",
    "Cache-Control": "no-store",
  };
  const unavailable = () => new Response(null, { status: 503, headers });
  const envelope = await fetchFromBucket(env, "catalog.current");
  if (!envelope.ok) {
    await envelope.body?.cancel();
    if (envelope.status === 404) return new Response(null, { status: 404, headers });
    return unavailable();
  }
  const result = await envelope.json().catch(() => null);
  if (typeof result?.catalog !== "string" || !/^[a-f0-9]{128}$/.test(result?.signature)) {
    return unavailable();
  }
  const metadata = name === "catalog.json";
  headers["Content-Type"] = metadata ? "application/json" : "text/plain";
  headers["X-CrownOS-Signature"] = result.signature;
  const body = metadata ? result.catalog : result.signature;
  return new Response(request.method === "HEAD" ? null : body, { headers });
}
