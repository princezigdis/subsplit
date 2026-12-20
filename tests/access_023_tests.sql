-- =====================================================================
--  023 tests: buyer access requests (invite email, OTP, confirmation). One PASS/FAIL row each.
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
select payment_create(:'B', 'H-B1', 'TOPUP', 2000000); select payment_complete('H-B1', 2000000, 'NGN', 'r1', 'card');
reset role;
set role authenticated; set "request.jwt.claim.sub" = :'H';
select t.setv('L', (host_create_listing(t.v('netflix')::uuid, 30, 4, 'Email: host@x.com Password: s3cret') ->> 'listing_id'));
reset role;
insert into storage.objects (bucket_id, name) values ('host-proofs', :'H' || '/' || t.v('L') || '/proof.jpg');
set role authenticated; set "request.jwt.claim.sub" = :'H';
select host_submit_listing(t.v('L')::uuid, :'H' || '/' || t.v('L') || '/proof.jpg', '', true);
set "request.jwt.claim.sub" = :'A'; select admin_review_listing(t.v('L')::uuid, 'APPROVE', '');
set "request.jwt.claim.sub" = :'B';
select t.setv('M', (join_with_wallet(t.v('L')::uuid, 'b@x.com', 1, (now() at time zone 'Africa/Lagos')::date) ->> 'membership_id'));
reset role;
select t.setv('bal0', t.bal(:'B','WALLET')::text);
select t.ok('D0 membership created', t.v('M') is not null, coalesce(t.v('M'), 'null'));
create or replace function t.cnt(q text) returns bigint language plpgsql security definer set search_path = public as $$ declare n bigint; begin execute q into n; return n; end $$;
grant execute on function t.cnt(text) to authenticated, service_role;

set role authenticated; set "request.jwt.claim.sub" = :'B';
select t.err('D1 bad email refused', format($$select member_request_invite(%L::uuid, 'not-an-email')$$, t.v('M')), '%valid email%');
select member_request_invite(t.v('M')::uuid, 'Bola@Example.com');
select t.ok('D2 invite request opens one pending request', t.cnt(format($$select count(*) from access_requests where membership_id = %L and kind='INVITE' and status='PENDING'$$, t.v('M'))) = 1);
select member_request_invite(t.v('M')::uuid, 'bola2@example.com');
select t.ok('D3 sending again does not duplicate the request', t.cnt(format($$select count(*) from access_requests where membership_id = %L and kind='INVITE'$$, t.v('M'))) = 1);
select t.ok('D4 email saved lower-case on the order', t.sel(format($$select contact from memberships where id = %L$$, t.v('M'))) = 'bola2@example.com');
select t.ok('D5 chat message uses the agreed wording', t.cnt(format($$select count(*) from order_messages where membership_id = %L and body like 'Good evening Hannah, my email is bola@example.com. Can you add me for Netflix%%?'$$, t.v('M'))) = 1);
select member_request_otp(t.v('M')::uuid);
select t.ok('D6 OTP message wording', t.cnt(format($$select count(*) from order_messages where membership_id = %L and body like 'I need OTP for my Netflix %%.'$$, t.v('M'))) = 1);
set "request.jwt.claim.sub" = :'E';
select t.err('D7 stranger cannot request invite', format($$select member_request_invite(%L::uuid, 'e@x.com')$$, t.v('M')), '%not found%');
select t.err('D8 stranger cannot request OTP', format($$select member_request_otp(%L::uuid)$$, t.v('M')), '%not found%');
select t.err('D9 stranger cannot confirm', format($$select member_confirm_access(%L::uuid, true)$$, t.v('M')), '%not found%');
select t.ok('D10 stranger sees no host requests', jsonb_array_length(host_access_requests()) = 0);
set "request.jwt.claim.sub" = :'H';
select t.ok('D11 host sees both pending requests', jsonb_array_length(host_access_requests()) = 2 and host_pending_access_count() = 2);
select t.ok('D12 host notified once per request (no duplicates)', t.cnt(format($$select count(*) from notifications where user_id = %L and type='ACCESS_REQUEST'$$, :'H')) = 2);
select t.setv('R', (select x ->> 'id' from jsonb_array_elements(host_access_requests()) x where x ->> 'kind' = 'INVITE'));
set "request.jwt.claim.sub" = :'E';
select t.err('D13 another user cannot complete a host request', format($$select host_complete_access_request(%L::uuid)$$, t.v('R')), '%not found%');
set "request.jwt.claim.sub" = :'H';
select host_complete_access_request(t.v('R')::uuid);
select t.ok('D14 completing an invite marks access SENT', t.sel(format($$select access_status from memberships where id = %L$$, t.v('M'))) = 'SENT');
select t.ok('D15 pending first, completed after', (host_access_requests() -> 0 ->> 'status') = 'PENDING' and (host_access_requests() -> 1 ->> 'status') = 'COMPLETED');
set "request.jwt.claim.sub" = :'B';
select member_confirm_access(t.v('M')::uuid, false);
select t.ok('D16 Not yet is recorded and the host is alerted', t.sel(format($$select access_confirm from memberships where id = %L$$, t.v('M'))) = 'NOT_YET' and t.cnt(format($$select count(*) from access_requests where membership_id = %L and kind='NOT_YET' and status='PENDING'$$, t.v('M'))) = 1);
select member_confirm_access(t.v('M')::uuid, true);
select t.ok('D17 Yes confirms and closes every open request', t.sel(format($$select access_confirm from memberships where id = %L$$, t.v('M'))) = 'YES' and t.cnt(format($$select count(*) from access_requests where membership_id = %L and status='PENDING'$$, t.v('M'))) = 0);
select t.err('D18 users cannot read access_requests directly', 'select * from access_requests', '%permission denied%');
reset role;
select t.ok('D19 order and money untouched by onboarding', t.bal(:'B','WALLET') = t.v('bal0')::bigint);

select case when ok then 'PASS' else 'FAIL' end as r, name, case when ok then '' else detail end from t.results order by n;
select 'TOTAL', count(*) filter (where ok) || ' passed, ' || count(*) filter (where not ok) || ' failed' from t.results;
