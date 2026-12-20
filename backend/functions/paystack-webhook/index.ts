// =====================================================================
//  SplitSub Edge Function: paystack-webhook
//  Paystack calls this when a payment succeeds (backup in case the
//  customer closes their browser before returning to the site).
//  1. Checks the request really came from Paystack (HMAC SHA-512 signature).
//  2. Asks Paystack again to confirm the payment.
//  3. Database credits it ONCE. Duplicate webhooks change nothing.
//  Deploy as "paystack-webhook". Turn OFF "Verify JWT".
//  In Paystack: Settings -> API Keys & Webhooks -> Webhook URL =
//    https://YOUR-PROJECT.supabase.co/functions/v1/paystack-webhook
//  Secrets: PAYSTACK_SECRET_KEY, and optionally FORWARD_WEBHOOK_URL.
//  Shared business: one Paystack business can have only ONE webhook URL. Any event that is not
//  a SplitSub payment is passed on, unchanged and with the original signature, to FORWARD_WEBHOOK_URL
//  (the other site that uses the same Paystack business). If that site is down we answer 500 so
//  Paystack retries; this never touches SplitSub's own payments.
// =====================================================================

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
const PAYSTACK_SECRET = env("PAYSTACK_SECRET_KEY");
const FORWARD_URL = env("FORWARD_WEBHOOK_URL");
const PAYSTACK_API = env("PAYSTACK_API_BASE", "https://api.paystack.co");

async function hmacSha512Hex(text: string, key: string) {
  const k = await crypto.subtle.importKey("raw", new TextEncoder().encode(key), { name: "HMAC", hash: "SHA-512" }, false, ["sign"]);
  const sig = await crypto.subtle.sign("HMAC", k, new TextEncoder().encode(text));
  return Array.from(new Uint8Array(sig)).map((b) => b.toString(16).padStart(2, "0")).join("");
}
function sameText(a: string, b: string) {
  if (a.length !== b.length) return false;
  let diff = 0;
  for (let i = 0; i < a.length; i++) diff |= a.charCodeAt(i) ^ b.charCodeAt(i);
  return diff === 0;
}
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

// When the customer pays Paystack's fee, tx.amount includes that fee; credit what was asked for.
function paidKobo(tx: { amount?: unknown; requested_amount?: unknown }): number {
  const amt = Math.round(Number(tx.amount));
  const req = Math.round(Number(tx.requested_amount));
  return Number.isFinite(req) && req > 0 && req <= amt ? req : amt;
}
async function isOurs(reference: string): Promise<boolean> {
  if (reference.startsWith("SS-")) return true;
  try {
    const r = await fetch(`${SUPABASE_URL}/rest/v1/payments?reference=eq.${encodeURIComponent(reference)}&select=reference&limit=1`, { headers: SERVER });
    const rows = r.ok ? await r.json() : [];
    return Array.isArray(rows) && rows.length > 0;
  } catch { return false; }
}
// If the customer paid Paystack's fee, charge.success carries amount = price + fee and requested_amount = price.
// Hand the other site the price, signed again with the same key. If the fee was NOT added (you absorb it),
// amount equals requested_amount and the event goes through untouched with its original signature.
async function adjustForFee(raw: string, signature: string): Promise<{ raw: string; signature: string }> {
  try {
    const ev = JSON.parse(raw);
    const d = ev?.data;
    const amt = Number(d?.amount), req = Number(d?.requested_amount);
    if (ev?.event === "charge.success" && Number.isFinite(amt) && Number.isFinite(req) && req > 0 && req < amt) {
      d.amount = req;
      const out = JSON.stringify(ev);
      return { raw: out, signature: await hmacSha512Hex(out, PAYSTACK_SECRET) };
    }
  } catch { /* send as it came */ }
  return { raw, signature };
}
async function forward(raw0: string, signature0: string): Promise<boolean> {
  const { raw, signature } = await adjustForFee(raw0, signature0);
  for (let i = 0; i < 2; i++) {
    try {
      const r = await fetch(FORWARD_URL, {
        method: "POST", body: raw, signal: AbortSignal.timeout(8000),
        headers: { "Content-Type": "application/json", "x-paystack-signature": signature },
      });
      if (r.ok) return true;
    } catch { /* try again */ }
  }
  return false;
}

Deno.serve(async (req: Request) => {
  if (req.method !== "POST") return new Response("Use POST", { status: 405 });
  if (!PAYSTACK_SECRET) return new Response("Not configured", { status: 500 });

  const raw = await req.text();
  const signature = req.headers.get("x-paystack-signature") || "";
  if (!signature || !sameText(await hmacSha512Hex(raw, PAYSTACK_SECRET), signature)) {
    return new Response("Invalid signature", { status: 401 });
  }

  let event: { event?: string; data?: { reference?: string } } = {};
  try { event = JSON.parse(raw); } catch { return new Response("Bad JSON", { status: 400 }); }
  const ref0 = event.data?.reference ? String(event.data.reference) : "";
  if (FORWARD_URL && !(ref0 && await isOurs(ref0))) {
    return (await forward(raw, signature)) ? new Response("forwarded", { status: 200 }) : new Response("forward failed", { status: 500 });
  }
  if (event.event !== "charge.success" || !event.data?.reference) return new Response("ignored", { status: 200 });

  const reference = String(event.data.reference);
  if (!/^[A-Za-z0-9._=-]{6,100}$/.test(reference)) return new Response("ignored", { status: 200 });   // not one of ours
  // Never trust the webhook body for the amount: re-check with Paystack.
  const r = await fetch(`${PAYSTACK_API}/transaction/verify/${encodeURIComponent(reference)}`, {
    headers: { Authorization: `Bearer ${PAYSTACK_SECRET}` },
  });
  const j = await r.json().catch(() => ({}));
  const tx = j?.data;
  if (!r.ok || !j.status || tx?.status !== "success" || String(tx.reference) !== reference) return new Response("not successful", { status: 200 });

  try {
    await rpc("payment_complete", {
      p_reference: reference, p_paid_kobo: paidKobo(tx), p_currency: String(tx.currency || ""),
      p_provider_id: String(tx.id ?? ""), p_channel: String(tx.channel ?? ""),
    });
    return new Response("ok", { status: 200 });
  } catch (e) {
    // 500 makes Paystack retry later. payment_complete is safe to repeat.
    return new Response((e as Error).message, { status: 500 });
  }
});
