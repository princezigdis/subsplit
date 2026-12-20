-- =====================================================================
--  030 tests: gifting a seat. One PASS/FAIL row each.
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

create or replace function t.cnt(q text) returns bigint language plpgsql security definer set search_path = public as $$ declare n bigint; begin execute q into n; return n; end $$;
grant execute on function t.cnt(text) to authenticated, service_role;
set role service_role;
select payment_create(:'B', 'G-B1', 'TOPUP', 2000000); select payment_complete('G-B1', 2000000, 'NGN', 'p1', 'card');
select payment_create(:'E', 'G-E1', 'TOPUP', 100000);  select payment_complete('G-E1', 100000, 'NGN', 'p3', 'card');
reset role;
set role authenticated; set "request.jwt.claim.sub" = :'H';
select t.setv('L', (host_create_listing(t.v('netflix')::uuid, 30, 4, 'Email: host@x.com Password: s3cret') ->> 'listing_id'));
reset role;
insert into storage.objects (bucket_id, name) values ('host-proofs', :'H' || '/' || t.v('L') || '/proof.jpg');
set role authenticated; set "request.jwt.claim.sub" = :'H';
select host_submit_listing(t.v('L')::uuid, :'H' || '/' || t.v('L') || '/proof.jpg', '', true);
set "request.jwt.claim.sub" = :'A'; select admin_review_listing(t.v('L')::uuid, 'APPROVE', '');
reset role;
update listings set renewal_date = ((now() at time zone 'Africa/Lagos')::date + 10) where id = t.v('L')::uuid;
select t.setv('cname', (select username from profiles where id = :'C'::uuid));
select t.setv('bname', (select username from profiles where id = :'B'::uuid));
select t.setv('b0', t.bal(:'B'::uuid, 'WALLET')::text);
select t.setv('c0', t.bal(:'C'::uuid, 'WALLET')::text);
set role authenticated; set "request.jwt.claim.sub" = :'B';
select t.err('G1 agreement is required', format($$select gift_seat_wallet(%L::uuid, %L, '', false, null)$$, t.v('L'), t.v('cname')), '%accept the agreement%');
select t.err('G2 you cannot gift yourself', format($$select gift_seat_wallet(%L::uuid, (select username from profiles where id = %L::uuid), '', false, '2026-12-v1')$$, t.v('L'), :'B'), '%for yourself%');
select t.err('G3 unknown username is refused', format($$select gift_seat_wallet(%L::uuid, 'no_such_person_zz', '', false, '2026-12-v1')$$, t.v('L')), '%could not find%');
select t.setv('g', gift_seat_wallet(t.v('L')::uuid, upper(t.v('cname')), '', false, '2026-12-v1')::text);
reset role;
select t.ok('G4 the seat belongs to the recipient and records the payer', (select buyer_id = :'C'::uuid and gifted_by = :'B'::uuid from memberships where id = (t.v('g')::jsonb ->> 'membership_id')::uuid));
select t.ok('G5 the payer was charged', t.bal(:'B'::uuid, 'WALLET') < t.v('b0')::bigint);
select t.ok('G6 the recipient was not charged', t.bal(:'C'::uuid, 'WALLET') = t.v('c0')::bigint);
select t.ok('G7 the recipient was told about the gift', t.cnt($$select count(*) from notifications where user_id = '$$ || :'C' || $$' and type = 'SUBSCRIPTION_JOINED' and title like 'A gift%'$$) = 1);
select t.ok('G8 the payer got a receipt notice', t.cnt($$select count(*) from notifications where user_id = '$$ || :'B' || $$' and type = 'PAYMENT_SUCCESS' and title like 'Gift sent%'$$) = 1);
select t.ok('G9 the host sees the recipient as the new member', t.cnt($$select count(*) from notifications where user_id = '$$ || :'H' || $$' and type = 'NEW_MEMBER' and body like '@$$ || t.v('cname') || $$ %'$$) = 1);
set role authenticated; set "request.jwt.claim.sub" = :'B';
select t.err('G10 the same person cannot be gifted the same plan twice', format($$select gift_seat_wallet(%L::uuid, %L, '', false, '2026-12-v1')$$, t.v('L'), t.v('cname')), '%already has a seat%');
set "request.jwt.claim.sub" = :'E';
select t.err('G11 a payer with too little in the wallet is told to top up', format($$select gift_seat_wallet(%L::uuid, %L, '', false, '2026-12-v1')$$, t.v('L'), t.v('bname')), '%Top up%');
reset role;
set role anon;
select t.err('G12 visitors cannot gift', format($$select gift_seat_wallet(%L::uuid, 'x', '', false, null)$$, t.v('L')), '%permission denied%');
reset role;
set role authenticated; set "request.jwt.claim.sub" = :'A';
select t.ok('G13 the books still balance', (admin_dashboard() ->> 'ledger_ok')::boolean);
select admin_refund((t.v('g')::jsonb ->> 'membership_id')::uuid, null, 'test refund');
reset role;
select t.ok('G14 a refund goes to the recipient wallet, not the payer', t.bal(:'C'::uuid, 'WALLET') > t.v('c0')::bigint and t.bal(:'B'::uuid, 'WALLET') < t.v('b0')::bigint);

select case when ok then 'PASS' else 'FAIL' end as r, name, case when ok then '' else detail end from t.results order by n;
select 'TOTAL', count(*) filter (where ok) || ' passed, ' || count(*) filter (where not ok) || ' failed' from t.results;
