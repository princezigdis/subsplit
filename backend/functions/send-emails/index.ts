// SplitSub Edge Function: send-emails
// Sends the branded emails queued by the database (email_outbox).
// Called every minute by pg_cron with a private token. Deployed with Verify JWT OFF; it checks the token itself.
// Secrets: RESEND_API_KEY, EMAIL_FROM (e.g. SplitSub <hello@splitsub.app>), SITE_URL, BREVO_API_KEY (backup sender).
const env = (k: string, d = "") => Deno.env.get(k) ?? d;
const SUPABASE_URL = env("SUPABASE_URL");
const RESEND = env("RESEND_API_KEY");
const BREVO = env("BREVO_API_KEY").trim();
const FROM = env("EMAIL_FROM", "SplitSub <onboarding@resend.dev>");
const SITE = env("SITE_URL").replace(/\/?$/, "/");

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
    method: "POST", headers: { ...SERVER, "Content-Type": "application/json" }, body: JSON.stringify(args),
  });
  const t = await r.text();
  const d = t ? JSON.parse(t) : null;
  if (!r.ok) throw new Error(d?.message || "Database error");
  return d;
}

const esc = (s: string) => s.replace(/[&<>"']/g, (c) => ({ "&": "&amp;", "<": "&lt;", ">": "&gt;", '"': "&quot;", "'": "&#39;" }[c]!));
const HEADINGS: Record<string, string> = {
  PAYMENT_SUCCESS: "Payment confirmed", PAYMENT_FAILED: "Payment not completed", SUBSCRIPTION_JOINED: "Purchase confirmed",
  SUBSCRIPTION_RENEWED: "Renewal confirmed", NEW_MEMBER: "You have a new order", ACCESS_AVAILABLE: "Your access is ready",
  EXPIRING: "Your seat ends soon", EXPIRING_HOST: "A member's seat ends soon", EARNING_AVAILABLE: "Earnings ready to withdraw",
  REFUND: "Refund processed", WITHDRAWAL_REQUESTED: "Withdrawal requested", WITHDRAWAL_APPROVED: "Withdrawal approved",
  WITHDRAWAL_PAID: "Withdrawal sent", WITHDRAWAL_REJECTED: "Withdrawal update", DISPUTE_OPENED: "A report was opened",
  DISPUTE_RESOLVED: "Your report was resolved", DISPUTE_PROOF: "Update on your report", LISTING_APPROVED: "Listing update",
  LISTING_REJECTED: "Listing needs changes", LISTING_SUSPENDED: "Listing suspended", REFERRAL_REWARD: "You earned a reward",
  REQUEST_ADDED: "Good news: it's now on SplitSub", REQUEST_DECLINED: "About your request", ADMIN_CREDIT: "Money added to your wallet",
  ADJUSTMENT: "Wallet update", SUPPORT_REPLY: "Support replied", ADMIN_ALERT: "Admin alert",
  UNREAD_MESSAGE: "You have an unread message", ACCESS_REQUEST: "A member needs your help", ORDER_COMPLETED: "Order completed",
  PROOF_APPROVED: "Proof approved", PROOF_REJECTED: "Proof needs changes", HOST_RENEW_ASK: "Will you keep sharing?",
  HOST_NOT_RENEWING: "A host is not renewing", AUTO_RENEW_FAILED: "Auto-renew did not go through", SEAT_MOVED: "Your seat was moved",
  MOVE_PAYMENT: "Action needed on your seat", CREATOR_PAYOUT: "Creator payout update",
};

function html(type: string, subject: string, body: string) {
  const h = HEADINGS[type] || subject;
  return `<!doctype html><html><body style="margin:0;background:#f4f3fb;font-family:Arial,Helvetica,sans-serif;color:#1f1d3a">
<table width="100%" cellpadding="0" cellspacing="0"><tr><td align="center" style="padding:24px 12px">
<table width="100%" style="max-width:480px;background:#fff;border-radius:18px;overflow:hidden" cellpadding="0" cellspacing="0">
<tr><td style="background:#5B5BD6;padding:18px 24px"><img src="${SITE}logo-email.png" alt="SplitSub" height="32" style="display:block;border:0"></td></tr>
<tr><td style="padding:24px"><h2 style="margin:0 0 8px;font-size:20px">${esc(h)}</h2>
<p style="margin:0 0 6px;font-weight:bold;font-size:15px">${esc(subject)}</p>
<p style="margin:0 0 20px;font-size:15px;line-height:1.5;color:#44425f">${esc(body)}</p>
<a href="${SITE}" style="display:inline-block;background:#5B5BD6;color:#fff;text-decoration:none;padding:12px 22px;border-radius:12px;font-weight:bold">Open SplitSub</a>
<p style="margin:22px 0 0;font-size:12px;color:#8886a6">We never ask for your password by email. Access details are only shown inside the app.</p>
</td></tr></table></td></tr></table></body></html>`;
}

// Personal letters (written by the founder, one person at a time): plain look, no banner or button, replies go to support.
const LETTERS = new Set(["INVESTOR_PROPOSAL", "SERVICE_AVAILABLE", "PAYMENT_REMINDER"]);
const REPLY_TO = "support@splitsub.app";
function letterHtml(body: string) {
  const paras = body.split(/\n{2,}/).map((p) =>
    `<p style="margin:0 0 14px">${esc(p).replace(/https:\/\/[^\s<]+/g, (u) => `<a href="${u}">${u}</a>`).replace(/\n/g, "<br>")}</p>`).join("\n");
  return `<!doctype html><html><body style="font-family:Arial,Helvetica,sans-serif;font-size:15px;line-height:1.5;color:#222">${paras}</body></html>`;
}

type Mail = { from: string; to: string[]; subject: string; html: string; text: string; reply_to?: string };
function message(m: { to: string; type: string; subject: string; body: string }): Mail {
  if (LETTERS.has(m.type)) {
    return { from: FROM, to: [m.to], reply_to: REPLY_TO, subject: m.subject, html: letterHtml(m.body), text: m.body };
  }
  return { from: FROM, to: [m.to], subject: `SplitSub · ${m.subject}`, html: html(m.type, m.subject, m.body), text: `${m.subject}\n\n${m.body}\n\n${SITE}` };
}

async function viaBrevo(mail: Mail) {
  const f = mail.from.match(/^\s*(.*?)\s*<([^>]+)>\s*$/);
  const sender = f ? { name: f[1] || "SplitSub", email: f[2] } : { name: "SplitSub", email: mail.from.trim() };
  const r = await fetch("https://api.brevo.com/v3/smtp/email", {
    method: "POST", headers: { "api-key": BREVO, "Content-Type": "application/json" },
    body: JSON.stringify({ sender, to: mail.to.map((email) => ({ email })), subject: mail.subject, htmlContent: mail.html, textContent: mail.text,
      ...(mail.reply_to ? { replyTo: { email: mail.reply_to } } : {}) }),
  });
  if (!r.ok) throw new Error(("Brevo: " + await r.text()).slice(0, 200));
}

// Resend first. Brevo takes over only when Resend refuses because of a limit (nothing was sent), so nobody gets two copies.
async function send(mail: Mail) {
  const r = await fetch("https://api.resend.com/emails", {
    method: "POST", headers: { Authorization: `Bearer ${RESEND}`, "Content-Type": "application/json" },
    body: JSON.stringify(mail),
  });
  if (r.ok) return "resend";
  const err = (await r.text()).slice(0, 200);
  if (BREVO && (r.status === 429 || /quota/i.test(err))) { await viaBrevo(mail); return "brevo"; }
  throw new Error(err);
}

Deno.serve(async (req: Request) => {
  const token = req.headers.get("x-cron-token") || "";
  let ok = false;
  try { ok = token.length > 10 && (await rpc("email_check_token", { p_token: token })) === true; } catch { /* no access */ }
  if (!ok) return new Response(JSON.stringify({ error: "Not allowed" }), { status: 403, headers: { "Content-Type": "application/json" } });
  if (!RESEND) return new Response(JSON.stringify({ configured: false, note: "RESEND_API_KEY is not set, emails stay queued." }), { headers: { "Content-Type": "application/json" } });

  const items: Array<{ id: number; to: string; type: string; subject: string; body: string }> = await rpc("email_claim", { p_limit: 25 });
  let sent = 0, failed = 0, backup = 0;
  for (const m of items) {
    try {
      if ((await send(message(m))) === "brevo") backup++;
      await rpc("email_mark", { p_id: m.id, p_ok: true, p_err: "" }); sent++;
    } catch (e) {
      await rpc("email_mark", { p_id: m.id, p_ok: false, p_err: (e as Error).message }); failed++;
    }
  }
  console.log(JSON.stringify({ sent, failed, backup }));
  return new Response(JSON.stringify({ configured: true, sent, failed, backup }), { headers: { "Content-Type": "application/json" } });
});
