-- 033: order chat edit/delete, "unread for 2 minutes" email (one per unread chat), a few more email types.
-- Additive only. Nothing is dropped or deleted. Deleted messages are hidden from people but kept for support.

alter table public.order_messages
  add column if not exists edited_at timestamptz,
  add column if not exists deleted_at timestamptz,
  add column if not exists edit_history jsonb not null default '[]'::jsonb;

-- Unread-email bookkeeping (private, no public access)
create table if not exists public.chat_mail_state (k text primary key, v bigint not null);
insert into public.chat_mail_state (k, v) select 'start_id', coalesce(max(id), 0) from public.order_messages on conflict (k) do nothing;
create table if not exists public.chat_mail_log (
  membership_id uuid not null, user_id uuid not null, last_msg_id bigint not null default 0, last_sent_at timestamptz not null default now(),
  primary key (membership_id, user_id));
alter table public.chat_mail_state enable row level security;
alter table public.chat_mail_log enable row level security;
revoke all on public.chat_mail_state, public.chat_mail_log from anon, authenticated;

-- Chat JSON: shows "edited" and "deleted"; a deleted message has no text for people (support still sees it)
create or replace function public._chat_json(p_membership uuid, p_me uuid)
 returns jsonb language sql stable security definer set search_path to 'public'
as $function$
  select coalesce(jsonb_agg(jsonb_build_object('id', x.id, 'role', x.sender_role,
      'avatar_id', pr.avatar_id, 'sender', case x.sender_role when 'ADMIN' then 'SplitSub support' when 'SYSTEM' then 'SplitSub' else coalesce(pr.username, 'user') end,
      'body', case when x.deleted_at is not null and not is_admin() then '' else x.body end,
      'created_at', x.created_at, 'mine', x.sender_id is not distinct from p_me and x.sender_id is not null,
      'edited', x.edited_at is not null, 'deleted', x.deleted_at is not null,
      'history', case when is_admin() and jsonb_array_length(x.edit_history) > 0 then x.edit_history end) order by x.id), '[]'::jsonb)
  from (select * from order_messages where membership_id = p_membership and (visible_to_user or deleted_at is not null or is_admin()) order by id desc limit 300) x
  left join profiles pr on pr.id = x.sender_id;
$function$;

create or replace function public.order_edit_message(p_id bigint, p_body text)
 returns jsonb language plpgsql security definer set search_path to 'public'
as $function$
declare me profiles; x order_messages;
begin
  me := _me();
  select * into x from order_messages where id = p_id for update;
  if not found or x.sender_id is distinct from me.id or x.sender_role not in ('BUYER','HOST')
     or coalesce(_chat_role(x.membership_id, me.id), '') not in ('BUYER','HOST') then
    raise exception 'You can only edit your own messages.';
  end if;
  if x.deleted_at is not null then raise exception 'This message was deleted.'; end if;
  p_body := trim(coalesce(p_body, ''));
  if length(p_body) < 1 then raise exception 'Write a message first.'; end if;
  if length(p_body) > 2000 then raise exception 'That message is too long.'; end if;
  if p_body = x.body then return jsonb_build_object('ok', true, 'changed', false); end if;
  update order_messages set edit_history = edit_history || jsonb_build_array(jsonb_build_object('body', x.body, 'at', coalesce(x.edited_at, x.created_at))),
         body = p_body, edited_at = now() where id = p_id;
  return jsonb_build_object('ok', true, 'changed', true);
end $function$;

create or replace function public.order_delete_message(p_id bigint)
 returns jsonb language plpgsql security definer set search_path to 'public'
as $function$
declare me profiles; x order_messages;
begin
  me := _me();
  select * into x from order_messages where id = p_id for update;
  if not found or x.sender_id is distinct from me.id or x.sender_role not in ('BUYER','HOST')
     or coalesce(_chat_role(x.membership_id, me.id), '') not in ('BUYER','HOST') then
    raise exception 'You can only delete your own messages.';
  end if;
  if x.deleted_at is null then
    update order_messages set deleted_at = now(), visible_to_user = false where id = p_id;
  end if;
  return jsonb_build_object('ok', true);
end $function$;

revoke all on function public.order_edit_message(bigint, text), public.order_delete_message(bigint) from public, anon;
grant execute on function public.order_edit_message(bigint, text), public.order_delete_message(bigint) to authenticated;

-- ONE email per unread chat (no message text in it). After it is sent, no more emails for that chat until the person has read it.
create or replace function public.chat_unread_emails()
 returns integer language plpgsql security definer set search_path to 'public'
