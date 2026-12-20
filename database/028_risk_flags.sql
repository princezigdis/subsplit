-- =====================================================================
-- 028  RISK: same-network account flags (warn at 3, block new accounts at 5) + fraud checks
--  * Everything is additive. Nothing here is blocked automatically except a NEW account that
--    is the 5th (or more) on one network; an admin can undo that with one button.
--  * Flags are only visible to admins, through RPCs. Tables have RLS on and no policies.
-- =====================================================================
create table if not exists public.risk_ip_seen (
  user_id uuid not null references public.profiles(id) on delete cascade,
  ip text not null, first_seen timestamptz not null default now(), last_seen timestamptz not null default now(), hits int not null default 1,
  primary key (user_id, ip));
create index if not exists risk_ip_seen_ip on public.risk_ip_seen (ip);
create table if not exists public.risk_flags (
  id uuid primary key default gen_random_uuid(),
  kind text not null, severity text not null default 'MEDIUM' check (severity in ('LOW','MEDIUM','HIGH')),
  user_id uuid references public.profiles(id) on delete set null, ip text, ref text, detail jsonb not null default '{}'::jsonb,
  status text not null default 'OPEN' check (status in ('OPEN','DISMISSED','ACTIONED')),
  note text not null default '', created_at timestamptz not null default now(), reviewed_by uuid, reviewed_at timestamptz);
create index if not exists risk_flags_open on public.risk_flags (status, created_at desc);
create table if not exists public.risk_blocked_ips (ip text primary key, note text not null default '', created_by uuid, created_at timestamptz not null default now());
create table if not exists public.risk_allowed_ips (ip text primary key, note text not null default '', created_by uuid, created_at timestamptz not null default now());
create table if not exists public.risk_settings (id int primary key check (id = 1), cfg jsonb not null);
insert into public.risk_settings (id, cfg) values (1, jsonb_build_object(
  'ip_warn_at', 3, 'ip_block_at', 5, 'ip_new_days', 3,
  'topup_big_kobo', 10000000, 'topup_burst_count', 5, 'topup_burst_minutes', 60,
  'cashout_hours', 24, 'cashout_pct', 80, 'refund_count', 2, 'refund_days', 7,
  'failed_count', 5, 'failed_minutes', 60)) on conflict (id) do nothing;
alter table public.risk_ip_seen enable row level security;
alter table public.risk_flags enable row level security;
alter table public.risk_blocked_ips enable row level security;
alter table public.risk_allowed_ips enable row level security;
alter table public.risk_settings enable row level security;
revoke all on public.risk_ip_seen, public.risk_flags, public.risk_blocked_ips, public.risk_allowed_ips, public.risk_settings from anon, authenticated;

create or replace function public._risk_cfg(p_key text, p_default numeric) returns numeric
language sql stable security definer set search_path = public as $$
  select coalesce((select (cfg ->> p_key)::numeric from risk_settings where id = 1), p_default) $$;

-- one open flag per (kind, user, ip, ref); a flag with a ref is never raised twice even if dismissed
create or replace function public._risk_flag(p_kind text, p_sev text, p_user uuid, p_ip text, p_ref text, p_detail jsonb, p_title text, p_body text)
returns uuid language plpgsql security definer set search_path = public as $$
declare v_id uuid;
begin
  if exists (select 1 from risk_flags f where f.kind = p_kind and f.user_id is not distinct from p_user and f.ip is not distinct from p_ip and f.ref is not distinct from p_ref
             and (p_ref is not null or f.status = 'OPEN')) then
    return null;
  end if;
  insert into risk_flags (kind, severity, user_id, ip, ref, detail) values (p_kind, p_sev, p_user, p_ip, p_ref, coalesce(p_detail, '{}'::jsonb)) returning id into v_id;
  perform _notify_admins('ADMIN_ALERT', p_title, p_body, v_id::text);
  return v_id;
end $$;
revoke all on function public._risk_flag(text, text, uuid, text, text, jsonb, text, text) from public, anon, authenticated;

