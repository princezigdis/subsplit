-- =====================================================================
--  029 tests: waitlist. One PASS/FAIL row each.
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
select payment_create(:'B', 'W-B1', 'TOPUP', 2000000); select payment_complete('W-B1', 2000000, 'NGN', 's1', 'card');
reset role;
set role authenticated; set "request.jwt.claim.sub" = :'H';
select t.setv('L', (host_create_listing(t.v('netflix')::uuid, 30, 4, 'Email: host@x.com Password: s3cret') ->> 'listing_id'));
reset role;
insert into storage.objects (bucket_id, name) values ('host-proofs', :'H' || '/' || t.v('L') || '/proof.jpg');
set role authenticated; set "request.jwt.claim.sub" = :'H';
select host_submit_listing(t.v('L')::uuid, :'H' || '/' || t.v('L') || '/proof.jpg', '', true);
set "request.jwt.claim.sub" = :'A'; select admin_review_listing(t.v('L')::uuid, 'APPROVE', '');
reset role;
update listings set seats_offered = 1 where id = t.v('L')::uuid;
set role authenticated; set "request.jwt.claim.sub" = :'C';
select t.err('W1 cannot wait while a seat is free', format($$select waitlist_join(%L::uuid)$$, t.v('L')), '%open right now%');
set "request.jwt.claim.sub" = :'B';
select t.setv('M', (join_with_wallet(t.v('L')::uuid, 'b@x.com', 1, (now() at time zone 'Africa/Lagos')::date) ->> 'membership_id'));
select t.err('W2 a member cannot wait for their own plan', format($$select waitlist_join(%L::uuid)$$, t.v('L')), '%already in%');
set "request.jwt.claim.sub" = :'H';
select t.err('W3 the host cannot wait for their own plan', format($$select waitlist_join(%L::uuid)$$, t.v('L')), '%your own%');
set "request.jwt.claim.sub" = :'C';
select t.ok('W4 first in line is position 1', (waitlist_join(t.v('L')::uuid) ->> 'position') = '1');
set "request.jwt.claim.sub" = :'E';
select t.ok('W5 second in line is position 2', (waitlist_join(t.v('L')::uuid) ->> 'position') = '2');
select t.ok('W6 status shows position and the count', (waitlist_status(t.v('L')::uuid) ->> 'position') = '2' and (waitlist_status(t.v('L')::uuid) ->> 'waiting') = '2');
select t.ok('W7 joining twice does not add a row', (waitlist_join(t.v('L')::uuid) ->> 'position') = '2' and t.cnt($$select count(*) from waitlist$$) = 2);
reset role;
select t.ok('W8 plan still full: scan tells nobody', waitlist_scan() = 0);
update memberships set status = 'COMPLETED', ends_at = now() - interval '1 day', completed_at = now() where id = t.v('M')::uuid;
select t.ok('W9 seat opens: exactly one person is told (the first)', waitlist_scan() = 1 and
  t.cnt($$select count(*) from notifications where type = 'WAITLIST_SEAT' and user_id = '$$ || :'C' || $$'$$) = 1 and
  t.cnt($$select count(*) from notifications where type = 'WAITLIST_SEAT' and user_id = '$$ || :'E' || $$'$$) = 0);
select t.ok('W10 that person got an email', t.cnt($$select count(*) from email_outbox where type = 'WAITLIST_SEAT' and to_user = '$$ || :'C' || $$'$$) = 1);
select t.ok('W11 the host was told the seat is open again', t.cnt($$select count(*) from notifications where user_id = '$$ || :'H' || $$' and title like 'A seat opened on your%'$$) = 1);
select t.ok('W12 scanning again adds nothing', waitlist_scan() = 0);
set role authenticated; set "request.jwt.claim.sub" = :'E';
select waitlist_leave(t.v('L')::uuid);
select t.ok('W13 leaving removes you', (waitlist_status(t.v('L')::uuid) ->> 'on_list') = 'false');
select t.err('W14 users cannot read the waitlist table', 'select count(*) from waitlist', '%permission denied%');
reset role;
set role anon;
select t.err('W15 visitors cannot join', format($$select waitlist_join(%L::uuid)$$, t.v('L')), '%permission denied%');
reset role;

select case when ok then 'PASS' else 'FAIL' end as r, name, case when ok then '' else detail end from t.results order by n;
select 'TOTAL', count(*) filter (where ok) || ' passed, ' || count(*) filter (where not ok) || ' failed' from t.results;