as $function$
declare r record; n int := 0; v_start bigint; v_service text; v_name text; v_email text; v_subject text; v_body text;
begin
  select v into v_start from chat_mail_state where k = 'start_id';
  for r in
    select m.id as mid, u.uid as rcpt, count(*) as cnt, max(x.id) as max_id, m.plan_id,
           (array_agg(x.sender_role order by x.id desc))[1] as last_role, (array_agg(x.sender_id order by x.id desc))[1] as last_sender
    from order_messages x
    join memberships m on m.id = x.membership_id
    cross join lateral (values (m.buyer_id), (m.host_id)) as u(uid)
    where x.id > coalesce(v_start, 0)
      and x.created_at <= now() - interval '2 minutes' and x.created_at > now() - interval '3 days'
      and x.sender_role in ('BUYER','HOST','ADMIN') and x.visible_to_user and x.deleted_at is null
      and x.sender_id is distinct from u.uid
      and x.id > coalesce((select rd.last_read_id from order_reads rd where rd.membership_id = m.id and rd.user_id = u.uid), 0)
      and (not exists (select 1 from chat_mail_log l where l.membership_id = m.id and l.user_id = u.uid)
           or coalesce((select rd.last_read_id from order_reads rd where rd.membership_id = m.id and rd.user_id = u.uid), 0)
              >= (select l.last_msg_id from chat_mail_log l where l.membership_id = m.id and l.user_id = u.uid))
    group by m.id, u.uid, m.plan_id
  loop
    select email into v_email from profiles where id = r.rcpt and status = 'ACTIVE';
    if coalesce(v_email, '') <> '' then
      select s.name into v_service from service_plans p join services s on s.id = p.service_id where p.id = r.plan_id;
      v_name := case when r.last_role = 'ADMIN' then 'SplitSub support' else '@' || coalesce((select username from profiles where id = r.last_sender), 'someone') end;
      v_subject := case when r.cnt = 1 then 'You have an unread message' else 'You have ' || r.cnt || ' unread messages' end;
      v_body := v_name || case when r.last_role = 'ADMIN' then ' wrote to you' else ' sent you ' || case when r.cnt = 1 then 'a message' else r.cnt || ' messages' end end
                || ' about your ' || coalesce(v_service, 'SplitSub') || ' order. Open SplitSub to read it and reply.';
      insert into email_outbox (to_user, to_email, type, subject, body) values (r.rcpt, v_email, 'UNREAD_MESSAGE', v_subject, v_body);
      n := n + 1;
    end if;
    insert into chat_mail_log (membership_id, user_id, last_msg_id, last_sent_at) values (r.mid, r.rcpt, r.max_id, now())
    on conflict (membership_id, user_id) do update set last_msg_id = excluded.last_msg_id, last_sent_at = excluded.last_sent_at;
  end loop;
  return n;
end $function$;
revoke all on function public.chat_unread_emails() from public, anon, authenticated;

-- More events now also send an email (seat access requests, completed orders, proofs, requests, referrals)
create or replace function public._notify(p_user uuid, p_type text, p_title text, p_body text default ''::text, p_ref text default null::text)
 returns void language plpgsql security definer set search_path to 'public'
as $function$
declare v_email text;
begin
  insert into notifications (user_id, type, title, body, ref) values (p_user, p_type, p_title, coalesce(p_body, ''), p_ref);
  if p_type = any (array['PAYMENT_SUCCESS','PAYMENT_FAILED','SUBSCRIPTION_JOINED','SUBSCRIPTION_RENEWED','NEW_MEMBER','ACCESS_AVAILABLE',
      'EXPIRING','EXPIRING_HOST','EARNING_AVAILABLE','REFUND','WITHDRAWAL_REQUESTED','WITHDRAWAL_APPROVED','WITHDRAWAL_PAID',
      'WITHDRAWAL_REJECTED','DISPUTE_OPENED','DISPUTE_RESOLVED','DISPUTE_PROOF','LISTING_APPROVED','LISTING_REJECTED','LISTING_SUSPENDED',
      'REFERRAL_REWARD','REQUEST_ADDED','REQUEST_DECLINED','ADMIN_CREDIT','ADJUSTMENT','SUPPORT_REPLY','ADMIN_ALERT',
      'HOST_RENEW_ASK','HOST_NOT_RENEWING','AUTO_RENEW_FAILED','SEAT_MOVED','MOVE_PAYMENT','CREATOR_PAYOUT',
      'ACCESS_REQUEST','ORDER_COMPLETED','PROOF_APPROVED','PROOF_REJECTED']) then
    select email into v_email from profiles where id = p_user;
    if coalesce(v_email, '') <> '' then
      insert into email_outbox (to_user, to_email, type, subject, body) values (p_user, v_email, p_type, left(p_title, 200), coalesce(p_body, ''));
    end if;
  end if;
end $function$;

-- Faster email delivery (was every 5 minutes) + the unread check every minute
select cron.alter_job(job_id := 4, schedule := '* * * * *');
select cron.schedule('subsplit-chat-unread', '* * * * *', 'select public.chat_unread_emails()');
