-- =====================================================================
--  021 billing tests: dynamic service fee, shared-renewal proration,
--  shortfall checkout, payment idempotency. One PASS/FAIL row each.
-- =====================================================================
\set ON_ERROR_STOP 0
\set A '00000000-0000-0000-0000-00000000000a'
\set H '00000000-0000-0000-0000-00000000000b'
\set B '00000000-0000-0000-0000-00000000000d'
\set C '00000000-0000-0000-0000-00000000000e'
\set E '00000000-0000-0000-0000-00000000000f'
reset role;
create schema if not exists t;
drop table if exists t.results; create table t.results (n serial, name text, ok boolean, detail text);
create table if not exists t.vars (k text primary key, v text);
grant usage on schema t to anon, authenticated, service_role; grant all on t.results, t.vars to anon, authenticated, service_role;
grant usage on sequence t.results_n_seq to anon, authenticated, service_role;
create or replace function t.err(p_name text, p_sql text, p_like text default '%') returns void language plpgsql as $$
begin begin execute p_sql; insert into t.results (name, ok, detail) values (p_name, false, 'NO ERROR (should have been blocked)');
  exception when others then insert into t.results (name, ok, detail) values (p_name, sqlerrm ilike p_like, sqlstate || ': ' || sqlerrm); end; end $$;
create or replace function t.ok(p_name text, p_cond boolean, p_detail text default '') returns void language sql as $$
  insert into t.results (name, ok, detail) values (p_name, coalesce(p_cond, false), p_detail) $$;
create or replace function t.v(k text) returns text language sql as $$ select v from t.vars where t.vars.k = $1 $$;
create or replace function t.setv(k text, v text) returns void language sql as $$ insert into t.vars values ($1, $2) on conflict (k) do update set v = excluded.v $$;
create or replace function t.bal(p_owner uuid, p_kind text) returns bigint language sql security definer set search_path = public as $$
  select coalesce((select balance_kobo from wallet_accounts where owner_id is not distinct from p_owner and kind = p_kind), 0) $$;
create or replace function t.sel(p_sql text) returns text language plpgsql security definer set search_path = public as $$
declare r text; begin execute p_sql into r; return r; end $$;
grant execute on all functions in schema t to anon, authenticated, service_role;

insert into auth.users (id, email, raw_user_meta_data) values
 (:'A', 'owner@subsplit.test', '{"full_name":"Owner Admin"}'), (:'H', 'host@subsplit.test', '{"full_name":"Hannah Host"}'),
 (:'B', 'buyer@subsplit.test', '{"full_name":"Bola Buyer"}'), (:'C', 'buyer2@subsplit.test', '{"full_name":"Chi Buyer"}'),
 (:'E', 'eve@subsplit.test', '{"full_name":"Eve Hacker"}') on conflict do nothing;
insert into public.admin_users (user_id) values (:'A') on conflict do nothing;
select t.setv('netflix', (select p.id::text from service_plans p join services s on s.id = p.service_id where s.name = 'Netflix'));

set role service_role;
select payment_create(:'B', 'F-B1', 'TOPUP', 2000000); select payment_complete('F-B1', 2000000, 'NGN', 'p1', 'card');
select payment_create(:'C', 'F-C1', 'TOPUP', 100000);  select payment_complete('F-C1', 100000, 'NGN', 'p2', 'card');
select payment_create(:'E', 'F-E1', 'TOPUP', 100000);  select payment_complete('F-E1', 100000, 'NGN', 'p3', 'card');
reset role;
set role authenticated; set "request.jwt.claim.sub" = :'H';
select t.setv('L1', (host_create_listing(t.v('netflix')::uuid, 30, 4, 'Email: host@x.com Password: s3cret') ->> 'listing_id'));
reset role;
insert into storage.objects (bucket_id, name) values ('host-proofs', :'H' || '/' || t.v('L1') || '/proof.jpg');
set role authenticated; set "request.jwt.claim.sub" = :'H';
select host_submit_listing(t.v('L1')::uuid, :'H' || '/' || t.v('L1') || '/proof.jpg', '', true);
set "request.jwt.claim.sub" = :'A';
select admin_review_listing(t.v('L1')::uuid, 'APPROVE', '');
reset role;

-- renewal date 10 days from today (Lagos)
update listings set renewal_date = ((now() at time zone 'Africa/Lagos')::date + 10) where id = t.v('L1')::uuid;
select t.ok('B1 renewal_date and host_paid_until stay in sync',
  (select (host_paid_until at time zone 'Africa/Lagos')::date = renewal_date from listings where id = t.v('L1')::uuid));

