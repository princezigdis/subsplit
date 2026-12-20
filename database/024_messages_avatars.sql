-- =====================================================================
-- 024  MESSAGES (retention, header inbox) + PRESET AVATARS
--  * Messages are never deleted. After the retention period they are hidden from the
--    two users (visible_to_user = false); support/admin keeps full access.
--  * Every account gets a preset SVG avatar (avatar_id). No uploads.
-- =====================================================================
alter table public.order_messages add column if not exists visible_to_user boolean not null default true;
alter table public.order_messages add column if not exists admin_archived boolean not null default false;
create index if not exists order_messages_visible_idx on public.order_messages (membership_id, id) where visible_to_user;

-- retention: hide messages of orders that ended more than 90 days ago (a setting could be added later)
create or replace function public.hide_old_messages(p_days int default 90) returns int
language plpgsql security definer set search_path = public as $$
declare n int;
begin
  update order_messages x set visible_to_user = false
   from memberships m
   where m.id = x.membership_id and x.visible_to_user and m.status <> 'ACTIVE' and m.status <> 'DISPUTED'
     and m.ends_at < now() - make_interval(days => greatest(p_days, 30));
  get diagnostics n = row_count;
  if n > 0 then perform _audit_system('MESSAGES_HIDDEN', 'order_messages', '*', null, jsonb_build_object('count', n), 'retention'); end if;
  return n;
end $$;
revoke all on function public.hide_old_messages(int) from public, anon, authenticated;
do $$ begin
  if to_regclass('cron.job') is not null then
    if not exists (select 1 from cron.job where jobname = 'hide-old-messages') then
      execute $q$select cron.schedule('hide-old-messages', '17 3 * * *', 'select public.hide_old_messages(90)')$q$;
    end if;
  end if;
end $$;

-- admin: archive / unarchive a whole chat from the admin inbox (nothing is deleted)
create or replace function public.admin_archive_chat(p_membership uuid, p_archived boolean) returns void
language plpgsql security definer set search_path = public as $$
begin
  perform _need_admin();
  update order_messages set admin_archived = coalesce(p_archived, true) where membership_id = p_membership;
  perform _audit('CHAT_ARCHIVED', 'membership', p_membership::text, null, jsonb_build_object('archived', p_archived), '');
end $$;
revoke all on function public.admin_archive_chat(uuid, boolean) from public, anon;
grant execute on function public.admin_archive_chat(uuid, boolean) to authenticated;

-- ---- avatars -----------------------------------------------------------
alter table public.profiles add column if not exists avatar_id text;
alter table public.profiles add column if not exists avatar_url text;   -- reserved; presets only for now
create or replace function public._avatar_ids() returns text[] language sql immutable as $$
  select array['av01','av02','av03','av04','av05','av06','av07','av08','av09','av10','av11','av12'] $$;
update public.profiles set avatar_id = (_avatar_ids())[1 + abs(hashtext(id::text)) % 12] where avatar_id is null;
alter table public.profiles drop constraint if exists profiles_avatar_valid;
alter table public.profiles add constraint profiles_avatar_valid check (avatar_id is null or avatar_id = any (public._avatar_ids()));
create or replace function public._profile_avatar_default() returns trigger language plpgsql as $$
begin
  if new.avatar_id is null then new.avatar_id := (_avatar_ids())[1 + abs(hashtext(new.id::text)) % 12]; end if;
  return new;
end $$;
drop trigger if exists profiles_avatar_default on public.profiles;
create trigger profiles_avatar_default before insert on public.profiles for each row execute function public._profile_avatar_default();

create or replace function public.set_my_avatar(p_avatar text) returns jsonb
language plpgsql security definer set search_path = public as $$
declare me profiles;
begin
  me := _me();
  if p_avatar is null or not (p_avatar = any (_avatar_ids())) then raise exception 'Pick one of the avatars shown.'; end if;
  update profiles set avatar_id = p_avatar where id = me.id;
  return jsonb_build_object('avatar_id', p_avatar);
end $$;
revoke all on function public.set_my_avatar(text) from public, anon;
grant execute on function public.set_my_avatar(text) to authenticated;