-- called by the track-ip Edge Function (service role only) after every sign-in
create or replace function public.risk_record_ip(p_user uuid, p_ip text) returns jsonb
language plpgsql security definer set search_path = public as $$
declare pr profiles; v_ip text := left(trim(coalesce(p_ip, '')), 64); v_new boolean; n int; v_warn int; v_block int; v_days int;
        v_blocked boolean := false; v_warned boolean := false; v_is_new_acct boolean;
begin
  if v_ip = '' then return jsonb_build_object('blocked', false, 'warned', false, 'accounts', 0); end if;
  select * into pr from profiles where id = p_user;
  if not found then return jsonb_build_object('blocked', false, 'warned', false, 'accounts', 0); end if;
  if exists (select 1 from admin_users where user_id = p_user) then return jsonb_build_object('blocked', false, 'warned', false, 'accounts', 0); end if;
  v_warn := _risk_cfg('ip_warn_at', 3); v_block := _risk_cfg('ip_block_at', 5); v_days := _risk_cfg('ip_new_days', 3);
  v_is_new_acct := pr.created_at > now() - make_interval(days => v_days);
  insert into risk_ip_seen (user_id, ip) values (p_user, v_ip)
    on conflict (user_id, ip) do update set last_seen = now(), hits = risk_ip_seen.hits + 1
    returning (xmax = 0) into v_new;
  select count(distinct user_id) into n from risk_ip_seen where ip = v_ip;
  if exists (select 1 from risk_allowed_ips where ip = v_ip) then return jsonb_build_object('blocked', false, 'warned', false, 'accounts', n); end if;

  if exists (select 1 from risk_blocked_ips where ip = v_ip) then
    if v_is_new_acct and pr.status = 'ACTIVE' then update profiles set status = 'SUSPENDED' where id = p_user; end if;
    perform _risk_flag('IP_BLOCKED_LOGIN', 'MEDIUM', p_user, v_ip, null, jsonb_build_object('accounts', n),
      'Blocked network used: @' || pr.username, '@' || pr.username || ' tried to use SplitSub from a network you blocked (' || v_ip || ').');
    return jsonb_build_object('blocked', true, 'warned', false, 'accounts', n);
  end if;

  if n >= v_block and v_new and v_is_new_acct then
    if pr.status = 'ACTIVE' then update profiles set status = 'SUSPENDED' where id = p_user; end if;
    perform _risk_flag('IP_AUTO_BLOCK', 'HIGH', p_user, v_ip, null, jsonb_build_object('accounts', n),
      'New account blocked: ' || n || ' accounts on one network', '@' || pr.username || ' is account number ' || n || ' on network ' || v_ip || ' and was suspended automatically. Open Risk to review or restore it.');
    v_blocked := true;
  elsif n >= v_warn then
    perform _risk_flag('IP_SHARED', case when n >= v_block then 'HIGH' else 'MEDIUM' end, null, v_ip, null, jsonb_build_object('accounts', n),
      n || ' accounts on one network', n || ' different accounts have signed in from the same network (' || v_ip || '). It may be shared Wi-Fi. Open Risk to look.');
    update risk_flags set detail = jsonb_build_object('accounts', n), severity = case when n >= v_block then 'HIGH' else severity end
      where kind = 'IP_SHARED' and ip = v_ip and status = 'OPEN';
    if v_new then
      perform _notify_once(p_user, 'SECURITY_NOTICE', 'Several accounts use your network',
        'We noticed more than 2 accounts signing in from the same network. If this is shared Wi-Fi, that is fine. Opening or sharing many accounts can lead to a block. Contact support if you need help.', v_ip);
      v_warned := true;
    end if;
  end if;
  return jsonb_build_object('blocked', v_blocked, 'warned', v_warned, 'accounts', n);
end $$;
revoke all on function public.risk_record_ip(uuid, text) from public, anon, authenticated;
grant execute on function public.risk_record_ip(uuid, text) to service_role;