set role authenticated; set "request.jwt.claim.sub" = :'B';
select t.setv('q', join_quote(t.v('L1')::uuid, false)::text);
select t.ok('B2 quote is ok and prorated', (t.v('q')::jsonb ->> 'ok')::boolean and t.v('q')::jsonb ->> 'mode' = 'PRORATED', t.v('q'));
select t.ok('B3 days left = 10', (t.v('q')::jsonb ->> 'days_left')::int = 10);
select t.ok('B4 cycle is a calendar month (28-31 days)', (t.v('q')::jsonb ->> 'cycle_days')::int between 28 and 31);
select t.ok('B5 this cycle = seat * days / cycle, rounded',
  (t.v('q')::jsonb ->> 'this_cycle_kobo')::bigint = round(276300::numeric * 10 / (t.v('q')::jsonb ->> 'cycle_days')::int), t.v('q'));
select t.ok('B6 this cycle is never more than one seat', (t.v('q')::jsonb ->> 'this_cycle_kobo')::bigint <= 276300);
select t.ok('B7 default fee is the old flat N200', (t.v('q')::jsonb ->> 'fee_kobo')::bigint = 20000);
select t.ok('B8 total = this cycle + fee', (t.v('q')::jsonb ->> 'total_kobo')::bigint = (t.v('q')::jsonb ->> 'this_cycle_kobo')::bigint + 20000);
select t.ok('B9 next billing date = renewal date when next month is off', (t.v('q')::jsonb ->> 'next_billing_date')::date = (t.v('q')::jsonb ->> 'renewal_date')::date);
select t.setv('q2', join_quote(t.v('L1')::uuid, true)::text);
select t.ok('B10 next month adds exactly one full seat', (t.v('q2')::jsonb ->> 'next_month_kobo')::bigint = 276300
  and (t.v('q2')::jsonb ->> 'total_kobo')::bigint = (t.v('q')::jsonb ->> 'this_cycle_kobo')::bigint + 276300 + 20000);
select t.ok('B11 next month moves the next billing date one month on',
  (t.v('q2')::jsonb ->> 'next_billing_date')::date = ((t.v('q2')::jsonb ->> 'renewal_date')::date + interval '1 month')::date);
select t.ok('B12 buyer wallet is reported', (t.v('q')::jsonb ->> 'wallet_kobo')::bigint = 2000000);

-- checks that the checkout refuses invalid dates (never invents one)
reset role;
update listings set renewal_date = ((now() at time zone 'Africa/Lagos')::date - 1) where id = t.v('L1')::uuid;
set role authenticated; set "request.jwt.claim.sub" = :'B';
select t.ok('B13 past renewal date is refused, not invented', join_quote(t.v('L1')::uuid) ->> 'reason' = 'PAST');
select t.err('B14 joining on a past renewal date fails', format('select join_prorated_wallet(%L, '''', false, %L)', t.v('L1'), '2026-12-v1'), '%renewal date has passed%');
reset role;
update listings set renewal_date = ((now() at time zone 'Africa/Lagos')::date) where id = t.v('L1')::uuid;
set role authenticated; set "request.jwt.claim.sub" = :'B';
select t.ok('B15 renewing today is refused', join_quote(t.v('L1')::uuid) ->> 'reason' = 'RENEWS_TODAY');
reset role;
update listings set renewal_date = ((now() at time zone 'Africa/Lagos')::date + 10) where id = t.v('L1')::uuid;

-- agreement is required
set role authenticated; set "request.jwt.claim.sub" = :'B';
select t.err('B16 agreement is required (wallet)', format('select join_prorated_wallet(%L, '''', false, null)', t.v('L1')), '%accept the agreement%');
select t.err('B17 wrong agreement version is refused', format('select join_prorated_wallet(%L, '''', false, ''old'')', t.v('L1')), '%accept the agreement%');
reset role; set role service_role;
select t.err('B18 agreement is required (card)', format('select payment_create(%L, ''F-X1'', ''SEAT'', 1, %L, '''', 1, null, false, false, ''old'', ''PAYSTACK'')', :'B', t.v('L1')), '%accept the agreement%');
-- the browser amount (1 kobo) is ignored
select t.setv('pc', payment_create(:'C', 'F-C2', 'SEAT', 1, t.v('L1')::uuid, '', 1, null, false, false, '2026-12-v1', 'PAYSTACK')::text);
select t.ok('B19 browser amount is ignored; shortfall not applied unless asked',
  (t.v('pc')::jsonb ->> 'amount_kobo')::bigint = (t.v('q')::jsonb ->> 'total_kobo')::bigint and (t.v('pc')::jsonb ->> 'wallet_applied_kobo')::bigint = 0, t.v('pc'));
