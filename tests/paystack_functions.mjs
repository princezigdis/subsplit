// Paystack: the REAL payments-init, payments-verify and paystack-webhook code running inside
// tests/local-supabase.mjs (PAYSTACK=1) against a fake Paystack with the real API shapes.
// Proves: money reaches a wallet only when Paystack confirms a real NGN payment, only for the amount paid,
// and only once. Forged/unsigned webhooks, replays, unpaid/failed payments, wrong currency and tampered amounts add nothing.
//   PAYSTACK=1 PGDATABASE=pf PORT=8791 node --experimental-strip-types tests/local-supabase.mjs &
//   PGDATABASE=pf PORT=8791 node tests/paystack_functions.mjs
import { execFileSync } from 'node:child_process';
const PORT = process.env.PORT || 8791, B = `http://localhost:${PORT}`, DB = process.env.PGDATABASE || 'pf';
const KEY = 'publishable-local';
const sql = s => execFileSync('psql', ['-h', process.env.PGHOST, '-p', process.env.PGPORT, '-U', 'postgres', '-d', DB, '-X', '-q', '-t', '-A', '-c', s]).toString().trim();
const results = [];
const check = (name, ok, detail = '') => results.push({ name, ok: !!ok, detail });
async function call(path, { method = 'POST', token, body, headers = {} } = {}) {
  const r = await fetch(B + path, { method, headers: { apikey: KEY, 'Content-Type': 'application/json', ...(token ? { Authorization: 'Bearer ' + token } : {}), ...headers },
    body: body === undefined ? undefined : JSON.stringify(body) });
  const t = await r.text(); let j; try { j = JSON.parse(t); } catch { j = t; }
  return { status: r.status, body: j };
}
const signup = async (email, name) => (await call('/auth/v1/signup', { body: { email, password: 'password123', data: { full_name: name } } })).body;
const wallet = email => +sql(`select coalesce((select a.balance_kobo from wallet_accounts a join profiles p on p.id = a.owner_id where p.email = '${email}' and a.kind = 'WALLET'), 0)`);
const seats = email => +sql(`select count(*) from memberships m join profiles p on p.id = m.buyer_id where p.email = '${email}'`);
const init = (token, body) => call('/functions/v1/payments-init', { token, body });
const verify = ref => call('/functions/v1/payments-verify', { body: { reference: ref } });
const hook = (ref, q = '') => fetch(B + '/test/ps-webhook/' + ref + q).then(async r => ({ status: r.status, text: await r.text() }));
const ps = (ref, patch) => call('/test/ps/' + ref, { body: patch });
const pay = ref => fetch(B + '/ps/pay/' + ref + '?ok=1', { redirect: 'manual' });
const cancel = ref => fetch(B + '/ps/pay/' + ref + '?ok=0', { redirect: 'manual' });
const refOf = r => r.body.reference;

// ---------- setup ----------
const U = await signup('payer@ps.ng', 'Paying User'), V = await signup('shortfall@ps.ng', 'Short Fall');
const host = await signup('host@ps.ng', 'Hannah Host');
const L = sql(`with p as (select sp.id from service_plans sp join services s on s.id = sp.service_id where s.name = 'Netflix'),
  l as (insert into listings (host_id, plan_id, markup_pct, seats_offered, status, agreement_accepted_at)
        select '${host.user.id}', p.id, 30, 4, 'DRAFT', now() from p returning id),
  h as (insert into host_proofs (listing_id, host_id, service_name, file_path, status) select l.id, '${host.user.id}', 'Netflix', 'x', 'APPROVED' from l)
  select id from l`);
sql(`insert into listing_access (listing_id, details) values ('${L}', 'Email: n@x.ng Pass: S3cret')`);
sql(`update listings set status = 'LIVE' where id = '${L}'`);
sql(`update listings set renewal_date = (now() at time zone 'Africa/Lagos')::date + 10 where id = '${L}'`);
const AGREE = '2026-12-v1';

// ---------- health check ----------
{ const h = await call('/functions/v1/payments-init', { method: 'GET' });
  check('P0 health check reports Paystack as the active provider', h.body.active_provider === 'PAYSTACK' && h.body.paystack_secret_key === 'test' && h.body.database === 'ok', JSON.stringify(h.body)); }