-- fraud rules, run every 10 minutes (flags only, nothing is blocked)
create or replace function public.risk_scan() returns int
language plpgsql security definer set search_path = public as $$
declare r record; n int := 0; v_id uuid;
begin
  for r in select p.reference, p.user_id, p.paid_kobo, u.username from payments p join profiles u on u.id = p.user_id
           where p.purpose = 'TOPUP' and p.status = 'SUCCESS' and coalesce(p.verified_at, p.created_at) > now() - interval '48 hours'
             and p.paid_kobo >= _risk_cfg('topup_big_kobo', 10000000) loop
    v_id := _risk_flag('BIG_TOPUP', 'MEDIUM', r.user_id, null, r.reference, jsonb_build_object('amount_kobo', r.paid_kobo),
      'Large top-up: @' || r.username, '@' || r.username || ' topped up ' || _naira(r.paid_kobo) || ' (' || r.reference || ').');
    if v_id is not null then n := n + 1; end if;
  end loop;
  for r in select p.user_id, u.username, count(*) c, sum(p.paid_kobo) s from payments p join profiles u on u.id = p.user_id
           where p.purpose = 'TOPUP' and p.status = 'SUCCESS' and coalesce(p.verified_at, p.created_at) > now() - make_interval(mins => _risk_cfg('topup_burst_minutes', 60)::int)
           group by p.user_id, u.username having count(*) >= _risk_cfg('topup_burst_count', 5) loop
    v_id := _risk_flag('TOPUP_BURST', 'MEDIUM', r.user_id, null, to_char(date_trunc('hour', now()), 'YYYY-MM-DD"T"HH24'), jsonb_build_object('count', r.c, 'total_kobo', r.s),
      'Many top-ups: @' || r.username, '@' || r.username || ' made ' || r.c || ' top-ups (' || _naira(r.s) || ') in a short time.');
    if v_id is not null then n := n + 1; end if;
  end loop;
  for r in select w.id, w.user_id, w.amount_kobo, u.username,
             (select coalesce(sum(p.paid_kobo), 0) from payments p where p.user_id = w.user_id and p.purpose = 'TOPUP' and p.status = 'SUCCESS'
                and coalesce(p.verified_at, p.created_at) between w.created_at - make_interval(hours => _risk_cfg('cashout_hours', 24)::int) and w.created_at) dep,
             (select count(*) from memberships m where m.buyer_id = w.user_id and m.created_at between w.created_at - make_interval(hours => _risk_cfg('cashout_hours', 24)::int) and w.created_at) buys
           from withdrawals w join profiles u on u.id = w.user_id where w.created_at > now() - interval '48 hours' loop
    if r.dep > 0 and r.buys = 0 and r.amount_kobo >= r.dep * _risk_cfg('cashout_pct', 80) / 100 then
      v_id := _risk_flag('QUICK_CASHOUT', 'HIGH', r.user_id, null, r.id::text, jsonb_build_object('deposited_kobo', r.dep, 'withdrawal_kobo', r.amount_kobo),
        'Deposit then withdrawal: @' || r.username, '@' || r.username || ' deposited ' || _naira(r.dep) || ' and asked to withdraw ' || _naira(r.amount_kobo) || ' without buying anything.');
      if v_id is not null then n := n + 1; end if;
    end if;
  end loop;
  for r in select m.buyer_id user_id, u.username, count(*) c from memberships m join profiles u on u.id = m.buyer_id
           where m.refund_kobo > 0 and m.created_at > now() - make_interval(days => _risk_cfg('refund_days', 7)::int)
           group by m.buyer_id, u.username having count(*) >= _risk_cfg('refund_count', 2) loop
    v_id := _risk_flag('RAPID_REFUNDS', 'MEDIUM', r.user_id, null, to_char(current_date, 'YYYY-MM-DD'), jsonb_build_object('count', r.c),
      'Repeated refunds: @' || r.username, '@' || r.username || ' has ' || r.c || ' refunded orders in a short time.');
    if v_id is not null then n := n + 1; end if;
  end loop;
  for r in select p.user_id, u.username, count(*) c from payments p join profiles u on u.id = p.user_id
           where p.status = 'FAILED' and p.created_at > now() - make_interval(mins => _risk_cfg('failed_minutes', 60)::int)
           group by p.user_id, u.username having count(*) >= _risk_cfg('failed_count', 5) loop
    v_id := _risk_flag('FAILED_PAYMENTS', 'LOW', r.user_id, null, to_char(date_trunc('hour', now()), 'YYYY-MM-DD"T"HH24'), jsonb_build_object('count', r.c),
      'Many failed payments: @' || r.username, '@' || r.username || ' had ' || r.c || ' failed payments in a short time.');
    if v_id is not null then n := n + 1; end if;
  end loop;
  return n;
