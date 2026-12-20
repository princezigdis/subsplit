-- =====================================================================
--  028 tests: network flags and fraud checks. One PASS/FAIL row each.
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

\set F '00000000-0000-0000-0000-0000000000f1'
\set G '00000000-0000-0000-0000-0000000000f2'
\set I '00000000-0000-0000-0000-0000000000f3'
\set J '00000000-0000-0000-0000-0000000000f4'
insert into auth.users (id, email, raw_user_meta_data) values
 (:'F', 'f@subsplit.test', '{"full_name":"F User"}'), (:'G', 'g@subsplit.test', '{"full_name":"G User"}'),
 (:'I', 'i@subsplit.test', '{"full_name":"I User"}'), (:'J', 'j@subsplit.test', '{"full_name":"J User"}') on conflict do nothing;
create or replace function t.cnt(q text) returns bigint language plpgsql security definer set search_path = public as $$ declare n bigint; begin execute q into n; return n; end $$;
grant execute on function t.cnt(text) to authenticated, service_role;
reset role;
-- network flags
set role service_role;
select t.setv('r1', risk_record_ip(:'B', '10.0.0.1')::text);
select t.setv('r2', risk_record_ip(:'C', '10.0.0.1')::text);
select t.ok('I1 first two accounts: no warning', (t.v('r1')::jsonb ->> 'warned') = 'false' and (t.v('r2')::jsonb ->> 'warned') = 'false');
select t.setv('r3', risk_record_ip(:'E', '10.0.0.1')::text);
reset role;
select t.ok('I2 third account is warned, not blocked', (t.v('r3')::jsonb ->> 'warned') = 'true' and (t.v('r3')::jsonb ->> 'blocked') = 'false');
select t.ok('I3 shared-network flag opened', t.cnt($$select count(*) from risk_flags where kind = 'IP_SHARED' and ip = '10.0.0.1' and status = 'OPEN'$$) = 1);
select t.ok('I4 the warned user got a notice', t.cnt($$select count(*) from notifications where type = 'SECURITY_NOTICE' and user_id = '$$ || :'E' || $$'$$) = 1);
select t.ok('I5 admin was alerted', t.cnt($$select count(*) from notifications where type = 'ADMIN_ALERT' and user_id = '$$ || :'A' || $$' and title like '3 accounts%'$$) = 1);
set role service_role;
select t.setv('r4', risk_record_ip(:'F', '10.0.0.1')::text);
reset role;
select t.ok('I6 fourth account is not blocked', (t.v('r4')::jsonb ->> 'blocked') = 'false');
set role service_role;
select t.setv('r5', risk_record_ip(:'G', '10.0.0.1')::text);
reset role;
select t.ok('I7 fifth new account is blocked', (t.v('r5')::jsonb ->> 'blocked') = 'true');
select t.ok('I8 and it is suspended', (select status from profiles where id = :'G'::uuid) = 'SUSPENDED');
select t.ok('I9 the first four stay active', t.cnt($$select count(*) from profiles where status = 'SUSPENDED'$$) = 1);
select t.ok('I10 auto-block flag raised', t.cnt($$select count(*) from risk_flags where kind = 'IP_AUTO_BLOCK'$$) = 1);
set role service_role;
select risk_record_ip(:'F', '10.0.0.1');
reset role;
select t.ok('I11 same account again adds no new notice', t.cnt($$select count(*) from notifications where type = 'SECURITY_NOTICE'$$) = 2);
-- admin tools
set role authenticated; set "request.jwt.claim.sub" = :'A';
select t.ok('J1 admin sees the flags', jsonb_array_length(admin_risk_flags('OPEN')) >= 2);
select t.ok('J2 admin sees the accounts on a network', jsonb_array_length(admin_ip_accounts('10.0.0.1') -> 'accounts') = 5);
select admin_allow_ip('10.0.0.1', 'office wifi');
select admin_risk_user_status(:'G', 'ACTIVE', 'restore');
select t.ok('J3 allowing a network closes its flags', t.cnt($$select count(*) from risk_flags where ip = '10.0.0.1' and status = 'OPEN'$$) = 0);
reset role;
select t.ok('J4 user restored', (select status from profiles where id = :'G'::uuid) = 'ACTIVE');
set role service_role;
select t.setv('r6', risk_record_ip(:'I', '10.0.0.1')::text);
reset role;
select t.ok('J5 allowed network is never blocked', (t.v('r6')::jsonb ->> 'blocked') = 'false');
set role authenticated; set "request.jwt.claim.sub" = :'A';
select admin_block_ip('10.9.9.9', 'abuse');
reset role;
update profiles set created_at = now() - interval '30 days' where id = :'B';
set role service_role;
select t.setv('r7', risk_record_ip(:'J', '10.9.9.9')::text);
select t.setv('r8', risk_record_ip(:'B', '10.9.9.9')::text);
reset role;
select t.ok('J6 a new account on a blocked network is blocked and suspended', (t.v('r7')::jsonb ->> 'blocked') = 'true' and (select status from profiles where id = :'J'::uuid) = 'SUSPENDED');
select t.ok('J7 an old account is signed out but not suspended', (t.v('r8')::jsonb ->> 'blocked') = 'true' and (select status from profiles where id = :'B'::uuid) = 'ACTIVE');
set role authenticated; set "request.jwt.claim.sub" = :'B';
select t.err('J8 normal users cannot read flags', 'select admin_risk_flags(''OPEN'')', '%');
select t.err('J9 normal users cannot block a network', $$select admin_block_ip('1.2.3.4', 'x')$$, '%');
select t.err('J10 users cannot record IPs themselves', $$select risk_record_ip('$$ || :'B' || $$', '1.1.1.1')$$, '%permission denied%');
select t.err('J11 users cannot read the tables', 'select count(*) from risk_flags', '%permission denied%');
reset role;
set role anon;
select t.err('J12 visitors cannot call admin tools', 'select admin_risk_flags(''OPEN'')', '%permission denied%');
reset role;
-- fraud rules
set role service_role;
select payment_create(:'B', 'K-B1', 'TOPUP', 2000000); select payment_complete('K-B1', 2000000, 'NGN', 's1', 'card');
reset role;
update risk_settings set cfg = cfg || '{"topup_big_kobo":1000000}'::jsonb where id = 1;
select t.ok('K1 scan flags a large top-up', risk_scan() >= 1 and t.cnt($$select count(*) from risk_flags where kind = 'BIG_TOPUP'$$) = 1);
select t.ok('K2 scanning again adds nothing', risk_scan() = 0);
set role authenticated; set "request.jwt.claim.sub" = :'A';
select admin_risk_review((select id from risk_flags where kind = 'BIG_TOPUP'), 'DISMISS', 'normal customer');
reset role;
select t.ok('K3 a dismissed flag is not raised again', risk_scan() = 0 and t.cnt($$select count(*) from risk_flags where kind = 'BIG_TOPUP'$$) = 1);
insert into withdrawals (user_id, amount_kobo, bank_name, account_number, account_name, status, ledger_reference, fee_kobo, payout_kobo)
  values (:'B', 1900000, 'Test Bank', '0123456789', 'Bola Buyer', 'PENDING', 'W-K4', 0, 1900000);
select t.ok('K4 deposit then withdrawal with no purchase is flagged', risk_scan() >= 1 and t.cnt($$select count(*) from risk_flags where kind = 'QUICK_CASHOUT'$$) = 1);
set role authenticated; set "request.jwt.claim.sub" = :'A';
select t.err('K5 unknown setting refused', $$select admin_save_risk_settings('{"evil":5}'::jsonb)$$, '%Unknown%');
select admin_save_risk_settings('{"ip_warn_at":4}'::jsonb);
reset role;
select t.ok('K6 setting saved', _risk_cfg('ip_warn_at', 0) = 4);

select case when ok then 'PASS' else 'FAIL' end as r, name, case when ok then '' else detail end from t.results order by n;
select 'TOTAL', count(*) filter (where ok) || ' passed, ' || count(*) filter (where not ok) || ' failed' from t.results;
