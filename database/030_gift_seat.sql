-- 030: gift a seat to another user by username (wallet only).
-- The payer's wallet is charged; the seat belongs to the recipient (access details, chat, renewal, refunds all go to the recipient).
alter table public.memberships add column if not exists gifted_by uuid references public.profiles(id) on delete set null;
create table if not exists public.gift_log (id bigint generated always as identity primary key, payer uuid not null, recipient uuid not null, listing_id uuid not null, created_at timestamptz not null default now());
alter table public.gift_log enable row level security;
revoke all on public.gift_log from anon, authenticated;

create or replace function public._gift_prorated(p_user uuid, p_recipient uuid, p_listing uuid, p_contact text, p_include_next boolean, p_agree text) returns uuid
language plpgsql security definer set search_path = public as $$
declare p_payment text := null; l listings; p service_plans; s services; q jsonb; v_buyer text; v_ref text; v_first uuid; v_id uuid; v_prev uuid;
        v_access text; v_contact text; v_price bigint; v_fee bigint; v_start timestamptz := now(); v_end timestamptz; v_end2 date;
        n int; i int; v_ready boolean; v_days int; v_total_fee bigint;
begin
  perform release_due_escrow();
  perform _join_check(p_recipient, p_listing, p_contact);          -- locks the listing row: no overselling
  select * into l from listings where id = p_listing;
  if l.host_stopping then raise exception 'This plan is not open right now.'; end if;
  if p_agree is distinct from _buyer_agreement_version() then raise exception 'Please accept the agreement to continue.'; end if;
  if exists (select 1 from memberships where listing_id = p_listing and buyer_id = p_recipient and status in ('ACTIVE','DISPUTED') and not renewed) then
    raise exception 'That person already has a seat in this plan.';
  end if;
  q := _prorate(p_listing, p_include_next);
  if not (q ->> 'ok')::boolean then raise exception '%', q ->> 'message'; end if;
  select * into p from service_plans where id = l.plan_id;
  select * into s from services where id = p.service_id;
  select username into v_buyer from profiles where id = p_recipient;
  v_ref := _ref('SUB');
  v_ready := p.access_type = 'LOGIN';
  v_access := case when v_ready then 'READY' else 'WAITING' end;
  v_contact := trim(coalesce(p_contact, ''));
  v_total_fee := (q ->> 'fee_kobo')::bigint;
  n := case when coalesce(p_include_next, false) then 2 else 1 end;
  v_days := (q ->> 'days_left')::int;
  for i in 1..n loop
    v_price := case when i = 1 then (q ->> 'this_cycle_kobo')::bigint else (q ->> 'next_month_kobo')::bigint end;
    v_fee := _fee(v_price);
    v_end := case when i = 1 then _lagos_midnight((q ->> 'renewal_date')::date)
                  else _lagos_midnight(_cycle_next((q ->> 'renewal_date')::date, p.duration_days)) end;
    if v_prev is not null then update memberships set renewed = true where id = v_prev; end if;
    insert into memberships (listing_id, plan_id, buyer_id, host_id, amount_kobo, fee_kobo, host_kobo, buyer_fee_kobo, contact, starts_at, ends_at,
                             access_status, payment_reference, txn_ref, release_at, renewed_from, order_ref, period_no, periods, auto_renew,
                             prorated, days_charged, agreement_version, agreement_accepted_at, gifted_by)
    values (l.id, p.id, p_recipient, l.host_id, v_price, v_fee, v_price - v_fee, case when i = 1 then v_total_fee else 0 end, v_contact, v_start, v_end,
            v_access, p_payment, case when i = 1 then v_ref else v_ref || '-' || i end,
            greatest(v_end, now() + make_interval(days => escrow_days())), v_prev, v_ref, i, n, false,
            true, case when i = 1 then v_days else null end, _buyer_agreement_version(), now(), p_user)
    returning id into v_id;
    if i = 1 then v_first := v_id; end if;
    perform _post(p_user, 'WALLET', 'SUBSCRIPTION', -v_price,
      'Seat: ' || s.name || ' · ' || p.name || case when i = 1 then ' · ' || v_days || ' days to renewal' else ' · next month' end,
      v_ref, v_id, l.id, p_payment);
    perform _post(l.host_id, 'PENDING', 'HOST_EARNING_PENDING', v_price - v_fee,
      s.name || ' seat · @' || v_buyer || case when i = 1 then '' else ' · next month' end, v_ref, v_id, l.id, p_payment);
    perform _creator_commission(p_recipient, v_id, v_price);
    v_prev := v_id;
    v_start := v_end;
  end loop;
  if v_total_fee > 0 then
    perform _post(p_user, 'WALLET', 'PURCHASE_FEE', -v_total_fee, 'Service fee · ' || s.name, v_ref, v_first, l.id, p_payment);
    perform _post(null, 'PLATFORM', 'PLATFORM_FEE', v_total_fee, 'Service fee · ' || s.name, v_ref, v_first, l.id);
  end if;
  select max(ends_at) into v_end from memberships where order_ref = v_ref;
  perform _notify(p_user, 'PAYMENT_SUCCESS', 'Gift sent: ' || s.name,
    'You paid for a ' || s.name || ' seat for @' || v_buyer || ' (order ' || v_ref || '). If the order is ever refunded, the money goes to @' || v_buyer || '''s wallet.', v_first::text);
  perform _notify(p_recipient, 'SUBSCRIPTION_JOINED', 'A gift: you joined ' || s.name || ' (from @' || (select username from profiles where id = p_user) || ')',
    'Order ' || v_ref || ' · until ' || _lagos_day(v_end) || '. '
    || case when v_ready then 'Your access details are ready in My Subs.'
       else 'Tell the host which email to add. We will let you know when access is sent.' end, v_first::text);
  perform _notify(l.host_id, 'NEW_MEMBER', 'New order for your ' || s.name || ' plan',
    '@' || v_buyer || ' joined (order ' || v_ref || ', paid until ' || _lagos_day(v_end) || ').'
    || case when v_ready then '' else ' Please send access and mark it as sent.' end, v_first::text);
  perform _chat_system(v_first, 'Gift order ' || v_ref || ' created for ' || s.name || ' · ' || p.name || ' (until ' || _lagos_day(v_end) || '). '
    || 'Use this chat for anything about this order.'
    || case when v_ready then '' else ' Host: please send access to the member and tap "Mark sent".' end);
  perform _referral_check(p_recipient, v_first, (select sum(amount_kobo) from memberships where order_ref = v_ref)::bigint);
  return v_first;
end $$;
revoke all on function public._gift_prorated(uuid, uuid, uuid, text, boolean, text) from public, anon, authenticated;

create or replace function public.gift_seat_wallet(p_listing uuid, p_username text, p_contact text default '', p_include_next boolean default false, p_agree text default null) returns jsonb
language plpgsql security definer set search_path = public as $$
declare me profiles; r profiles; m text; q jsonb; v_id uuid; v_wallet bigint;
begin
  me := _me();
  m := maintenance_on();
  if m is not null then raise exception 'Purchases are paused for maintenance. %', m; end if;
  select * into r from profiles where lower(username) = lower(trim(coalesce(p_username, ''))) and closed_at is null;
  if not found or r.status <> 'ACTIVE' then raise exception 'We could not find an active user with that username.'; end if;
  if r.id = me.id then raise exception 'To buy a seat for yourself, use Join seat.'; end if;
  if (select count(*) from gift_log where payer = me.id and created_at > now() - interval '24 hours') >= 10 then
    raise exception 'You can send up to 10 gifts a day. Please try again tomorrow.'; end if;
  if exists (select 1 from memberships where listing_id = p_listing and buyer_id = r.id and (status = 'DISPUTED' or (status = 'ACTIVE' and ends_at > now()))) then
    raise exception 'That person already has a seat in this plan.'; end if;
  q := _prorate(p_listing, p_include_next);
  if not (q ->> 'ok')::boolean then raise exception '%', q ->> 'message'; end if;
  v_wallet := _balance(me.id, 'WALLET');
  if v_wallet < (q ->> 'total_kobo')::bigint then
    raise exception 'Your wallet needs % more for this gift. Top up your wallet first.', _naira((q ->> 'total_kobo')::bigint - v_wallet); end if;
  v_id := _gift_prorated(me.id, r.id, p_listing, p_contact, p_include_next, p_agree);
  insert into gift_log (payer, recipient, listing_id) values (me.id, r.id, p_listing);
  return jsonb_build_object('membership_id', v_id, 'recipient', r.username);
end $$;
revoke all on function public.gift_seat_wallet(uuid, text, text, boolean, text) from public, anon;
grant execute on function public.gift_seat_wallet(uuid, text, text, boolean, text) to authenticated;
