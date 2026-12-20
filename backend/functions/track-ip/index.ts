// SplitSub Edge Function: track-ip
// Called by the app after sign-in. Reads the visitor's network address from the request, checks the user's login,
// and hands both to the database (risk_record_ip), which warns, flags or blocks as set in the admin Risk page.
// Deployed with "Verify JWT" OFF (this function checks the login itself). Needs no extra secrets.
const env = (k: string, d = "") => Deno.env.get(k) ?? d;
const SUPABASE_URL = env("SUPABASE_URL");

function serverHeaders(): Record<string, string> {
  try {
    const keys = JSON.parse(env("SUPABASE_SECRET_KEYS", "{}"));
    const k = keys.default ?? Object.values(keys)[0];
    if (typeof k === "string" && k) return { apikey: k };
  } catch { /* not set */ }
  const legacy = env("SUPABASE_SERVICE_ROLE_KEY");
  return { apikey: legacy, Authorization: `Bearer ${legacy}` };
}
const SERVER = serverHeaders();

const cors = {
  "Access-Control-Allow-Origin": "*",
  "Access-Control-Allow-Headers": "authorization, x-client-info, apikey, content-type",
  "Access-Control-Allow-Methods": "POST, OPTIONS",
};
const reply = (body: unknown, status = 200) =>
  new Response(JSON.stringify(body), { status, headers: { ...cors, "Content-Type": "application/json" } });

function clientIp(req: Request): string {
  const h = req.headers;
  const raw = h.get("cf-connecting-ip") || (h.get("x-forwarded-for") || "").split(",")[0] || h.get("x-real-ip") || "";
  return raw.trim().slice(0, 64);
}

Deno.serve(async (req: Request) => {
  if (req.method === "OPTIONS") return new Response("ok", { headers: cors });
  if (req.method !== "POST") return reply({ error: "Use POST" }, 405);
  const token = (req.headers.get("Authorization") || "").replace(/^Bearer\s+/i, "");
  if (!token) return reply({ error: "Please sign in first." }, 401);
  const who = await fetch(`${SUPABASE_URL}/auth/v1/user`, { headers: { apikey: SERVER.apikey, Authorization: `Bearer ${token}` } });
  if (!who.ok) return reply({ error: "Your session expired. Please sign in again." }, 401);
  const user = await who.json();
  const ip = clientIp(req);
  if (!ip) return reply({ blocked: false, warned: false, accounts: 0 });
  const r = await fetch(`${SUPABASE_URL}/rest/v1/rpc/risk_record_ip`, {
    method: "POST",
    headers: { ...SERVER, "Content-Type": "application/json" },
    body: JSON.stringify({ p_user: user.id, p_ip: ip }),
  });
  const text = await r.text();
  if (!r.ok) return reply({ blocked: false, warned: false, accounts: 0 }); // never lock a user out because the check failed
  return reply(text ? JSON.parse(text) : { blocked: false, warned: false, accounts: 0 });
});
