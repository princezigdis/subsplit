-- =====================================================================
--  024 tests: message retention, inbox counts, avatars. One PASS/FAIL row each.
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
select payment_create(:'B', 'K-B1', 'TOPUP', 2000000); select payment_complete('K-B1', 2000000, 'NGN', 's1', 'card');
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
select order_send(t.v('M')::uuid, 'hello host');
set "request.jwt.claim.sub" = :'H';
select t.ok('E1 host has 1 unread chat', (my_overview() ->> 'unread_chats')::int >= 1);
select order_send(t.v('M')::uuid, 'hello buyer');
reset role;
-- end the order long ago, then run retention
update memberships set status = 'COMPLETED', ends_at = now() - interval '200 days' where id = t.v('M')::uuid;
select t.ok('E2 retention hides old messages', hide_old_messages(90) >= 2);
select t.ok('E3 nothing was deleted', t.cnt(format($$select count(*) from order_messages where membership_id = %L$$, t.v('M'))) >= 2);
set role authenticated; set "request.jwt.claim.sub" = :'B';
select t.ok('E4 buyer no longer sees hidden messages', jsonb_array_length(order_chat(t.v('M')::uuid) -> 'messages') = 0);
select t.ok('E5 hidden messages do not count as unread', (my_overview() ->> 'unread_chats')::int = 0);
set "request.jwt.claim.sub" = :'A';
select t.ok('E6 admin still reads the full chat', jsonb_array_length(admin_order_chat(t.v('M')::uuid) -> 'messages') >= 2);
select admin_archive_chat(t.v('M')::uuid, true);
select t.ok('E7 admin archive flag set, messages kept', t.cnt(format($$select count(*) from order_messages where membership_id = %L and admin_archived$$, t.v('M'))) >= 2);
set "request.jwt.claim.sub" = :'E';
select t.err('E8 non-admin cannot archive', format($$select admin_archive_chat(%L::uuid, true)$$, t.v('M')), '%');
select t.err('E9 users cannot run retention', 'select hide_old_messages(90)', '%permission denied%');
-- avatars
select t.ok('E10 every profile has an avatar', t.cnt('select count(*) from profiles where avatar_id is null') = 0);
select t.err('E11 unknown avatar refused', $$select set_my_avatar('evil<script>')$$, '%avatars%');
select set_my_avatar('av07');
select t.ok('E12 avatar saved and returned', (my_overview() -> 'profile' ->> 'avatar_id') = 'av07');
select t.err('E13 cannot write another profile directly', format($$update profiles set avatar_id='av01' where id = %L$$, :'H'), '%');
reset role;
insert into auth.users (id, email, raw_user_meta_data) values ('00000000-0000-0000-0000-0000000000aa', 'newbie@subsplit.test', '{"full_name":"New User"}');
select t.ok('E15 new sign-ups get a default avatar', (select avatar_id from profiles where id = '00000000-0000-0000-0000-0000000000aa') is not null);

-- 026 additions: outfits
reset role;
select t.ok('G1 plain id is valid', _avatar_ok('av01'));
select t.ok('G2 outfit id is valid', _avatar_ok('av05:gown:3') and _avatar_ok('av12:suit'));
select t.ok('G3 junk is not valid', not _avatar_ok('av13') and not _avatar_ok('av01:cape') and not _avatar_ok('av01:suit:9') and not _avatar_ok('av01:suit;drop'));
set role authenticated; set "request.jwt.claim.sub" = :'B';
select set_my_avatar('av03:suit:2');
select t.ok('G4 outfit saved', (select avatar_id from profiles where id = :'B'::uuid) = 'av03:suit:2');
select t.err('G5 bad outfit refused', $$select set_my_avatar('av03:cape')$$, '%Pick one%');
reset role;
select t.ok('G6 new sign-ups start as Kai', (select avatar_id from profiles where id = '00000000-0000-0000-0000-0000000000aa') = 'av01');

-- 027 additions: spending summary
set role authenticated; set "request.jwt.claim.sub" = :'B';
select t.ok('H1 summary returns a list', jsonb_typeof(my_spending_summary() -> 'items') = 'array');
select t.ok('H2 summary numbers are sane', (my_spending_summary() ->> 'monthly_saved_kobo')::bigint >= 0 and (my_spending_summary() ->> 'spent_total_kobo')::bigint >= 0);
reset role;
select t.ok('H3 anonymous visitors cannot call it', not has_function_privilege('anon', 'public.my_spending_summary()', 'execute'));

select case when ok then 'PASS' else 'FAIL' end as r, name, case when ok then '' else detail end from t.results order by n;
select 'TOTAL', count(*) filter (where ok) || ' passed, ' || count(*) filter (where not ok) || ' failed' from t.results;