CREATE OR REPLACE FUNCTION public._chat_json(p_membership uuid, p_me uuid)
 RETURNS jsonb
 LANGUAGE sql
 STABLE SECURITY DEFINER
 SET search_path TO 'public'
AS $function$
  select coalesce(jsonb_agg(jsonb_build_object('id', x.id, 'role', x.sender_role,
      'avatar_id', pr.avatar_id, 'sender', case x.sender_role when 'ADMIN' then 'SplitSub support' when 'SYSTEM' then 'SplitSub' else coalesce(pr.username, 'user') end,
      'body', x.body, 'created_at', x.created_at, 'mine', x.sender_id is not distinct from p_me and x.sender_id is not null) order by x.id), '[]'::jsonb)
  from (select * from order_messages where membership_id = p_membership and (visible_to_user or is_admin()) order by id desc limit 300) x
  left join profiles pr on pr.id = x.sender_id;
$function$;


CREATE OR REPLACE FUNCTION public.my_overview()
 RETURNS jsonb
 LANGUAGE plpgsql
 SECURITY DEFINER
 SET search_path TO 'public'
AS $function$
declare me profiles;
begin
  me := _me();
  return jsonb_build_object(
    'profile', jsonb_build_object('id', me.id, 'full_name', me.full_name, 'username', me.username, 'phone', me.phone, 'email', me.email,
                                  'verified_host', me.verified_host, 'created_at', me.created_at, 'referral_code', me.referral_code, 'avatar_id', me.avatar_id),
    'balances', jsonb_build_object(
       'wallet_kobo', _balance(me.id, 'WALLET'), 'earnings_kobo', _balance(me.id, 'EARNINGS'), 'pending_kobo', _balance(me.id, 'PENDING'),
       'available_kobo', _balance(me.id, 'WALLET') + _balance(me.id, 'EARNINGS'),
       'pending_matures_at', (select min(release_at) from memberships where host_id = me.id and escrow = 'HELD' and status = 'ACTIVE'),
       'withdrawn_kobo', coalesce((select sum(amount_kobo) from withdrawals where user_id = me.id and status = 'PAID'), 0),
       'processing_kobo', coalesce((select sum(amount_kobo) from withdrawals where user_id = me.id and status in ('PENDING','APPROVED')), 0),
       'total_earned_kobo', coalesce((select sum(amount_kobo) from wallet_transactions where user_id = me.id and type = 'HOST_EARNING'), 0)),
    'unread', (select count(*) from notifications where user_id = me.id and read_at is null),
    'unread_chats', (select count(*) from order_messages x join memberships m on m.id = x.membership_id
                     left join order_reads r on r.membership_id = x.membership_id and r.user_id = me.id
                     where x.visible_to_user and (m.buyer_id = me.id or m.host_id = me.id) and x.sender_role <> 'SYSTEM' and x.sender_id is distinct from me.id
                       and x.id > coalesce(r.last_read_id, 0)));
end $function$;


CREATE OR REPLACE FUNCTION public.my_orders()
 RETURNS jsonb
 LANGUAGE plpgsql
 SECURITY DEFINER
 SET search_path TO 'public'
AS $function$
declare me profiles;
begin
  me := _me();
  return coalesce((select jsonb_agg(_order_obj(m.id) || jsonb_build_object(
      'role', case when m.buyer_id = me.id then 'BUYER' else 'HOST' end,
      'counterparty', case when m.buyer_id = me.id then h.username else b.username end,
      'unread', (select count(*) from order_messages x where x.visible_to_user and x.membership_id = m.id and x.sender_role <> 'SYSTEM' and x.sender_id is distinct from me.id
                 and x.id > coalesce((select r.last_read_id from order_reads r where r.membership_id = m.id and r.user_id = me.id), 0)),
      'last_message_at', (select max(created_at) from order_messages x where x.membership_id = m.id and x.visible_to_user),
      'last_message', (select left(body, 80) from order_messages x where x.membership_id = m.id and x.visible_to_user and x.sender_role <> 'SYSTEM' order by id desc limit 1),
      'counterparty_avatar', case when m.buyer_id = me.id then h.avatar_id else b.avatar_id end,
      'can_complete', (m.buyer_id = me.id and m.status = 'ACTIVE' and m.completed_at is null and m.access_status in ('READY','SENT')))
      order by m.created_at desc)
    from memberships m join profiles b on b.id = m.buyer_id join profiles h on h.id = m.host_id
    where m.buyer_id = me.id or m.host_id = me.id), '[]'::jsonb);
