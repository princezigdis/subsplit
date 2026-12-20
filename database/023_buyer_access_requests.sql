-- =====================================================================
-- 023  BUYER ACCESS ONBOARDING + HOST ACCESS REQUESTS
--  * Invite plans: buyer sends the email they want invited -> host gets a request.
--  * Login plans: buyer can ask the host for a one-time code (OTP) -> host gets a request.
--  * After the buyer tries the access: "Yes, I have access" / "Not yet".
--  Additive only. Chat messages reuse order_messages (no second chat system).
-- =====================================================================
alter table public.memberships add column if not exists access_confirmed_at timestamptz;
alter table public.memberships add column if not exists access_confirm text
  check (access_confirm is null or access_confirm in ('YES','NOT_YET'));

create table if not exists public.access_requests (
  id uuid primary key default gen_random_uuid(),
  membership_id uuid not null references public.memberships(id),
  listing_id uuid not null references public.listings(id),
  host_id uuid not null references public.profiles(id),
  buyer_id uuid not null references public.profiles(id),
  kind text not null check (kind in ('INVITE','OTP','NOT_YET')),
  detail text not null default '',
  status text not null default 'PENDING' check (status in ('PENDING','COMPLETED')),
  created_at timestamptz not null default now(),
  completed_at timestamptz
);
create index if not exists access_requests_host_idx on public.access_requests (host_id, status, created_at desc);
create index if not exists access_requests_member_idx on public.access_requests (membership_id, kind, status);
alter table public.access_requests enable row level security;
revoke all on public.access_requests from public, anon, authenticated;
grant all on public.access_requests to service_role;

create or replace function public._person_name(p_user uuid) returns text language sql stable security definer set search_path = public as $$
  select coalesce(nullif(split_part(trim(full_name), ' ', 1), ''), username, 'there') from profiles where id = p_user $$;
revoke all on function public._person_name(uuid) from public, anon, authenticated;

create or replace function public._plan_label(p_listing uuid) returns text language sql stable security definer set search_path = public as $$
  select s.name || ' ' || sp.name from listings l join service_plans sp on sp.id = l.plan_id join services s on s.id = sp.service_id where l.id = p_listing $$;
revoke all on function public._plan_label(uuid) from public, anon, authenticated;

-- an unread notification for the same thing is refreshed, never doubled
create or replace function public._notify_once(p_user uuid, p_type text, p_title text, p_body text, p_ref text) returns void
language plpgsql security definer set search_path = public as $$
begin
  if exists (select 1 from notifications where user_id = p_user and type = p_type and ref = p_ref and title = p_title and read_at is null) then
    update notifications set body = coalesce(p_body, ''), created_at = now() where user_id = p_user and type = p_type and ref = p_ref and title = p_title and read_at is null;
  else
    perform _notify(p_user, p_type, p_title, p_body, p_ref);
  end if;
end $$;
revoke all on function public._notify_once(uuid, text, text, text, text) from public, anon, authenticated;

-- one open request per kind per order (a second tap just reminds, it never spams the host)
create or replace function public._open_request(p_membership uuid, p_kind text, p_detail text) returns uuid
language plpgsql security definer set search_path = public as $$
declare m memberships; v_id uuid;
begin
  select * into m from memberships where id = p_membership;
  select id into v_id from access_requests where membership_id = p_membership and kind = p_kind and status = 'PENDING';
  if v_id is not null then update access_requests set detail = p_detail, created_at = now() where id = v_id; return v_id; end if;
  insert into access_requests (membership_id, listing_id, host_id, buyer_id, kind, detail)
    values (p_membership, m.listing_id, m.host_id, m.buyer_id, p_kind, coalesce(p_detail, '')) returning id into v_id;
  return v_id;
end $$;
revoke all on function public._open_request(uuid, text, text) from public, anon, authenticated;