end $$;
revoke all on function public.risk_scan() from public, anon, authenticated;

do $$ begin
  if to_regclass('cron.job') is not null then
    perform cron.unschedule(jobid) from cron.job where jobname = 'subsplit-risk-scan';
    execute $c$select cron.schedule('subsplit-risk-scan', '*/10 * * * *', 'select public.risk_scan()')$c$;
  end if;
exception when others then raise notice 'risk cron not scheduled: %', sqlerrm;
end $$;

-- ---------------- admin RPCs ----------------
create or replace function public.admin_risk_flags(p_status text default 'OPEN') returns jsonb
language plpgsql stable security definer set search_path = public as $$
begin
  perform _need_admin();
  return coalesce((select jsonb_agg(x order by x.created_at desc) from (
    select f.id, f.kind, f.severity, f.status, f.ip, f.ref, f.detail, f.note, f.created_at, f.reviewed_at, f.user_id,
           u.username, u.email, u.status as user_status,
           case when f.ip is null then null else (select count(distinct s.user_id) from risk_ip_seen s where s.ip = f.ip) end as accounts_on_ip,
           case when f.ip is null then false else exists (select 1 from risk_blocked_ips b where b.ip = f.ip) end as ip_blocked,
           case when f.ip is null then false else exists (select 1 from risk_allowed_ips a where a.ip = f.ip) end as ip_allowed
    from risk_flags f left join profiles u on u.id = f.user_id
    where p_status is null or p_status = '' or f.status = p_status order by f.created_at desc limit 200) x), '[]'::jsonb);
end $$;

create or replace function public.admin_risk_review(p_id uuid, p_action text, p_note text default '') returns void
language plpgsql security definer set search_path = public as $$
begin
  perform _need_admin();
  if p_action not in ('DISMISS','ACTION','REOPEN') then raise exception 'Unknown action.'; end if;
  update risk_flags set status = case p_action when 'DISMISS' then 'DISMISSED' when 'ACTION' then 'ACTIONED' else 'OPEN' end,
    note = left(coalesce(p_note, ''), 500), reviewed_by = auth.uid(), reviewed_at = now() where id = p_id;
  if not found then raise exception 'Flag not found.'; end if;
  perform _audit('RISK_REVIEW', 'risk_flag', p_id::text, null, jsonb_build_object('action', p_action), left(coalesce(p_note, ''), 200));
end $$;

create or replace function public.admin_ip_accounts(p_ip text) returns jsonb
language plpgsql stable security definer set search_path = public as $$
begin
  perform _need_admin();
  return jsonb_build_object(
    'blocked', exists (select 1 from risk_blocked_ips where ip = p_ip), 'allowed', exists (select 1 from risk_allowed_ips where ip = p_ip),
    'accounts', coalesce((select jsonb_agg(jsonb_build_object('id', u.id, 'username', u.username, 'email', u.email, 'status', u.status, 'created_at', u.created_at,
                  'first_seen', s.first_seen, 'last_seen', s.last_seen, 'hits', s.hits) order by s.first_seen)
                from risk_ip_seen s join profiles u on u.id = s.user_id where s.ip = p_ip), '[]'::jsonb));
end $$;

create or replace function public.admin_block_ip(p_ip text, p_note text default '') returns void
language plpgsql security definer set search_path = public as $$
begin
  perform _need_admin();
  p_ip := left(trim(coalesce(p_ip, '')), 64); if p_ip = '' then raise exception 'No network given.'; end if;
  delete from risk_allowed_ips where ip = p_ip;
  insert into risk_blocked_ips (ip, note, created_by) values (p_ip, left(coalesce(p_note, ''), 300), auth.uid()) on conflict (ip) do update set note = excluded.note;
  update risk_flags set status = 'ACTIONED', reviewed_by = auth.uid(), reviewed_at = now() where ip = p_ip and status = 'OPEN' and kind in ('IP_SHARED','IP_AUTO_BLOCK','IP_BLOCKED_LOGIN');
  perform _audit('RISK_BLOCK_IP', 'ip', p_ip, null, null, left(coalesce(p_note, ''), 200));