end $function$;


CREATE OR REPLACE FUNCTION public.admin_order_chats(p_search text DEFAULT ''::text)
 RETURNS jsonb
 LANGUAGE plpgsql
 SECURITY DEFINER
 SET search_path TO 'public'
AS $function$
declare q text := '%' || lower(trim(coalesce(p_search, ''))) || '%';
begin
  perform _need_admin();
  return coalesce((select jsonb_agg(_order_obj(m.id) || jsonb_build_object(
      'archived', coalesce((select bool_and(admin_archived) from order_messages x where x.membership_id = m.id), false), 'buyer_avatar', b.avatar_id, 'host_avatar', h.avatar_id,
      'messages', (select count(*) from order_messages x where x.membership_id = m.id and x.sender_role <> 'SYSTEM'),
      'last_message_at', (select max(created_at) from order_messages x where x.membership_id = m.id),
      'last_message', (select left(body, 90) from order_messages x where x.membership_id = m.id and x.sender_role <> 'SYSTEM' order by id desc limit 1))
      order by (m.status = 'DISPUTED') desc, coalesce((select max(created_at) from order_messages x where x.membership_id = m.id), m.created_at) desc)
    from (select * from memberships order by created_at desc limit 400) m
    join profiles b on b.id = m.buyer_id join profiles h on h.id = m.host_id
    where lower(coalesce(m.txn_ref, '') || ' ' || b.username || ' ' || h.username) like q), '[]'::jsonb);
end $function$;


CREATE OR REPLACE FUNCTION public._listing_obj(p_id uuid)
 RETURNS jsonb
 LANGUAGE sql
 STABLE SECURITY DEFINER
 SET search_path TO 'public'
AS $function$
  select jsonb_build_object(
    'id', l.id, 'status', l.status, 'service_id', s.id, 'service', s.name, 'category', s.category,
    'logo_color', s.logo_color, 'logo_url', s.logo_url, 'sharing_rules', s.sharing_rules,
    'plan_id', p.id, 'plan', p.name, 'access_type', p.access_type, 'duration_days', p.duration_days,
    'allowed_months', to_jsonb(p.allowed_months),
    'customer_instructions', p.customer_instructions,
    'normal_kobo', p.normal_price_kobo, 'compare_kobo', coalesce(p.compare_price_kobo, p.normal_price_kobo), 'markup_pct', l.markup_pct,
    'seat_kobo', _seat_price(p.normal_price_kobo, p.max_seats, l.markup_pct),
    'buyer_fee_kobo', buyer_fee_for(_seat_price(p.normal_price_kobo, p.max_seats, l.markup_pct)),
    'total_kobo', _seat_price(p.normal_price_kobo, p.max_seats, l.markup_pct) + buyer_fee_for(_seat_price(p.normal_price_kobo, p.max_seats, l.markup_pct)),
    'savings_kobo', greatest(coalesce(p.compare_price_kobo, p.normal_price_kobo) - _seat_price(p.normal_price_kobo, p.max_seats, l.markup_pct), 0),
    'seats_total', l.seats_offered, 'seats_occupied', least(_occupied(l.id), l.seats_offered),
    'seats_available', greatest(l.seats_offered - _occupied(l.id), 0),
    'host_id', l.host_id, 'host_username', h.username, 'host_avatar', h.avatar_id, 'host_name', split_part(h.full_name, ' ', 1),
    'host_verified', h.verified_host, 'note', l.note, 'renewal_date', l.renewal_date,
    'members_total', (select count(*) from memberships m where m.listing_id = l.id),
    'created_at', l.created_at)
  from listings l join service_plans p on p.id = l.plan_id join services s on s.id = p.service_id join profiles h on h.id = l.host_id
  where l.id = p_id;
$function$;

