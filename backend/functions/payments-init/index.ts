// SplitSub Edge Function: payments-init  (Paystack, with Flutterwave kept as a fallback until Paystack is set up)
// Starts a card / bank-transfer / USSD payment. The AMOUNT is decided by the database, never by the browser:
//   TOPUP -> amount checked against the platform's min/max
//   SEAT  -> shared-renewal listings: prorated amount + service fee (optionally minus the wallet balance); older listings: seat price x months + fee
// Deployed with "Verify JWT" OFF (this function checks the user's login itself).
// Setup check: open https://YOUR-PROJECT.supabase.co/functions/v1/payments-init in a browser.
// Secrets: PAYSTACK_SECRET_KEY (preferred) or FLUTTERWAVE_SECRET_KEY (legacy fallback), SITE_URL.
// PAYSTACK_PUBLIC_KEY is optional: the hosted Paystack page used here does not need it in the browser.
const env = (k: string, d = "") => Deno.env.get(k) ?? d;
const SUPABASE_URL = env("SUPABASE_URL");
const PAYSTACK_SECRET = env("PAYSTACK_SECRET_KEY");
const PAYSTACK_API = env("PAYSTACK_API_BASE", "https://api.paystack.co");
const FLW_SECRET = env("FLUTTERWAVE_SECRET_KEY");
const FLW_API = env("FLUTTERWAVE_API_BASE", "https://api.flutterwave.com/v3");
const SITE_URL = env("SITE_URL");
const PROVIDER = PAYSTACK_SECRET ? "PAYSTACK" : FLW_SECRET ? "FLUTTERWAVE" : "";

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

async function rpc(fn: string, args: Record<string, unknown>) {
  const r = await fetch(`${SUPABASE_URL}/rest/v1/rpc/${fn}`, {
    method: "POST",
    headers: { ...SERVER, "Content-Type": "application/json" },
    body: JSON.stringify(args),
  });
  const text = await r.text();
  const data = text ? JSON.parse(text) : null;
  if (!r.ok) throw new Error(data?.message || "Database error");
  return data;
}

const cors = {
  "Access-Control-Allow-Origin": "*",
  "Access-Control-Allow-Headers": "authorization, x-client-info, apikey, content-type",
  "Access-Control-Allow-Methods": "POST, OPTIONS",
};
const reply = (body: unknown, status = 200) =>
  new Response(JSON.stringify(body), { status, headers: { ...cors, "Content-Type": "application/json" } });

function keyState(secret: string, testPrefix: string, livePrefix: string) {
  if (!secret) return "missing";
  if (secret.startsWith(testPrefix)) return "test";
  if (secret.startsWith(livePrefix)) return "live";
  return "wrong key format";
}

