// SplitSub Edge Function: track-visit
// Called once when someone lands on the site (and again after they sign in, to attach their name).
// Records: time, network address (IP), country/city when known, device, browser, language, time zone, screen size and where they came from.
// Deployed with "Verify JWT" OFF: it is public on purpose (visitors are not signed in). Nothing is returned to the visitor.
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
const ok = () => new Response("{}", { status: 200, headers: { ...cors, "Content-Type": "application/json" } });
const cut = (v: unknown, n: number) => (typeof v === "string" ? v.trim().slice(0, n) : "");

function clientIp(req: Request): string {
  const h = req.headers;
  const raw = h.get("cf-connecting-ip") || (h.get("x-forwarded-for") || "").split(",")[0] || h.get("x-real-ip") || "";
  return raw.trim().slice(0, 64);
}
function parseUA(ua: string) {
  const u = ua || "";
  const browser = /EdgA?\/|Edg\//.test(u) ? "Edge" : /OPR\/|Opera/.test(u) ? "Opera" : /SamsungBrowser/.test(u) ? "Samsung Internet" : /UCBrowser/.test(u) ? "UC Browser"
    : /FBAN|FBAV|FB_IAB/.test(u) ? "Facebook app" : /Instagram/.test(u) ? "Instagram app" : /TikTok|musical_ly/.test(u) ? "TikTok app"
    : /CriOS|Chrome\//.test(u) ? "Chrome" : /FxiOS|Firefox\//.test(u) ? "Firefox" : /Safari\//.test(u) ? "Safari" : u ? "Other" : "";
  const os = /Windows/.test(u) ? "Windows" : /Android/.test(u) ? "Android" : /iPhone|iPad|iPod/.test(u) ? "iOS" : /Mac OS X|Macintosh/.test(u) ? "macOS" : /Linux/.test(u) ? "Linux" : u ? "Other" : "";
  const device = /iPad|Tablet/.test(u) ? "Tablet" : /Mobi|Android|iPhone/.test(u) ? "Phone" : u ? "Computer" : "";
  const bot = /bot|crawl|spider|slurp|facebookexternalhit|preview|headless/i.test(u);
  return { browser, os, device, bot };
}
const rest = (path: string, init: RequestInit = {}) =>
  fetch(`${SUPABASE_URL}/rest/v1/${path}`, { ...init, headers: { ...SERVER, "Content-Type": "application/json", ...(init.headers || {}) } });

Deno.serve(async (req: Request) => {
  if (req.method === "OPTIONS") return new Response("ok", { headers: cors });
  if (req.method !== "POST") return ok();
  try {
    const b = await req.json().catch(() => ({}));
    const ua = cut(req.headers.get("user-agent"), 300);
    const p = parseUA(ua);
    if (p.bot) return ok();
    const ip = clientIp(req);
    const session = cut(b.session_id, 64);
    const visitor = cut(b.visitor_id, 64);
    if (!visitor || !session) return ok();

    // Who is it? Only if they are signed in.
    let userId: string | null = null;
    const token = (req.headers.get("authorization") || "").replace(/^Bearer\s+/i, "");
    if (token && token.split(".").length === 3) {
      const who = await fetch(`${SUPABASE_URL}/auth/v1/user`, { headers: { apikey: SERVER.apikey, Authorization: `Bearer ${token}` } }).catch(() => null);
      if (who && who.ok) { const u = await who.json().catch(() => null); if (u && u.id) userId = u.id; }
    }

    // After sign-in: attach the person to this visit instead of adding a new row.
    if (b.identify) {
      if (userId) await rest(`site_visits?session_id=eq.${encodeURIComponent(session)}&user_id=is.null`, { method: "PATCH", body: JSON.stringify({ user_id: userId }), headers: { Prefer: "return=minimal" } });
      return ok();
    }

    // Simple protection: ignore a network that sends more than 30 visits a minute.
    if (ip) {
      const since = new Date(Date.now() - 60000).toISOString();
      const c = await rest(`site_visits?ip=eq.${encodeURIComponent(ip)}&created_at=gte.${since}&select=id`, { headers: { Prefer: "count=exact", Range: "0-0" } });
      const total = Number((c.headers.get("content-range") || "").split("/")[1] || 0);
      if (total > 30) return ok();
    }
    // Already recorded this visit (page refresh)?
    const dup = await rest(`site_visits?session_id=eq.${encodeURIComponent(session)}&select=id&limit=1`);
    if (dup.ok && (await dup.json()).length) return ok();
    const first = await rest(`site_visits?visitor_id=eq.${encodeURIComponent(visitor)}&select=id&limit=1`);
    const isNew = first.ok ? (await first.json()).length === 0 : false;

    const ref = cut(b.referrer, 300);
    let refHost = "";
    try { if (ref) { refHost = new URL(ref).hostname.replace(/^www\./, ""); if (refHost.endsWith("splitsub.app")) refHost = ""; } } catch { /* ignore */ }
    const q = b.q && typeof b.q === "object" ? b.q : {};
    const geo = b.geo && typeof b.geo === "object" ? b.geo : {};
    const country = req.headers.get("cf-ipcountry") || geo.country || "";
    const city = req.headers.get("cf-ipcity") || geo.city || "";
    const region = req.headers.get("cf-region") || geo.region || "";
    const row = {
      visitor_id: visitor, session_id: session, user_id: userId, path: cut(b.path, 120), referrer: ref, ref_host: refHost,
      utm_source: cut(q.utm_source, 80), utm_medium: cut(q.utm_medium, 80), utm_campaign: cut(q.utm_campaign, 120),
      ad_click: !!q.fbclid || /fb|facebook|instagram|meta/i.test(cut(q.utm_source, 80)),
      ip, country: cut(country, 8), city: cut(city, 80), region: cut(region, 80),
      ua, browser: p.browser, os: p.os, device: p.device, screen: cut(b.screen, 20), lang: cut(b.lang, 20), tz: cut(b.tz, 60), is_new: isNew,
    };
    await rest("site_visits", { method: "POST", body: JSON.stringify(row), headers: { Prefer: "return=minimal" } });
    if (Math.random() < 0.01) await rest("rpc/site_visits_purge", { method: "POST", body: "{}" }).catch(() => {});
  } catch { /* tracking must never affect the visitor */ }
  return ok();
});