end $$;
create or replace function public.admin_unblock_ip(p_ip text) returns void
language plpgsql security definer set search_path = public as $$
begin
  perform _need_admin(); delete from risk_blocked_ips where ip = trim(p_ip);
  perform _audit('RISK_UNBLOCK_IP', 'ip', trim(p_ip), null, null, '');
end $$;
create or replace function public.admin_allow_ip(p_ip text, p_note text default '') returns void
language plpgsql security definer set search_path = public as $$
begin
  perform _need_admin();
  p_ip := left(trim(coalesce(p_ip, '')), 64); if p_ip = '' then raise exception 'No network given.'; end if;
  delete from risk_blocked_ips where ip = p_ip;
  insert into risk_allowed_ips (ip, note, created_by) values (p_ip, left(coalesce(p_note, ''), 300), auth.uid()) on conflict (ip) do update set note = excluded.note;
  update risk_flags set status = 'DISMISSED', reviewed_by = auth.uid(), reviewed_at = now() where ip = p_ip and status = 'OPEN';
  perform _audit('RISK_ALLOW_IP', 'ip', p_ip, null, null, left(coalesce(p_note, ''), 200));
end $$;
create or replace function public.admin_risk_ip_lists() returns jsonb
language plpgsql stable security definer set search_path = public as $$
begin
  perform _need_admin();
  return jsonb_build_object(
    'blocked', coalesce((select jsonb_agg(jsonb_build_object('ip', ip, 'note', note, 'created_at', created_at) order by created_at desc) from risk_blocked_ips), '[]'::jsonb),
    'allowed', coalesce((select jsonb_agg(jsonb_build_object('ip', ip, 'note', note, 'created_at', created_at) order by created_at desc) from risk_allowed_ips), '[]'::jsonb),
    'settings', (select cfg from risk_settings where id = 1));
end $$;
create or replace function public.admin_risk_user_status(p_id uuid, p_status text, p_note text default '') returns void
language plpgsql security definer set search_path = public as $$
begin
  perform _need_admin();
  if p_status not in ('ACTIVE','SUSPENDED') then raise exception 'Unknown status.'; end if;
  if p_id = auth.uid() or exists (select 1 from admin_users where user_id = p_id) then raise exception 'Admins cannot be changed here.'; end if;
  update profiles set status = p_status where id = p_id;
  if p_status = 'SUSPENDED' then update listings set status = 'SUSPENDED', updated_at = now() where host_id = p_id and status in ('LIVE','PENDING_REVIEW'); end if;
  perform _audit('RISK_USER_STATUS', 'profile', p_id::text, null, jsonb_build_object('status', p_status), left(coalesce(p_note, ''), 200));
end $$;
create or replace function public.admin_save_risk_settings(p jsonb) returns void
language plpgsql security definer set search_path = public as $$
declare k text; v numeric;
begin
  perform _need_admin();
  for k in select jsonb_object_keys(p) loop
    if k not in ('ip_warn_at','ip_block_at','ip_new_days','topup_big_kobo','topup_burst_count','topup_burst_minutes','cashout_hours','cashout_pct','refund_count','refund_days','failed_count','failed_minutes') then
      raise exception 'Unknown setting.'; end if;
    v := (p ->> k)::numeric;
    if v is null or v < 1 or v > 1000000000 then raise exception 'Every number must be 1 or more.'; end if;
  end loop;
  update risk_settings set cfg = cfg || p where id = 1;
  perform _audit('RISK_SETTINGS', 'risk_settings', '1', null, p, '');
end $$;
create or replace function public.admin_risk_scan_now() returns int
language plpgsql security definer set search_path = public as $$
begin perform _need_admin(); return risk_scan(); end $$;

do $$ declare f text; begin
  foreach f in array array['admin_risk_flags(text)','admin_risk_review(uuid,text,text)','admin_ip_accounts(text)','admin_block_ip(text,text)','admin_unblock_ip(text)',
    'admin_allow_ip(text,text)','admin_risk_ip_lists()','admin_risk_user_status(uuid,text,text)','admin_save_risk_settings(jsonb)','admin_risk_scan_now()'] loop
    execute format('revoke all on function public.%s from public, anon', f);
    execute format('grant execute on function public.%s to authenticated', f);
  end loop;
end $$;