Deno.serve(async (req: Request) => {
  if (req.method === "OPTIONS") return new Response("ok", { headers: cors });

  if (req.method === "GET") {
    let database = false;
    try { database = (await rpc("payment_fail", { p_reference: "SETUP-CHECK", p_status: "FAILED", p_note: "" }))?.result === "UNKNOWN"; } catch { /* no access */ }
    const paystack = keyState(PAYSTACK_SECRET, "sk_test_", "sk_live_");
    const flutterwave = keyState(FLW_SECRET, "FLWSECK_TEST", "FLWSECK-");
    const ready = database && /^https:\/\//.test(SITE_URL) && (paystack === "test" || paystack === "live" || (!PAYSTACK_SECRET && (flutterwave === "test" || flutterwave === "live")));
    return reply({
      ready, database: database ? "ok" : "not connected", active_provider: PROVIDER || "none",
      paystack_secret_key: paystack, paystack_public_key: env("PAYSTACK_PUBLIC_KEY") ? "set (optional)" : "not set (optional)",
      flutterwave_key: flutterwave, site_url: SITE_URL || "missing",
    });
  }
  if (req.method !== "POST") return reply({ error: "Use POST" }, 405);
  if (!PROVIDER || !SITE_URL) return reply({ error: "Payments are not set up yet (missing PAYSTACK_SECRET_KEY or SITE_URL)." }, 500);

  const token = (req.headers.get("Authorization") || "").replace(/^Bearer\s+/i, "");
  if (!token) return reply({ error: "Please sign in first." }, 401);
  const who = await fetch(`${SUPABASE_URL}/auth/v1/user`, { headers: { apikey: SERVER.apikey, Authorization: `Bearer ${token}` } });
  if (!who.ok) return reply({ error: "Your session expired. Please sign in again." }, 401);
  const user = await who.json();

  let body: { purpose?: string; amount_kobo?: number; listing_id?: string; contact?: string; months?: number; start_date?: string;
              include_next?: boolean; use_wallet?: boolean; agree?: string } = {};
  try { body = await req.json(); } catch { /* empty body */ }
  const purpose = body.purpose === "SEAT" ? "SEAT" : "TOPUP";
  // Seat checkout always needs the buyer's agreement (the database re-checks the version). An older cached page sends none.
  if (purpose === "SEAT" && typeof body.agree !== "string") return reply({ error: "Please accept the agreement to continue (refresh the page if you do not see it)." }, 400);

  try {
    const paused = await rpc("maintenance_on", {});
    if (paused) return reply({ error: "Payments are paused for maintenance. " + paused }, 503);

    // Seat payments carry the listing code (e.g. SS-NET001-...), so they are easy to match with our order numbers.
    // It is only a label: the lookup failing never blocks a payment.
    let tag = "";
    if (purpose === "SEAT" && PROVIDER === "PAYSTACK" && body.listing_id) {
      try {
        const code = String(await rpc("listing_code", { p_listing: body.listing_id }) || "");
        if (/^[A-Z0-9]{4,12}$/.test(code)) tag = code;
      } catch { /* no label */ }
    }
    // Secure, unguessable, unique reference (random). The database also enforces uniqueness.
    const reference = "SS-" + (tag ? tag + "-" : "") + crypto.randomUUID().replace(/-/g, "").slice(0, 20).toUpperCase();
    const p = await rpc("payment_create", {
      p_user: user.id, p_reference: reference, p_purpose: purpose,
      p_amount_kobo: purpose === "TOPUP" ? Math.round(Number(body.amount_kobo) || 0) : null,
      p_listing: purpose === "SEAT" ? body.listing_id ?? null : null,
      p_contact: String(body.contact ?? "").slice(0, 120),
      p_months: purpose === "SEAT" ? Math.round(Number(body.months) || 1) : 1,
      p_start: purpose === "SEAT" && /^\d{4}-\d{2}-\d{2}$/.test(String(body.start_date ?? "")) ? body.start_date : null,
      p_include_next: purpose === "SEAT" && body.include_next === true,
      p_use_wallet: purpose === "SEAT" && body.use_wallet === true,
      p_agree: purpose === "SEAT" && typeof body.agree === "string" ? body.agree.slice(0, 40) : null,
      p_provider: PROVIDER,
    });
    const email = String(p.email || user.email || "");
    const title = purpose === "SEAT" ? "Reserve your seat" : "Add money to your wallet";

    if (PROVIDER === "PAYSTACK") {
      // Paystack takes the amount in KOBO. The customer comes back to callback_url with ?reference=...&trxref=...
      const r = await fetch(`${PAYSTACK_API}/transaction/initialize`, {
        method: "POST",
        headers: { Authorization: `Bearer ${PAYSTACK_SECRET}`, "Content-Type": "application/json" },
        body: JSON.stringify({
          email, amount: Number(p.amount_kobo), currency: "NGN", reference,
          callback_url: SITE_URL,
          metadata: { user_id: user.id, purpose, listing_id: body.listing_id ?? null, custom_fields: [{ display_name: "Payment for", variable_name: "payment_for", value: title }, ...(tag ? [{ display_name: "Listing", variable_name: "listing", value: tag }] : [])] },
        }),
      });
      const j = await r.json().catch(() => ({}));
      if (!r.ok || !j.status || !j.data?.authorization_url) {
        await rpc("payment_fail", { p_reference: reference, p_status: "FAILED", p_note: String(j.message || "Paystack could not start the payment").slice(0, 200) });
        return reply({ error: "We couldn't start the payment. Please try again." }, 502);
      }
      return reply({ authorization_url: j.data.authorization_url, reference, amount_kobo: p.amount_kobo, provider: "PAYSTACK" });
    }

    // Legacy fallback (until PAYSTACK_SECRET_KEY is added). Flutterwave takes the amount in NAIRA.
    const r = await fetch(`${FLW_API}/payments`, {
      method: "POST",
      headers: { Authorization: `Bearer ${FLW_SECRET}`, "Content-Type": "application/json" },
      body: JSON.stringify({
        tx_ref: reference, amount: Number(p.amount_kobo) / 100, currency: "NGN", redirect_url: SITE_URL,
        customer: { email, name: "SplitSub user" },
        customizations: { title: "SplitSub", description: title, logo: SITE_URL.replace(/\/+$/, "") + "/logo-mark.svg" },
        meta: { user_id: user.id, purpose, listing_id: body.listing_id ?? null },
      }),
    });
    const j = await r.json().catch(() => ({}));
    if (!r.ok || j.status !== "success" || !j.data?.link) {
      await rpc("payment_fail", { p_reference: reference, p_status: "FAILED", p_note: String(j.message || "Flutterwave could not start the payment").slice(0, 200) });
      return reply({ error: "We couldn't start the payment. Please try again." }, 502);
    }
    return reply({ authorization_url: j.data.link, reference, amount_kobo: p.amount_kobo, provider: "FLUTTERWAVE" });
  } catch (e) {
    return reply({ error: (e as Error).message }, 400);
  }
});