-- ---- buyer: invite email -------------------------------------------------
create or replace function public.member_request_invite(p_membership uuid, p_email text) returns jsonb
language plpgsql security definer set search_path = public as $$
declare me profiles; m memberships; v_email text := lower(trim(coalesce(p_email, ''))); v_msg text; v_plan text;
begin
  me := _me();
  select * into m from memberships where id = p_membership and buyer_id = me.id;
  if not found then raise exception using errcode = '42501', message = 'Order not found.'; end if;
  if m.status not in ('ACTIVE','DISPUTED') then raise exception 'This order is not active.'; end if;
  if v_email !~ '^[^@\s]+@[^@\s]+\.[^@\s]+$' or length(v_email) > 200 then raise exception 'Enter a valid email address.'; end if;
  update memberships set contact = v_email, access_status = case when access_status = 'SENT' then 'WAITING' else access_status end where id = m.id;
  v_plan := _plan_label(m.listing_id);
  v_msg := format('Good evening %s, my email is %s. Can you add me for %s?', _person_name(m.host_id), v_email, v_plan);
  perform order_send(m.id, v_msg);
  perform _open_request(m.id, 'INVITE', v_email);
  perform _notify_once(m.host_id, 'ACCESS_REQUEST', 'Add @' || me.username || ' to ' || v_plan, v_email, m.id::text);
  return jsonb_build_object('ok', true);
end $$;

-- ---- buyer: OTP -----------------------------------------------------------
create or replace function public.member_request_otp(p_membership uuid) returns jsonb
language plpgsql security definer set search_path = public as $$
declare me profiles; m memberships; v_plan text;
begin
  me := _me();
  select * into m from memberships where id = p_membership and buyer_id = me.id;
  if not found then raise exception using errcode = '42501', message = 'Order not found.'; end if;
  if m.status not in ('ACTIVE','DISPUTED') then raise exception 'This order is not active.'; end if;
  v_plan := _plan_label(m.listing_id);
  perform order_send(m.id, format('I need OTP for my %s.', v_plan));
  perform _open_request(m.id, 'OTP', '');
  perform _notify_once(m.host_id, 'ACCESS_REQUEST', '@' || me.username || ' needs a code for ' || v_plan, 'Reply in the order chat.', m.id::text);
  return jsonb_build_object('ok', true);
end $$;

-- ---- buyer: did the access work? --------------------------------------------
create or replace function public.member_confirm_access(p_membership uuid, p_yes boolean) returns jsonb
language plpgsql security definer set search_path = public as $$
declare me profiles; m memberships; v_plan text;
begin
  me := _me();
  select * into m from memberships where id = p_membership and buyer_id = me.id;
  if not found then raise exception using errcode = '42501', message = 'Order not found.'; end if;
  v_plan := _plan_label(m.listing_id);
  if coalesce(p_yes, false) then
    update memberships set access_confirm = 'YES', access_confirmed_at = now() where id = m.id;
    update access_requests set status = 'COMPLETED', completed_at = now() where membership_id = m.id and status = 'PENDING';
    perform _chat_system(m.id, 'The member confirmed they have access.');
  else
    update memberships set access_confirm = 'NOT_YET', access_confirmed_at = null where id = m.id;
    perform _open_request(m.id, 'NOT_YET', 'The member says access is not working yet.');
    perform _chat_system(m.id, 'The member says they do not have access yet.');
    perform _notify_once(m.host_id, 'ACCESS_REQUEST', '@' || me.username || ' cannot access ' || v_plan || ' yet', 'Please check the order chat.', m.id::text);
  end if;
  return jsonb_build_object('ok', true, 'confirm', case when p_yes then 'YES' else 'NOT_YET' end);
end $$;

