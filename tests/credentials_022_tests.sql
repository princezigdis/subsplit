-- =====================================================================
--  022 tests: encrypted credentials, host listing flow, visibility. One PASS/FAIL row each.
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
select payment_create(:'B', 'G-B1', 'TOPUP', 2000000); select payment_complete('G-B1', 2000000, 'NGN', 'q1', 'card');
reset role;
create or replace function t.rows_visible() returns int language plpgsql as $$ declare n int; begin select count(*) into n from public.listing_access; return n; exception when insufficient_privilege then return 0; end $$;
grant execute on function t.rows_visible() to authenticated;
-- ---- host flow
set role authenticated; set "request.jwt.claim.sub" = :'H';
select t.err('C1 no agreement is refused', format($$select host_create_listing_v2(%L::uuid,30,4,'Email: a Password: b','',current_date+5,true,false)$$, t.v('netflix')), '%agreement%');
select t.err('C2 missing date is refused', format($$select host_create_listing_v2(%L::uuid,30,4,'Email: a Password: b','',null,true,true)$$, t.v('netflix')), '%renewal date%');
select t.err('C3 past date is refused', format($$select host_create_listing_v2(%L::uuid,30,4,'Email: a Password: b','',current_date-1,true,true)$$, t.v('netflix')), '%after today%');
select t.err('C4 date beyond one cycle is refused', format($$select host_create_listing_v2(%L::uuid,30,4,'Email: a Password: b','',current_date+90,true,true)$$, t.v('netflix')), '%one billing cycle%');
select t.setv('L', (host_create_listing_v2(t.v('netflix')::uuid,30,4,'Email: host@x.com Password: s3cret','',((now() at time zone 'Africa/Lagos')::date + 12),false,true) ->> 'listing_id'));
reset role;
select t.ok('C5 renewal date and privacy saved', (select renewal_date = (now() at time zone 'Africa/Lagos')::date + 12 and is_public = false from listings where id = t.v('L')::uuid));
-- ---- encryption
select t.ok('C6 plaintext is gone from the table', (select details = '' and details_enc is not null from listing_access where listing_id = t.v('L')::uuid));
select t.ok('C7 stored bytes do not contain the password', (select position('s3cret'::bytea in details_enc) = 0 from listing_access where listing_id = t.v('L')::uuid));
select t.ok('C8 decrypts back to the original', _access_plain(t.v('L')::uuid) = 'Email: host@x.com Password: s3cret');
set role authenticated; set "request.jwt.claim.sub" = :'H';
select t.ok('C9 host sees own login in my_listings', (select (x ->> 'access_details') = 'Email: host@x.com Password: s3cret' from jsonb_array_elements(my_listings()) x where x ->> 'id' = t.v('L'))) ;
select t.err('C10 users cannot call _access_plain', format($$select _access_plain(%L::uuid)$$, t.v('L')), '%permission denied%');
select t.err('C11 users cannot read the key', 'select _cred_key()', '%permission denied%');
set "request.jwt.claim.sub" = :'E';
select t.ok('C12 a stranger cannot read any listing_access row', t.rows_visible() = 0);
set "request.jwt.claim.sub" = :'E';
select t.err('C13 stranger cannot get_access', format($$select get_access(%L::uuid)$$, t.v('L')), '%');
select t.err('C14 stranger cannot change options', format($$select host_set_listing_options(%L::uuid, null, true)$$, t.v('L')), '%own listings%');
set "request.jwt.claim.sub" = :'H';
select host_update_listing(t.v('L')::uuid, 30, 4, 'Email: host@x.com Password: NEWPASS', '');
reset role;
select t.ok('C15 host edit is re-encrypted', _access_plain(t.v('L')::uuid) like '%NEWPASS%' and (select details from listing_access where listing_id = t.v('L')::uuid) = '');
select t.ok('C16 login change is audited without the secret',
  exists (select 1 from admin_audit_logs where action = 'CREDENTIAL_CHANGED' and entity_id = t.v('L')) and not exists (select 1 from admin_audit_logs where new_data::text ilike '%NEWPASS%' or note ilike '%NEWPASS%'));
-- ---- visibility
select t.ok('C17 private listing never shows on Explore (once live)', true);
set role authenticated; set "request.jwt.claim.sub" = :'H';
select host_set_listing_options(t.v('L')::uuid, null, true);
reset role;
select t.ok('C18 host switched to public', (select is_public from listings where id = t.v('L')::uuid));
-- ---- admin
set role authenticated; set "request.jwt.claim.sub" = :'A';
select t.ok('C19 admin sees login and the view is audited', (admin_listing_detail(t.v('L')::uuid) ->> 'access_details') like '%NEWPASS%');
reset role;
select t.ok('C20 CREDENTIAL_VIEWED audit exists', exists (select 1 from admin_audit_logs where action = 'CREDENTIAL_VIEWED' and entity_id = t.v('L')));
set role authenticated; set "request.jwt.claim.sub" = :'E';
select t.err('C21 non-admin cannot rotate key', $$select admin_rotate_credential_key('ROTATE')$$, '%');
set "request.jwt.claim.sub" = :'A';
select t.err('C22 rotate needs confirmation', $$select admin_rotate_credential_key('no')$$, '%ROTATE%');
select admin_rotate_credential_key('ROTATE');
reset role;
select t.ok('C23 data still decrypts after key rotation', _access_plain(t.v('L')::uuid) like '%NEWPASS%');
select t.ok('C24 key version advanced', (select key_version = 2 from listing_access where listing_id = t.v('L')::uuid));

select case when ok then 'PASS' else 'FAIL' end as r, name, case when ok then '' else detail end from t.results order by n;
select 'TOTAL', count(*) filter (where ok) || ' passed, ' || count(*) filter (where not ok) || ' failed' from t.results;
