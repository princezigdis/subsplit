// SplitSub Edge Function: payments-verify  (Paystack, with Flutterwave kept for payments that started there)
// After the payment page sends the customer back, the website calls this with the payment reference.
// We ask the PROVIDER directly whether it succeeded (the browser's word is never trusted: a redirect is not proof),
// then the database credits the wallet ONCE. Safe to call many times.
// Deployed with "Verify JWT" OFF. Secrets: PAYSTACK_SECRET_KEY (and FLUTTERWAVE_SECRET_KEY while old payments may still settle)
const env = (k: string, d = "") => Deno.env.get(k) ?? d;
const SUPABASE_URL = env("SUPABASE_URL");
const PAYSTACK_SECRET = env("PAYSTACK_SECRET_KEY");
const PAYSTACK_API = env("PAYSTACK_API_BASE", "https://api.paystack.co");
const FLW_SECRET = env("FLUTTERWAVE_SECRET_KEY");
const FLW_API = env("FLUTTERWAVE_API_BASE", "https://api.flutterwave.com/v3");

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

// Which provider started this reference? (payments.provider; empty on payments made before the Paystack upgrade = Flutterwave)
async function providerOf(reference: string): Promise<string> {
  try {
    const r = await fetch(`${SUPABASE_URL}/rest/v1/payments?reference=eq.${encodeURIComponent(reference)}&select=provider`, { headers: SERVER });
    const rows = await r.json();
    const p = String(rows?.[0]?.provider ?? "").toUpperCase();
    if (p === "PAYSTACK" || p === "FLUTTERWAVE") return p;
  } catch { /* fall through */ }
  return FLW_SECRET ? "FLUTTERWAVE" : "PAYSTACK";   // no provider recorded = a payment from before the Paystack upgrade
}

const cors = {
  "Access-Control-Allow-Origin": "*",
  "Access-Control-Allow-Headers": "authorization, x-client-info, apikey, content-type",
  "Access-Control-Allow-Methods": "POST, OPTIONS",
};
const reply = (body: unknown, status = 200) =>
  new Response(JSON.stringify(body), { status, headers: { ...cors, "Content-Type": "application/json" } });

// When the customer pays Paystack's fee, tx.amount includes that fee; credit what was asked for.
function paidKobo(tx: { amount?: unknown; requested_amount?: unknown }): number {
  const amt = Math.round(Number(tx.amount));
  const req = Math.round(Number(tx.requested_amount));
  return Number.isFinite(req) && req > 0 && req <= amt ? req : amt;
}
async function finish(reference: string, tx: { amount_kobo: number; currency: string; id: string; channel: string }) {
  const result = await rpc("payment_complete", {
    p_reference: reference, p_paid_kobo: tx.amount_kobo, p_currency: tx.currency, p_provider_id: tx.id, p_channel: tx.channel,
  });
  if (result?.result === "FAILED") return reply({ status: "FAILED", message: "This payment could not be accepted." });
  if (result?.result === "UNKNOWN") return reply({ status: "FAILED", message: "We could not match this payment." }, 404);
  return reply({ status: "SUCCESS", ...result });
}

Deno.serve(async (req: Request) => {
  if (req.method === "OPTIONS") return new Response("ok", { headers: cors });
  if (req.method !== "POST") return reply({ error: "Use POST" }, 405);

  let reference = "";
  try { reference = String((await req.json()).reference ?? ""); } catch { /* empty */ }
  if (!/^[A-Za-z0-9._=-]{6,100}$/.test(reference)) return reply({ error: "Missing payment reference." }, 400);

  const provider = await providerOf(reference);
  try {
    if (provider === "PAYSTACK") {
      if (!PAYSTACK_SECRET) return reply({ error: "PAYSTACK_SECRET_KEY is not set." }, 500);
      const r = await fetch(`${PAYSTACK_API}/transaction/verify/${encodeURIComponent(reference)}`, { headers: { Authorization: `Bearer ${PAYSTACK_SECRET}` } });
      const j = await r.json().catch(() => ({}));
      const tx = j?.data;
      // Not found yet = the customer has not paid (or Paystack is still recording it).
      if (!r.ok || !j.status || !tx) return reply({ status: "PENDING", message: "We are still confirming your payment." });
      if (String(tx.reference) !== reference) return reply({ status: "FAILED", message: "We could not match this payment." }, 404);
      const st = String(tx.status || "").toLowerCase();
      if (st === "success") {
        return await finish(reference, { amount_kobo: paidKobo(tx), currency: String(tx.currency || ""), id: String(tx.id ?? ""), channel: String(tx.channel ?? "") });
      }
      if (st === "failed" || st === "reversed" || st === "abandoned") {
        await rpc("payment_fail", { p_reference: reference, p_status: st === "abandoned" ? "ABANDONED" : "FAILED", p_note: String(tx.gateway_response || st).slice(0, 200) });
        return reply({ status: st === "abandoned" ? "CANCELLED" : "FAILED", message: "The payment did not go through. No money was taken." });
      }
      return reply({ status: "PENDING", message: "Your bank is still confirming the payment." });   // ongoing / pending / processing / queued
    }

    // ---- Flutterwave (payments that were started before the Paystack upgrade) ----
    if (!FLW_SECRET) return reply({ error: "FLUTTERWAVE_SECRET_KEY is not set." }, 500);
    const r = await fetch(`${FLW_API}/transactions/verify_by_reference?tx_ref=${encodeURIComponent(reference)}`, { headers: { Authorization: `Bearer ${FLW_SECRET}` } });
    const j = await r.json().catch(() => ({}));
    if (!r.ok || j.status !== "success" || !j.data) return reply({ status: "PENDING", message: "We are still confirming your payment." });
    const tx = j.data;
    const st = String(tx.status || "").toLowerCase();
    if (st === "successful" || st === "completed") {
      if (String(tx.tx_ref) !== reference) return reply({ status: "FAILED", message: "We could not match this payment." }, 404);
      return await finish(reference, { amount_kobo: Math.round(Number(tx.amount) * 100), currency: String(tx.currency || ""), id: String(tx.id ?? ""), channel: String(tx.payment_type ?? "") });
    }
    if (st === "failed" || st === "cancelled") {
      await rpc("payment_fail", { p_reference: reference, p_status: st === "cancelled" ? "ABANDONED" : "FAILED", p_note: String(tx.processor_response || st).slice(0, 200) });
      return reply({ status: st === "cancelled" ? "CANCELLED" : "FAILED", message: "The payment did not go through. No money was taken." });
    }
    return reply({ status: "PENDING", message: "Your bank is still confirming the payment." });
  } catch (e) {
    return reply({ status: "ERROR", message: (e as Error).message }, 500);
  }
});