select t.setv('ps', payment_create(:'C', 'F-C3', 'SEAT', 1, t.v('L1')::uuid, '', 1, null, false, true, '2026-12-v1', 'PAYSTACK')::text);
select t.ok('B20 shortfall payment = total - wallet', (t.v('ps')::jsonb ->> 'amount_kobo')::bigint = (t.v('q')::jsonb ->> 'total_kobo')::bigint - 100000
  and (t.v('ps')::jsonb ->> 'wallet_applied_kobo')::bigint = 100000, t.v('ps'));
select t.ok('B21 payment row remembers provider and agreement', t.sel($q$select provider = 'PAYSTACK' and prorated and agreement_version = '2026-12-v1' and use_wallet from payments where reference = 'F-C3'$q$)::boolean);

-- pay the shortfall: wallet N1000 + paid shortfall = total, seat joined, wallet ends at 0, no double charge
select t.setv('paid', (t.v('ps')::jsonb ->> 'amount_kobo'));
select t.setv('r1', payment_complete('F-C3', t.v('paid')::bigint, 'NGN', 'ps_777', 'card')::text);
select t.ok('B22 shortfall payment joins the seat', (t.v('r1')::jsonb ->> 'joined')::boolean, t.v('r1'));
select t.ok('B23 wallet is exactly zero afterwards (not charged twice)', t.bal(:'C', 'WALLET') = 0, t.bal(:'C', 'WALLET')::text);
select t.ok('B24 membership is prorated, ends on the renewal date',
  t.sel($q$select prorated and days_charged = 10 and ends_at = _lagos_midnight((now() at time zone 'Africa/Lagos')::date + 10) and agreement_version = '2026-12-v1' from memberships where buyer_id = '00000000-0000-0000-0000-00000000000e'$q$)::boolean);
select t.ok('B25 buyer fee recorded once', t.sel($q$select buyer_fee_kobo from memberships where buyer_id = '00000000-0000-0000-0000-00000000000e'$q$)::bigint = 20000);
select t.setv('r2', payment_complete('F-C3', t.v('paid')::bigint, 'NGN', 'ps_777', 'card')::text);
select t.ok('B26 duplicate webhook/verify does nothing', t.v('r2')::jsonb ->> 'result' = 'ALREADY' and t.bal(:'C', 'WALLET') = 0
  and t.sel($q$select count(*) from memberships where buyer_id = '00000000-0000-0000-0000-00000000000e'$q$)::int = 1);
select t.ok('B27 host earns 90% of the prorated amount in escrow',
  t.sel($q$select host_kobo = amount_kobo - fee_kobo and fee_kobo = round(amount_kobo * 0.10) from memberships where buyer_id = '00000000-0000-0000-0000-00000000000e'$q$)::boolean);
-- same provider transaction cannot pay another reference
select payment_create(:'E', 'F-E2', 'TOPUP', 100000, null, '', 1, null, false, false, null, 'PAYSTACK');
select t.ok('B28 a provider transaction cannot be reused', payment_complete('F-E2', 100000, 'NGN', 'ps_777', 'card') ->> 'result' = 'FAILED');
-- underpaid seat payment does not join
select payment_create(:'E', 'F-E3', 'SEAT', 1, t.v('L1')::uuid, '', 1, null, false, false, '2026-12-v1', 'PAYSTACK');
select t.setv('r3', payment_complete('F-E3', 100000, 'NGN', 'ps_888', 'card')::text);
select t.ok('B29 underpaid payment is credited to the wallet but does not reserve a seat',
  not (t.v('r3')::jsonb ->> 'joined')::boolean and t.bal(:'E', 'WALLET') = 200000, t.v('r3') || ' ' || t.bal(:'E','WALLET'));
select t.ok('B30 payment verification is written to the audit log', t.sel($q$select exists (select 1 from admin_audit_logs where action = 'PAYMENT_VERIFIED' and entity_id = 'F-C3')$q$)::boolean);
reset role;