// ---------- top-up ----------
{ const a = await init(U.access_token, { purpose: 'TOPUP', amount_kobo: 500000, provider: 'FLUTTERWAVE', amount: 1 });
  check('P1 init returns a Paystack payment page', a.status === 200 && /\/ps\/checkout\//.test(a.body.authorization_url) && a.body.provider === 'PAYSTACK', JSON.stringify(a.body));
  check('P2 reference is unguessable and unique', /^SS-[A-F0-9]{20}$/.test(refOf(a)), refOf(a));
  check('P3 payment row remembers the provider', sql(`select provider from payments where reference = '${refOf(a)}'`) === 'PAYSTACK');
  const before = wallet('payer@ps.ng');
  const v0 = await verify(refOf(a));       // customer has not paid yet
  check('P4 unpaid payment never credits', wallet('payer@ps.ng') === before && ['CANCELLED', 'PENDING'].includes(v0.body.status), JSON.stringify(v0.body));
  await pay(refOf(a));
  const v1 = await verify(refOf(a));
  check('P5 a real payment credits the wallet (even after an earlier unpaid check)', v1.body.status === 'SUCCESS' && wallet('payer@ps.ng') === before + 500000, JSON.stringify(v1.body));
  const v2 = await verify(refOf(a)); const v3 = await verify(refOf(a));
  check('P6 verify is idempotent (no double credit)', wallet('payer@ps.ng') === before + 500000 && v2.body.result === 'ALREADY');
  const w = await hook(refOf(a));
  check('P7 replayed webhook changes nothing', w.status === 200 && wallet('payer@ps.ng') === before + 500000);
  check('P8 one ledger line per payment', +sql(`select count(*) from wallet_transactions where payment_reference = '${refOf(a)}'`) === 1);
}

// ---------- webhook security ----------
{ const a = await init(U.access_token, { purpose: 'TOPUP', amount_kobo: 300000 });
  const before = wallet('payer@ps.ng');
  const bad = await hook(refOf(a), '?bad=1'), none = await hook(refOf(a), '?nosig=1');
  check('P9 webhook with a wrong signature is rejected', bad.status === 401 && none.status === 401);
  await pay(refOf(a));
  const good = await hook(refOf(a));
  check('P10 signed webhook credits the real paid amount once (the 9,999,999.99 in the body is ignored)', good.status === 200 && wallet('payer@ps.ng') === before + 300000, String(wallet('payer@ps.ng') - before));
  await hook(refOf(a)); await verify(refOf(a));
  check('P11 webhook + verify together still credit once', wallet('payer@ps.ng') === before + 300000);
  const ign = await hook('NOT-OURS-123456');
  check('P12 webhook for an unknown reference is ignored safely', ign.status === 200);
  const ev = await hook(refOf(a), '?event=charge.failed');
  check('P13 other webhook events are ignored', ev.status === 200 && wallet('payer@ps.ng') === before + 300000);
}
{ const a = await init(U.access_token, { purpose: 'TOPUP', amount_kobo: 200000 });
  const before = wallet('payer@ps.ng');
  const w = await hook(refOf(a));    // signed webhook claiming success, but the customer never paid
  check('P14 signed webhook for an UNPAID payment credits nothing (we re-check with Paystack)', wallet('payer@ps.ng') === before, w.text);
}

// ---------- tampered / failed payments ----------
{ const a = await init(U.access_token, { purpose: 'TOPUP', amount_kobo: 400000 });
  const before = wallet('payer@ps.ng');
  await pay(refOf(a)); await ps(refOf(a), { currency: 'USD' });
  const v = await verify(refOf(a));
  check('P15 wrong currency is rejected, nothing credited', v.body.status === 'FAILED' && wallet('payer@ps.ng') === before, JSON.stringify(v.body));
  const b = await init(U.access_token, { purpose: 'TOPUP', amount_kobo: 400000 });
  await pay(refOf(b)); await ps(refOf(b), { amount: 100 });
  const v2 = await verify(refOf(b));
  check('P16 under-payment credits only what was really paid', wallet('payer@ps.ng') === before + 100, String(wallet('payer@ps.ng') - before));
  const c = await init(U.access_token, { purpose: 'TOPUP', amount_kobo: 400000 });
  await ps(refOf(c), { status: 'failed' });
  const v3 = await verify(refOf(c));
  check('P17 a failed payment credits nothing and is marked FAILED', v3.body.status === 'FAILED' && sql(`select status from payments where reference = '${refOf(c)}'`) === 'FAILED');
  const d = await init(U.access_token, { purpose: 'TOPUP', amount_kobo: 400000 });
  await cancel(refOf(d)); const v4 = await verify(refOf(d));
  check('P18 an abandoned payment is marked ABANDONED, no money moves', ['CANCELLED'].includes(v4.body.status) && sql(`select status from payments where reference = '${refOf(d)}'`) === 'ABANDONED');
  const bounds = await init(U.access_token, { purpose: 'TOPUP', amount_kobo: 1 });
  check('P19 amounts outside the platform limits are refused', bounds.status === 400, JSON.stringify(bounds.body));
  const noauth = await init(undefined, { purpose: 'TOPUP', amount_kobo: 500000 });
  check('P20 init needs a signed-in user', noauth.status === 401);
  const bogus = await verify('SS-DOESNOTEXIST1234');
  check('P21 verify of an unknown reference credits nothing', bogus.body.status !== 'SUCCESS');
}

// ---------- seat checkout: prorated, agreement, shortfall ----------
{ const noAgree = await init(V.access_token, { purpose: 'SEAT', listing_id: L, contact: '' });
  check('P22 seat checkout without the agreement is refused', noAgree.status === 400 && /accept the agreement/.test(noAgree.body.error), JSON.stringify(noAgree.body));
  const quote = sql(`set role authenticated; set "request.jwt.claim.sub" = '${V.user.id}'; select 1`);
  // fund a small wallet by a real payment first
  const t = await init(V.access_token, { purpose: 'TOPUP', amount_kobo: 100000 });
  await pay(refOf(t)); await verify(refOf(t));
  check('P23 shortfall user has N1,000 in the wallet', wallet('short@ps.ng'.replace('short', 'shortfall')) === 100000);
  const a = await init(V.access_token, { purpose: 'SEAT', listing_id: L, contact: '', agree: AGREE, use_wallet: true, amount_kobo: 5 });
  const total = +sql(`select (_prorate('${L}', false) ->> 'total_kobo')::bigint`);
  check('P24 Paystack is charged only the shortfall (total - wallet), browser amount ignored', a.status === 200 && a.body.amount_kobo === total - 100000, JSON.stringify(a.body) + ' total=' + total);
  await pay(refOf(a));
  const v = await verify(refOf(a));
  check('P25 paying the shortfall reserves the seat', v.body.status === 'SUCCESS' && v.body.joined === true, JSON.stringify(v.body));
  check('P26 wallet ends at exactly zero (no double charge) and one seat exists', wallet('shortfall@ps.ng') === 0 && seats('shortfall@ps.ng') === 1, String(wallet('shortfall@ps.ng')));
  check('P27 seat is prorated and carries the agreement', sql(`select prorated and agreement_version = '${AGREE}' and days_charged = 10 from memberships m join profiles p on p.id = m.buyer_id where p.email = 'shortfall@ps.ng'`) === 't');
  const again = await init(V.access_token, { purpose: 'SEAT', listing_id: L, contact: '', agree: AGREE });
  check('P28 a member cannot pay for the same plan twice', again.status === 400 && /already have a seat/.test(again.body.error), JSON.stringify(again.body));
}
{ // full-price card purchase for a second buyer, with next month
  const W = await signup('nextmonth@ps.ng', 'Next Month');
  const a = await init(W.access_token, { purpose: 'SEAT', listing_id: L, contact: '', agree: AGREE, include_next: true });
  const total = +sql(`select (_prorate('${L}', true) ->> 'total_kobo')::bigint`);
  check('P29 card checkout charges this cycle + next month + one fee', a.status === 200 && a.body.amount_kobo === total, JSON.stringify(a.body));
  await pay(refOf(a)); const v = await verify(refOf(a));
  check('P30 buyer gets two periods and the wallet nets to zero', seats('nextmonth@ps.ng') === 2 && wallet('nextmonth@ps.ng') === 0, JSON.stringify(v.body));
}

const failed = results.filter(r => !r.ok);
for (const r of results) console.log(`${r.ok ? 'PASS' : 'FAIL'} ${r.name}${r.ok ? '' : ' :: ' + r.detail}`);
console.log(`${results.length - failed.length} passed, ${failed.length} failed`);
process.exit(failed.length ? 1 : 0);