-- ---- host: list and close requests ----------------------------------------
create or replace function public.host_access_requests() returns jsonb
language plpgsql stable security definer set search_path = public as $$
declare me profiles;
begin
  me := _me();
  return coalesce((select jsonb_agg(x order by (x ->> 'status') = 'PENDING' desc, (x ->> 'created_at') desc) from (
    select jsonb_build_object('id', r.id, 'membership_id', r.membership_id, 'listing_id', r.listing_id, 'kind', r.kind, 'detail', r.detail,
      'status', r.status, 'created_at', r.created_at, 'completed_at', r.completed_at, 'buyer', b.username,
      'service', s.name, 'plan', sp.name, 'ends_at', m.ends_at) as x
    from access_requests r
    join memberships m on m.id = r.membership_id join profiles b on b.id = r.buyer_id
    join listings l on l.id = r.listing_id join service_plans sp on sp.id = l.plan_id join services s on s.id = sp.service_id
    where r.host_id = me.id and (r.status = 'PENDING' or r.completed_at > now() - interval '30 days')
    order by r.created_at desc limit 100) q), '[]'::jsonb);
end $$;

create or replace function public.host_complete_access_request(p_request uuid) returns jsonb
language plpgsql security definer set search_path = public as $$
declare me profiles; r access_requests;
begin
  me := _me();
  select * into r from access_requests where id = p_request and host_id = me.id for update;
  if not found then raise exception using errcode = '42501', message = 'Request not found.'; end if;
  if r.status = 'COMPLETED' then return jsonb_build_object('ok', true); end if;
  update access_requests set status = 'COMPLETED', completed_at = now() where id = r.id;
  if r.kind = 'INVITE' then perform host_mark_access_sent(r.membership_id); end if;
  return jsonb_build_object('ok', true);
end $$;

-- pending count for the dashboard badge
create or replace function public.host_pending_access_count() returns int
language sql stable security definer set search_path = public as $$
  select count(*)::int from access_requests where host_id = auth.uid() and status = 'PENDING' $$;

do $$ declare f text; begin
  foreach f in array array['member_request_invite(uuid,text)','member_request_otp(uuid)','member_confirm_access(uuid,boolean)',
    'host_access_requests()','host_complete_access_request(uuid)','host_pending_access_count()'] loop
    execute format('revoke all on function public.%s from public, anon', f);
    execute format('grant execute on function public.%s to authenticated', f);
  end loop; end $$;

-- the buyer's own order JSON also carries the confirmation state
-- (kept separate from access_status READY/WAITING/SENT, which the host drives)

-- the access sheet also needs the order id, confirmation state and dates
CREATE OR REPLACE FUNCTION public.get_access(p_listing uuid)
 RETURNS jsonb
 LANGUAGE plpgsql
 SECURITY DEFINER
 SET search_path TO 'public'
AS $function$
declare me profiles; l listings; p service_plans; m memberships; v_details text;
begin
  me := _me();
  select * into l from listings where id = p_listing;
  if not found then raise exception 'Plan not found.'; end if;
  select * into m from memberships where listing_id = p_listing and buyer_id = me.id
    and (status = 'DISPUTED' or (status = 'ACTIVE' and ends_at > now())) order by starts_at limit 1;
  if l.host_id <> me.id and m.id is null and not is_admin() then
    raise exception using errcode = '42501', message = 'Only members of this plan can see its access details.';
  end if;
  select * into p from service_plans where id = l.plan_id;
  v_details := _access_plain(p_listing);
  if m.id is null and l.host_id <> me.id then
    perform _audit_system('CREDENTIAL_VIEWED_BY_ADMIN', 'listing', p_listing::text, null, jsonb_build_object('admin', me.id), '');
  end if;
  return jsonb_build_object('access_type', p.access_type, 'details', coalesce(v_details, ''),
    'customer_instructions', p.customer_instructions, 'access_status', m.access_status, 'contact', m.contact,
    'membership_id', m.id, 'access_confirm', m.access_confirm, 'starts_at', m.starts_at, 'ends_at', m.ends_at,
    'renewal_date', l.renewal_date, 'service', (select s.name from services s where s.id = p.service_id), 'plan', p.name,
    'host', (select username from profiles where id = l.host_id), 'billing_days', p.duration_days);
end $function$;