-- wallet-only join incl. next month
set role authenticated; set "request.jwt.claim.sub" = :'B';
select t.setv('j', join_prorated_wallet(t.v('L1')::uuid, '', true, '2026-12-v1')::text);
select t.ok('B31 wallet join with next month creates two periods', t.sel($q$select count(*) from memberships where buyer_id = '00000000-0000-0000-0000-00000000000d'$q$)::int = 2);
select t.ok('B32 second period starts when the first ends',
  t.sel($q$select m2.starts_at = m1.ends_at and m2.ends_at = _lagos_midnight(((now() at time zone 'Africa/Lagos')::date + 10 + interval '1 month')::date) from memberships m1 join memberships m2 on m2.renewed_from = m1.id where m1.buyer_id = '00000000-0000-0000-0000-00000000000d' and m1.period_no = 1$q$)::boolean);
select t.ok('B33 buyer charged exactly the quoted total', t.bal(:'B', 'WALLET') = 2000000 - (t.v('q2')::jsonb ->> 'total_kobo')::bigint, t.bal(:'B','WALLET')::text);
select t.err('B34 cannot buy a second seat in the same plan', format('select join_prorated_wallet(%L, '''', false, %L)', t.v('L1'), '2026-12-v1'), '%already have a seat%');
set "request.jwt.claim.sub" = :'E';
select t.err('B35 not enough wallet is refused cleanly', format('select join_prorated_wallet(%L, '''', true, %L)', t.v('L1'), '2026-12-v1'), '%Not enough money%');
reset role;

-- dynamic fee
set role authenticated; set "request.jwt.claim.sub" = :'E';
select t.err('B37 normal users cannot change the service fee', 'select admin_save_buyer_fee(0, 500, ''[]''::jsonb)', '%admin%');
set "request.jwt.claim.sub" = :'A';
select t.err('B38 invalid percentage rejected', 'select admin_save_buyer_fee(20000, 5000, ''[]''::jsonb)', '%between 0 and 20%');
select t.err('B39 tiers must go up', 'select admin_save_buyer_fee(20000, 0, ''[{"upto_kobo":500,"flat_kobo":1},{"upto_kobo":100,"flat_kobo":1},{"bps":10}]''::jsonb)', '%must go up%');
select t.err('B40 last tier must be open-ended', 'select admin_save_buyer_fee(20000, 0, ''[{"upto_kobo":500,"flat_kobo":1}]''::jsonb)', '%no upper limit%');
select admin_save_buyer_fee(20000, 1000, '[]'::jsonb);
select t.ok('B41 percentage above the minimum wins (10% of N2,763 = N276.30)', buyer_fee_for(276300) = 27630, buyer_fee_for(276300)::text);
select t.ok('B42 the minimum still applies to small purchases', buyer_fee_for(10000) = 20000);
select admin_save_buyer_fee(20000, 0, '[{"upto_kobo":100000,"flat_kobo":15000},{"upto_kobo":null,"bps":300}]'::jsonb);
select t.ok('B43 tier: small purchase uses the minimum', buyer_fee_for(50000) = 20000);
select t.ok('B44 tier: large purchase uses the percentage (3% of N10,000)', buyer_fee_for(1000000) = 30000, buyer_fee_for(1000000)::text);
select t.ok('B45 fee change is audited', t.sel($q$select exists (select 1 from admin_audit_logs where action = 'SERVICE_FEE_CHANGED')$q$)::boolean);
select t.ok('B46 history is untouched by a fee change', t.sel($q$select buyer_fee_kobo from memberships where buyer_id = '00000000-0000-0000-0000-00000000000e'$q$)::bigint = 20000);
select admin_save_buyer_fee(20000, 0, '[]'::jsonb);
reset role;

-- host confirms next cycle: shared date moves one calendar month
set role authenticated; set "request.jwt.claim.sub" = :'H';
select host_renew_answer(t.v('L1')::uuid, true);
reset role;
select t.ok('B47 host renewal moves the shared date by one calendar month',
  (select renewal_date = ((now() at time zone 'Africa/Lagos')::date + 10 + interval '1 month')::date from listings where id = t.v('L1')::uuid),
  (select renewal_date::text from listings where id = t.v('L1')::uuid));

select (select count(*) filter (where ok) from t.results) as passed, (select count(*) filter (where not ok) from t.results) as failed;
select 'FAIL ' || name || ' :: ' || coalesce(detail, '') from t.results where not ok order by n;
