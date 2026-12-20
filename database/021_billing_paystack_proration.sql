-- =====================================================================
-- 021  BILLING: dynamic buyer service fee, shared-renewal proration,
--      shortfall checkout, Paystack-ready payments
--  * Additive and idempotent. Nothing is dropped. Replaced functions that
--    change signature are renamed *_pre021 and locked, not deleted.
--  * Defaults reproduce today's behaviour exactly (flat N200 fee).
-- =====================================================================

-- ---- settings: buyer service fee -----------------------------------
alter table public.platform_settings add column if not exists buyer_fee_min_kobo bigint not null default 20000;
alter table public.platform_settings add column if not exists buyer_fee_bps int not null default 0;
alter table public.platform_settings add column if not exists buyer_fee_tiers jsonb not null default '[]'::jsonb;
do $$ begin
  if not exists (select 1 from pg_constraint where conname = 'buyer_fee_min_range') then
    alter table public.platform_settings add constraint buyer_fee_min_range check (buyer_fee_min_kobo between 0 and 100000000); end if;
  if not exists (select 1 from pg_constraint where conname = 'buyer_fee_bps_range') then
    alter table public.platform_settings add constraint buyer_fee_bps_range check (buyer_fee_bps between 0 and 2000); end if;
end $$;

-- flat minimum (kept for older callers)
create or replace function public.buyer_fee_kobo() returns bigint
language sql stable security definer set search_path = public as $$ select buyer_fee_min_kobo from platform_settings where id = 1 $$;

-- Fee for a purchase of p_amount_kobo.
--   fee = max(minimum, tier-or-percentage fee)   (documented in docs/BILLING.md)
-- tiers: [{"upto_kobo": 500000, "flat_kobo": 20000}, {"upto_kobo": null, "bps": 300}]  first match wins
create or replace function public.buyer_fee_for(p_amount_kobo bigint) returns bigint
language plpgsql stable security definer set search_path = public as $$
declare s platform_settings; t jsonb; v bigint;
begin
  select * into s from platform_settings where id = 1;
  p_amount_kobo := greatest(coalesce(p_amount_kobo, 0), 0);
  if jsonb_typeof(s.buyer_fee_tiers) = 'array' and jsonb_array_length(s.buyer_fee_tiers) > 0 then
    for t in select value from jsonb_array_elements(s.buyer_fee_tiers) with ordinality as x(value, n) order by n loop
      if (t ->> 'upto_kobo') is null or p_amount_kobo <= (t ->> 'upto_kobo')::bigint then
        v := case when t ? 'flat_kobo' then (t ->> 'flat_kobo')::bigint else (p_amount_kobo * (t ->> 'bps')::bigint + 5000) / 10000 end;
        return greatest(v, s.buyer_fee_min_kobo);
      end if;
    end loop;
  end if;
  return greatest(s.buyer_fee_min_kobo, (p_amount_kobo * s.buyer_fee_bps + 5000) / 10000);
end $$;
revoke all on function public.buyer_fee_for(bigint) from public, anon;
grant execute on function public.buyer_fee_for(bigint) to authenticated, service_role;

create or replace function public.admin_buyer_fee() returns jsonb
language plpgsql stable security definer set search_path = public as $$
begin
  perform _need_admin();
  return (select jsonb_build_object('min_kobo', buyer_fee_min_kobo, 'bps', buyer_fee_bps, 'tiers', buyer_fee_tiers) from platform_settings where id = 1);
end $$;

create or replace function public.admin_save_buyer_fee(p_min_kobo bigint, p_bps int, p_tiers jsonb default '[]'::jsonb) returns jsonb
language plpgsql security definer set search_path = public as $$
declare t jsonb; n int; i int := 0; prev bigint := 0; up bigint; old jsonb; v_out jsonb := '[]'::jsonb;
begin
  perform _need_admin();
  if p_min_kobo is null or p_min_kobo < 0 or p_min_kobo > 100000000 then raise exception 'The minimum fee must be between N0 and N1,000,000.'; end if;
  if p_bps is null or p_bps < 0 or p_bps > 2000 then raise exception 'The percentage must be between 0 and 20 percent.'; end if;
  p_tiers := coalesce(p_tiers, '[]'::jsonb);
  if jsonb_typeof(p_tiers) <> 'array' then raise exception 'Send the fee tiers as a list.'; end if;
  n := jsonb_array_length(p_tiers);
  if n > 10 then raise exception 'Use at most 10 fee tiers.'; end if;
  for t in select value from jsonb_array_elements(p_tiers) loop
    i := i + 1;
    up := nullif(t ->> 'upto_kobo', '')::bigint;
    if up is null and i < n then raise exception 'Only the last tier can have no upper limit.'; end if;
    if up is not null and up <= prev then raise exception 'Tier limits must go up (row %).', i; end if;
    if (t ? 'flat_kobo') = (t ? 'bps') then raise exception 'Row %: give either a flat amount or a percentage.', i; end if;
    if t ? 'flat_kobo' and ((t ->> 'flat_kobo')::bigint < 0 or (t ->> 'flat_kobo')::bigint > 100000000) then raise exception 'Row %: flat fee out of range.', i; end if;
    if t ? 'bps' and ((t ->> 'bps')::int < 0 or (t ->> 'bps')::int > 2000) then raise exception 'Row %: percentage must be 0 to 20.', i; end if;
    v_out := v_out || jsonb_build_array(jsonb_strip_nulls(jsonb_build_object('upto_kobo', up, 'flat_kobo', case when t ? 'flat_kobo' then (t ->> 'flat_kobo')::bigint end,
                                                                           'bps', case when t ? 'bps' then (t ->> 'bps')::int end)) || case when up is null then '{"upto_kobo": null}'::jsonb else '{}'::jsonb end);
    if up is not null then prev := up; end if;
  end loop;
  if n > 0 and (v_out -> (n - 1) ->> 'upto_kobo') is not null then raise exception 'The last tier must have no upper limit.'; end if;
  select jsonb_build_object('min_kobo', buyer_fee_min_kobo, 'bps', buyer_fee_bps, 'tiers', buyer_fee_tiers) into old from platform_settings where id = 1 for update;
  update platform_settings set buyer_fee_min_kobo = p_min_kobo, buyer_fee_bps = p_bps, buyer_fee_tiers = v_out, updated_at = now() where id = 1;
  perform _audit('SERVICE_FEE_CHANGED', 'platform_settings', '1', old, jsonb_build_object('min_kobo', p_min_kobo, 'bps', p_bps, 'tiers', v_out), '');
  return jsonb_build_object('min_kobo', p_min_kobo, 'bps', p_bps, 'tiers', v_out);
end $$;
revoke all on function public.admin_buyer_fee() from public, anon;
revoke all on function public.admin_save_buyer_fee(bigint, int, jsonb) from public, anon;
grant execute on function public.admin_buyer_fee() to authenticated;
grant execute on function public.admin_save_buyer_fee(bigint, int, jsonb) to authenticated;

-- ---- listings: shared renewal date ---------------------------------
alter table public.listings add column if not exists renewal_date date;
alter table public.listings add column if not exists is_public boolean not null default true;

create or replace function public._cycle_next(p_date date, p_days int) returns date
language sql immutable set search_path = public as $$
  select case when p_days between 28 and 31 then (p_date + interval '1 month')::date else p_date + greatest(p_days, 1) end $$;
create or replace function public._cycle_prev(p_date date, p_days int) returns date
language sql immutable set search_path = public as $$
  select case when p_days between 28 and 31 then (p_date - interval '1 month')::date else p_date - greatest(p_days, 1) end $$;
create or replace function public._lagos_midnight(p_date date) returns timestamptz
language sql immutable set search_path = public as $$ select (p_date::timestamp) at time zone 'Africa/Lagos' $$;
create or replace function public._cycle_next_ts(p_ts timestamptz, p_days int) returns timestamptz
language sql immutable set search_path = public as $$
  select case when p_days between 28 and 31 then (((p_ts at time zone 'Africa/Lagos') + interval '1 month') at time zone 'Africa/Lagos')
              else p_ts + make_interval(days => greatest(p_days, 1)) end $$;

-- renewal_date (date) and host_paid_until (timestamp) always describe the same moment
create or replace function public._listing_renewal_sync() returns trigger
language plpgsql set search_path = public as $$
begin
  if tg_op = 'INSERT' then
    if new.renewal_date is not null and new.host_paid_until is null then new.host_paid_until := _lagos_midnight(new.renewal_date);
    elsif new.renewal_date is null and new.host_paid_until is not null then new.renewal_date := (new.host_paid_until at time zone 'Africa/Lagos')::date; end if;
  else
    if new.renewal_date is distinct from old.renewal_date and new.renewal_date is not null then
      new.host_paid_until := _lagos_midnight(new.renewal_date);
    elsif new.host_paid_until is distinct from old.host_paid_until and new.host_paid_until is not null then
      new.renewal_date := (new.host_paid_until at time zone 'Africa/Lagos')::date;
    end if;
  end if;
  return new;
end $$;
drop trigger if exists listing_renewal_sync on public.listings;
create trigger listing_renewal_sync before insert or update of renewal_date, host_paid_until on public.listings
  for each row execute function public._listing_renewal_sync();

-- existing listings already have a shared cycle end (host_paid_until): expose it as the renewal date
alter table public.listings disable trigger listing_renewal_sync;
update public.listings set renewal_date = (host_paid_until at time zone 'Africa/Lagos')::date where renewal_date is null and host_paid_until is not null;
alter table public.listings enable trigger listing_renewal_sync;
create index if not exists listings_renewal_date_idx on public.listings (renewal_date) where status in ('LIVE','PAUSED');

-- ---- memberships / payments: audit columns ---------------------------
alter table public.memberships add column if not exists prorated boolean not null default false;
alter table public.memberships add column if not exists days_charged int;
alter table public.memberships add column if not exists agreement_version text;
alter table public.memberships add column if not exists agreement_accepted_at timestamptz;
alter table public.payments add column if not exists provider text;
alter table public.payments add column if not exists prorated boolean not null default false;
alter table public.payments add column if not exists include_next boolean not null default false;
alter table public.payments add column if not exists use_wallet boolean not null default false;
alter table public.payments add column if not exists wallet_applied_kobo bigint not null default 0;
alter table public.payments add column if not exists agreement_version text;
alter table public.payments add column if not exists agreement_at timestamptz;
create unique index if not exists payments_provider_id_uniq on public.payments (provider, provider_id) where provider_id is not null and provider is not null and provider_id <> '';

-- ---- buyer agreement (third-party non-affiliation) -----------------
create or replace function public._buyer_agreement_version() returns text
language sql immutable set search_path = public as $$ select '2026-12-v1'::text $$;
create or replace function public._buyer_agreement_text() returns text
language sql immutable set search_path = public as $$
  select 'I understand that SplitSub is an independent marketplace. It is not affiliated with, endorsed by or sponsored by the service I am joining or its owners. All names and trademarks belong to their owners.'::text $$;

-- ---- the proration engine ---------------------------------------------
-- Pure calculation. Never trusts the browser. All dates are Lagos dates.
--   days_left   = renewal_date - today
--   cycle_days  = length of the cycle that ends on renewal_date (calendar month for monthly plans)
--   this_cycle  = seat price * days_left / cycle_days  (rounded to the kobo, never above one seat price)
--   next_month  = one full seat price (only when asked)
--   fee         = buyer_fee_for(this_cycle + next_month)   (charged once)
create or replace function public._prorate(p_listing uuid, p_include_next boolean default false) returns jsonb
language plpgsql stable security definer set search_path = public as $$
declare l listings; p service_plans; v_seat bigint; v_today date; v_r date; v_prev date; v_cycle int; v_left int;
        v_this bigint; v_next bigint := 0; v_fee bigint; v_label text; v_nextbill date;
begin
  select * into l from listings where id = p_listing;
  if not found then return jsonb_build_object('ok', false, 'reason', 'NOT_FOUND', 'message', 'This plan is not available right now.'); end if;
  select * into p from service_plans where id = l.plan_id;
  v_seat := _seat_price(p.normal_price_kobo, p.max_seats, l.markup_pct);
  v_today := (now() at time zone 'Africa/Lagos')::date;
  v_r := l.renewal_date;
  if v_r is null then
    return jsonb_build_object('ok', false, 'reason', 'NO_DATE', 'message', 'The host has not set a renewal date for this plan yet. Please try again later.');
  end if;
  if v_r <= v_today then
    return jsonb_build_object('ok', false, 'reason', case when v_r = v_today then 'RENEWS_TODAY' else 'PAST' end,
      'renewal_date', v_r, 'message', case when v_r = v_today then 'This plan renews today. Please check back once the host confirms the next cycle.'
                                         else 'This plan''s renewal date has passed. Please check back once the host confirms the next cycle.' end);
  end if;
  v_prev := _cycle_prev(v_r, p.duration_days);
  v_cycle := greatest(v_r - v_prev, 1);
  v_left := least(v_r - v_today, v_cycle);
  v_this := greatest(least(round(v_seat::numeric * v_left / v_cycle)::bigint, v_seat), 100);
  if coalesce(p_include_next, false) then v_next := v_seat; end if;
  v_fee := buyer_fee_for(v_this + v_next);
  v_label := case when p.duration_days between 28 and 31 then 'Monthly' when p.duration_days = 7 then 'Weekly'
                  when p.duration_days between 364 and 366 then 'Yearly' else p.duration_days || ' days' end;
  v_nextbill := case when coalesce(p_include_next, false) then _cycle_next(v_r, p.duration_days) else v_r end;
  return jsonb_build_object('ok', true, 'mode', 'PRORATED',
    'seat_kobo', v_seat, 'renewal_date', v_r, 'days_left', v_left, 'cycle_days', v_cycle,
    'this_cycle_kobo', v_this, 'include_next', coalesce(p_include_next, false), 'next_month_kobo', v_next,
    'fee_kobo', v_fee, 'total_kobo', v_this + v_next + v_fee,
    'billing_cycle', v_label, 'next_billing_date', v_nextbill,
    'agreement_version', _buyer_agreement_version(), 'agreement_text', _buyer_agreement_text());
end $$;
revoke all on function public._prorate(uuid, boolean) from public, anon, authenticated;

-- What the checkout screen shows: the quote plus this buyer's wallet position.
create or replace function public.join_quote(p_listing uuid, p_include_next boolean default false) returns jsonb
language plpgsql stable security definer set search_path = public as $$
declare me profiles; q jsonb; v_wallet bigint; v_total bigint; st platform_settings;
begin
  me := _me();
  q := _prorate(p_listing, p_include_next);
  select * into st from platform_settings where id = 1;
  v_wallet := _balance(me.id, 'WALLET');
  if (q ->> 'ok')::boolean then
    v_total := (q ->> 'total_kobo')::bigint;
    q := q || jsonb_build_object('wallet_kobo', v_wallet, 'shortfall_kobo', greatest(v_total - v_wallet, 0),
                                 'wallet_covers', v_wallet >= v_total, 'card_payments', st.card_payments_enabled,
                                 'manual_funding', st.manual_funding_enabled);
  else
    q := q || jsonb_build_object('wallet_kobo', v_wallet);
  end if;
  return q;
end $$;
revoke all on function public.join_quote(uuid, boolean) from public, anon;
grant execute on function public.join_quote(uuid, boolean) to authenticated;

-- ---- buying a prorated seat ----------------------------------------
create or replace function public._join_prorated(p_user uuid, p_listing uuid, p_contact text, p_payment text, p_include_next boolean, p_agree text) returns uuid
language plpgsql security definer set search_path = public as $$
declare l listings; p service_plans; s services; q jsonb; v_buyer text; v_ref text; v_first uuid; v_id uuid; v_prev uuid;
        v_access text; v_contact text; v_price bigint; v_fee bigint; v_start timestamptz := now(); v_end timestamptz; v_end2 date;
        n int; i int; v_ready boolean; v_days int; v_total_fee bigint;
begin
  perform release_due_escrow();
  perform _join_check(p_user, p_listing, p_contact);          -- locks the listing row: no overselling
  select * into l from listings where id = p_listing;
  if l.host_stopping then raise exception 'This plan is not open right now.'; end if;
  if p_agree is distinct from _buyer_agreement_version() then raise exception 'Please accept the agreement to continue.'; end if;
  if exists (select 1 from memberships where listing_id = p_listing and buyer_id = p_user and status in ('ACTIVE','DISPUTED') and not renewed) then
    raise exception 'You already have a seat in this plan. Renew it from My Subs.';
  end if;
  q := _prorate(p_listing, p_include_next);
  if not (q ->> 'ok')::boolean then raise exception '%', q ->> 'message'; end if;
  select * into p from service_plans where id = l.plan_id;
  select * into s from services where id = p.service_id;
  select username into v_buyer from profiles where id = p_user;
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
                             prorated, days_charged, agreement_version, agreement_accepted_at)
    values (l.id, p.id, p_user, l.host_id, v_price, v_fee, v_price - v_fee, case when i = 1 then v_total_fee else 0 end, v_contact, v_start, v_end,
            v_access, p_payment, case when i = 1 then v_ref else v_ref || '-' || i end,
            greatest(v_end, now() + make_interval(days => escrow_days())), v_prev, v_ref, i, n, false,
            true, case when i = 1 then v_days else null end, _buyer_agreement_version(), now())
    returning id into v_id;
    if i = 1 then v_first := v_id; end if;
    perform _post(p_user, 'WALLET', 'SUBSCRIPTION', -v_price,
      'Seat: ' || s.name || ' · ' || p.name || case when i = 1 then ' · ' || v_days || ' days to renewal' else ' · next month' end,
      v_ref, v_id, l.id, p_payment);
    perform _post(l.host_id, 'PENDING', 'HOST_EARNING_PENDING', v_price - v_fee,
      s.name || ' seat · @' || v_buyer || case when i = 1 then '' else ' · next month' end, v_ref, v_id, l.id, p_payment);
    perform _creator_commission(p_user, v_id, v_price);
    v_prev := v_id;
    v_start := v_end;
  end loop;
  if v_total_fee > 0 then
    perform _post(p_user, 'WALLET', 'PURCHASE_FEE', -v_total_fee, 'Service fee · ' || s.name, v_ref, v_first, l.id, p_payment);
    perform _post(null, 'PLATFORM', 'PLATFORM_FEE', v_total_fee, 'Service fee · ' || s.name, v_ref, v_first, l.id);
  end if;
  select max(ends_at) into v_end from memberships where order_ref = v_ref;
  perform _notify(p_user, 'SUBSCRIPTION_JOINED', 'You joined ' || s.name,
    'Order ' || v_ref || ' · until ' || _lagos_day(v_end) || '. '
    || case when v_ready then 'Your access details are ready in My Subs.'
       else 'Tell the host which email to add. We will let you know when access is sent.' end, v_first::text);
  perform _notify(l.host_id, 'NEW_MEMBER', 'New order for your ' || s.name || ' plan',
    '@' || v_buyer || ' joined (order ' || v_ref || ', paid until ' || _lagos_day(v_end) || ').'
    || case when v_ready then '' else ' Please send access and mark it as sent.' end, v_first::text);
  perform _chat_system(v_first, 'Order ' || v_ref || ' created for ' || s.name || ' · ' || p.name || ' (until ' || _lagos_day(v_end) || '). '
    || 'Use this chat for anything about this order.'
    || case when v_ready then '' else ' Host: please send access to the member and tap "Mark sent".' end);
  perform _referral_check(p_user, v_first, (select sum(amount_kobo) from memberships where order_ref = v_ref)::bigint);
  return v_first;
end $$;
revoke all on function public._join_prorated(uuid, uuid, text, text, boolean, text) from public, anon, authenticated;

create or replace function public.join_prorated_wallet(p_listing uuid, p_contact text default '', p_include_next boolean default false, p_agree text default null) returns jsonb
language plpgsql security definer set search_path = public as $$
declare me profiles; m text; v_id uuid;
begin
  me := _me();
  m := maintenance_on();
  if m is not null then raise exception 'Purchases are paused for maintenance. %', m; end if;
  v_id := _join_prorated(me.id, p_listing, p_contact, null, p_include_next, p_agree);
  return jsonb_build_object('membership_id', v_id);
end $$;
revoke all on function public.join_prorated_wallet(uuid, text, boolean, text) from public, anon;
grant execute on function public.join_prorated_wallet(uuid, text, boolean, text) to authenticated;

-- ---- payment_create: shortfall + prorated + provider -----------------
do $$ begin
  if to_regprocedure('public.payment_create(uuid,text,text,bigint,uuid,text,integer,date)') is not null
     and to_regprocedure('public.payment_create_pre021(uuid,text,text,bigint,uuid,text,integer,date)') is null then
    execute 'alter function public.payment_create(uuid,text,text,bigint,uuid,text,integer,date) rename to payment_create_pre021';
    execute 'revoke all on function public.payment_create_pre021(uuid,text,text,bigint,uuid,text,integer,date) from public, anon, authenticated, service_role';
  end if;
end $$;

create or replace function public.payment_create(p_user uuid, p_reference text, p_purpose text, p_amount_kobo bigint,
  p_listing uuid default null, p_contact text default '', p_months int default 1, p_start date default null,
  p_include_next boolean default false, p_use_wallet boolean default false, p_agree text default null, p_provider text default null) returns jsonb
language plpgsql security definer set search_path = public as $$
declare v_status text; v_email text; v_amount bigint; s platform_settings; l listings; p service_plans; v_months int := 1;
        q jsonb; v_prorated boolean := false; v_wallet bigint := 0; v_applied bigint := 0; v_total bigint;
begin
  select status, email into v_status, v_email from profiles where id = p_user;
  if v_status is null then raise exception 'Account not found.'; end if;
  if v_status <> 'ACTIVE' then raise exception 'Your account is suspended. Please contact support.'; end if;
  select * into s from platform_settings where id = 1;
  if not s.card_payments_enabled then
    raise exception 'Card payments are switched off right now.%',
      case when s.manual_funding_enabled then ' Please add money by bank transfer instead.' else ' Please contact support.' end;
  end if;
  if p_purpose = 'TOPUP' then
    if p_amount_kobo is null or p_amount_kobo < s.min_topup_kobo or p_amount_kobo > s.max_topup_kobo then
      raise exception 'Enter an amount between % and %.', _naira(s.min_topup_kobo), _naira(s.max_topup_kobo);
    end if;
    v_amount := p_amount_kobo;
  elsif p_purpose = 'SEAT' then
    v_amount := _join_check(p_user, p_listing, p_contact);
    select * into l from listings where id = p_listing;
    if l.host_stopping then raise exception 'This plan is not open right now.'; end if;
    select * into p from service_plans where id = l.plan_id;
    if l.renewal_date is not null and p_agree is not null then
      -- shared-renewal checkout (sent by the updated app): the server decides every kobo; older callers without p_agree keep the legacy full-month price
      if p_agree is distinct from _buyer_agreement_version() then raise exception 'Please accept the agreement to continue.'; end if;
      q := _prorate(p_listing, p_include_next);
      if not (q ->> 'ok')::boolean then raise exception '%', q ->> 'message'; end if;
      v_prorated := true;
      v_total := (q ->> 'total_kobo')::bigint;
      if coalesce(p_use_wallet, false) then
        v_wallet := _balance(p_user, 'WALLET');
        v_applied := least(greatest(v_wallet, 0), v_total);
      end if;
      v_amount := greatest(v_total - v_applied, 10000);           -- the provider needs at least N100; any extra stays in the wallet
    else
      v_months := _plan_months(p, p_months);
      perform _start_on(p_start);
      v_amount := v_amount * v_months + buyer_fee_for(v_amount * v_months);
    end if;
  else
    raise exception 'Unknown payment type.';
  end if;
  insert into payments (reference, user_id, purpose, listing_id, contact, amount_kobo, months, start_date,
                        provider, prorated, include_next, use_wallet, wallet_applied_kobo, agreement_version, agreement_at)
  values (p_reference, p_user, p_purpose, case when p_purpose = 'SEAT' then p_listing end, trim(coalesce(p_contact, '')), v_amount,
          v_months, case when p_purpose = 'SEAT' and not v_prorated then p_start end,
          upper(nullif(trim(coalesce(p_provider, '')), '')), v_prorated, coalesce(p_include_next, false) and v_prorated,
          coalesce(p_use_wallet, false) and v_prorated, v_applied,
          case when v_prorated then p_agree end, case when v_prorated then now() end);
  return jsonb_build_object('reference', p_reference, 'amount_kobo', v_amount, 'email', v_email,
                            'wallet_applied_kobo', v_applied, 'order_total_kobo', coalesce(v_total, v_amount));
end $$;
revoke all on function public.payment_create(uuid, text, text, bigint, uuid, text, int, date, boolean, boolean, text, text) from public, anon, authenticated;
grant execute on function public.payment_create(uuid, text, text, bigint, uuid, text, int, date, boolean, boolean, text, text) to service_role;

-- ---- payment_complete: idempotent, amount-checked, audited -----------
create or replace function public.payment_complete(p_reference text, p_paid_kobo bigint, p_currency text, p_provider_id text, p_channel text)
returns jsonb language plpgsql security definer set search_path = public as $$
declare x payments; v_ref text; v_joined boolean := false; v_mid uuid; v_msg text := ''; v_start date; v_short boolean := false;
begin
  select * into x from payments where reference = p_reference for update;
  if not found then return jsonb_build_object('result', 'UNKNOWN'); end if;
  if x.status = 'SUCCESS' then
    return jsonb_build_object('result', 'ALREADY', 'purpose', x.purpose, 'amount_kobo', x.paid_kobo, 'membership_id', x.membership_id,
                              'joined', x.membership_id is not null);
  end if;
  if coalesce(p_currency, '') <> 'NGN' or p_paid_kobo is null or p_paid_kobo <= 0 then
    update payments set status = 'FAILED', note = 'Invalid currency or amount from the payment provider', verified_at = now() where reference = x.reference;
    return jsonb_build_object('result', 'FAILED');
  end if;
  -- the same provider transaction can never pay two references
  if nullif(p_provider_id, '') is not null and exists (select 1 from payments where provider_id = p_provider_id and reference <> x.reference
                                                      and status = 'SUCCESS' and coalesce(provider, '') = coalesce(x.provider, '')) then
    update payments set status = 'FAILED', note = 'Provider transaction already used', verified_at = now() where reference = x.reference;
    return jsonb_build_object('result', 'FAILED');
  end if;
  v_short := p_paid_kobo < x.amount_kobo;
  v_ref := _ref('PAY');
  update payments set status = 'SUCCESS', paid_kobo = p_paid_kobo, provider_id = p_provider_id, channel = p_channel, verified_at = now(),
    note = case when p_paid_kobo <> x.amount_kobo then 'Paid amount differs from expected' else '' end
  where reference = x.reference;
  perform _post(x.user_id, 'WALLET', 'TOP_UP', p_paid_kobo, 'Added money · Online payment', v_ref, null, x.listing_id, x.reference);
  perform _audit_system('PAYMENT_VERIFIED', 'payment', x.reference, null,
    jsonb_build_object('paid_kobo', p_paid_kobo, 'expected_kobo', x.amount_kobo, 'provider', x.provider, 'provider_id', p_provider_id, 'purpose', x.purpose), '');
  perform _notify(x.user_id, 'PAYMENT_SUCCESS', 'Payment successful', _naira(p_paid_kobo) || ' was added to your wallet.');
  if x.purpose = 'SEAT' then
    if v_short then
      v_msg := 'The amount received was less than the price, so the seat was not reserved.';
      perform _notify(x.user_id, 'PAYMENT_SUCCESS', 'We could not reserve your seat', v_msg || ' Your ' || _naira(p_paid_kobo) || ' is safe in your wallet.');
    else
      begin
        if x.prorated then
          v_mid := _join_prorated(x.user_id, x.listing_id, x.contact, x.reference, x.include_next, x.agreement_version);
        else
          v_start := case when x.start_date is null or x.start_date < (now() at time zone 'Africa/Lagos')::date then null else x.start_date end;
          v_mid := _join2(x.user_id, x.listing_id, x.contact, x.reference, coalesce(x.months, 1), v_start);
        end if;
        v_joined := true;
        update payments set membership_id = v_mid where reference = x.reference;
      exception when others then
        v_msg := sqlerrm;
        perform _notify(x.user_id, 'PAYMENT_SUCCESS', 'We could not reserve your seat',
          v_msg || ' Your ' || _naira(p_paid_kobo) || ' is safe in your wallet.');
      end;
    end if;
  end if;
  return jsonb_build_object('result', 'CREDITED', 'purpose', x.purpose, 'amount_kobo', p_paid_kobo, 'joined', v_joined,
                            'membership_id', v_mid, 'message', v_msg);
end $$;

-- seat orders on listings without a renewal date: fee now follows the admin fee settings
CREATE OR REPLACE FUNCTION public._join2(p_user uuid, p_listing uuid, p_contact text, p_payment text, p_months integer, p_start date)
 RETURNS uuid
 LANGUAGE plpgsql
 SECURITY DEFINER
 SET search_path TO 'public'
AS $function$
declare l listings; p service_plans; s services; v_buyer text; v_months int; v_start timestamptz; v_id uuid; v_ref text; v_ready boolean; v_end timestamptz;
begin
  perform release_due_escrow();
  perform _join_check(p_user, p_listing, p_contact);
  select * into l from listings where id = p_listing;
  if l.host_stopping then raise exception 'This plan is not open right now.'; end if;
  if exists (select 1 from memberships where listing_id = p_listing and buyer_id = p_user and status in ('ACTIVE','DISPUTED') and not renewed) then
    raise exception 'You already have a seat in this plan. Renew it from My Subs.';
  end if;
  select * into p from service_plans where id = l.plan_id;
  select * into s from services where id = p.service_id;
  select username into v_buyer from profiles where id = p_user;
  v_months := _plan_months(p, p_months);
  v_start := _start_on(p_start);
  v_id := _buy_periods(p_user, p_listing, v_months, v_start, p_contact, p_payment, null, buyer_fee_for(_seat_price(p.normal_price_kobo, p.max_seats, l.markup_pct) * v_months));
  select txn_ref into v_ref from memberships where id = v_id;
  select max(ends_at) into v_end from memberships where order_ref = v_ref;
  v_ready := p.access_type = 'LOGIN';
  perform _notify(p_user, 'SUBSCRIPTION_JOINED', 'You joined ' || s.name,
    'Order ' || v_ref || ' · ' || _period_word(v_months) || ', ' || _lagos_day(v_start) || ' to ' || _lagos_day(v_end) || '. '
    || case when v_ready then 'Your access details are ready in My Subs.'
       else 'The host will send your access to ' || trim(p_contact) || '. We will let you know when it is sent.' end, v_id::text);
  perform _notify(l.host_id, 'NEW_MEMBER', 'New order for your ' || s.name || ' plan',
    '@' || v_buyer || ' paid for ' || _period_word(v_months) || ' (order ' || v_ref || ', starts ' || _lagos_day(v_start) || ').'
    || case when v_ready then '' else ' Please send access to ' || trim(p_contact) || ' and mark it as sent.' end, v_id::text);
  perform _chat_system(v_id, 'Order ' || v_ref || ' created for ' || s.name || ' · ' || p.name || ' · ' || _period_word(v_months)
    || ' (' || _lagos_day(v_start) || ' to ' || _lagos_day(v_end) || '). Use this chat for anything about this order.'
    || case when v_months > 1 then ' The host is paid one month at a time.' else '' end
    || case when v_ready then '' else ' Host: please send access to the member and tap "Mark sent".' end);
  perform _referral_check(p_user, v_id, _seat_price(p.normal_price_kobo, p.max_seats, l.markup_pct) * v_months);
  return v_id;
end $function$;

CREATE OR REPLACE FUNCTION public._renew(p_id uuid, p_months integer, p_auto boolean)
 RETURNS uuid
 LANGUAGE plpgsql
 SECURITY DEFINER
 SET search_path TO 'public'
AS $function$
declare m memberships; l listings; p service_plans; s services; st platform_settings; v_first uuid; v_start timestamptz; v_months int;
        v_buyer text; v_host_status text; v_ref text; v_end timestamptz;
begin
  select * into st from platform_settings where id = 1;
  select * into m from memberships where id = p_id for update;
  if not found then raise exception 'Subscription not found.'; end if;
  if m.renewed then raise exception 'You already renewed this subscription.'; end if;
  if m.status <> 'ACTIVE' then raise exception 'Only active subscriptions can be renewed.'; end if;
  if m.ends_at <= now() and not (m.auto_renew and m.ends_at > now() - make_interval(hours => st.auto_renew_grace_hours)) then
    raise exception 'This subscription has ended. Join the plan again from Explore.';
  end if;
  select * into l from listings where id = m.listing_id for update;
  if l.status <> 'LIVE' or l.host_stopping then raise exception 'The host has paused this plan, so it cannot be renewed right now.'; end if;
  if not p_auto and m.ends_at > now() + make_interval(days => st.renewal_window_days) then
    raise exception 'You can renew in the last % days of your subscription.', st.renewal_window_days;
  end if;
  select * into p from service_plans where id = l.plan_id;
  select * into s from services where id = p.service_id;
  select status into v_host_status from profiles where id = l.host_id;
  if not p.active or not s.active or v_host_status <> 'ACTIVE' then raise exception 'This service is not available right now.'; end if;
  if p_auto then
    v_months := case when m.periods = any (p.allowed_months) then m.periods else (select min(x) from unnest(p.allowed_months) x) end;
  else
    v_months := _plan_months(p, p_months);
  end if;
  v_start := greatest(m.ends_at, now());
  v_first := _buy_periods(m.buyer_id, l.id, v_months, v_start, m.contact, null, m.id, buyer_fee_for(_seat_price(p.normal_price_kobo, p.max_seats, l.markup_pct) * v_months));
  select txn_ref into v_ref from memberships where id = v_first;
  select max(ends_at) into v_end from memberships where order_ref = v_ref;
  update memberships set renew_choice = null, auto_renew_note_at = null where id = m.id;
  select username into v_buyer from profiles where id = m.buyer_id;
  perform _notify(m.buyer_id, 'SUBSCRIPTION_RENEWED', s.name || case when p_auto then ' renewed automatically' else ' renewed' end,
    'Order ' || v_ref || ' · ' || _period_word(v_months) || ', ' || _lagos_day(v_start) || ' to ' || _lagos_day(v_end) || '.'
    || case when p_auto then ' Paid from your wallet.' else '' end, v_first::text);
  perform _notify(l.host_id, 'NEW_MEMBER', '@' || v_buyer || ' renewed their ' || s.name || ' seat',
    'Order ' || v_ref || ' · ' || _period_word(v_months) || ' until ' || _lagos_day(v_end) || '.', v_first::text);
  perform _chat_system(v_first, 'Renewal order ' || v_ref || ' created' || case when p_auto then ' automatically from the wallet' else '' end
    || ' · ' || _period_word(v_months) || ' (' || _lagos_day(v_start) || ' to ' || _lagos_day(v_end) || ').');
  return v_first;
end $function$;

CREATE OR REPLACE FUNCTION public.process_renewals()
 RETURNS jsonb
 LANGUAGE plpgsql
 SECURITY DEFINER
 SET search_path TO 'public'
AS $function$
declare st platform_settings; r record; n_ask int := 0; n_pause int := 0; n_auto int := 0; n_fail int := 0; v_need bigint; v_msg text;
begin
  select * into st from platform_settings where id = 1;
  for r in select l.id, l.host_id, l.host_paid_until, s.name svc, p.name plan from listings l
           join service_plans p on p.id = l.plan_id join services s on s.id = p.service_id
           where l.status in ('LIVE','PAUSED') and not l.host_stopping and l.host_paid_until is not null and l.host_renew_asked_at is null
             and l.host_paid_until <= now() + make_interval(days => st.host_reminder_days)
           for update of l skip locked
  loop
    update listings set host_renew_asked_at = now() where id = r.id;
    perform _notify(r.host_id, 'HOST_RENEW_ASK', 'Will you renew your ' || r.svc || ' plan?',
      'Your ' || r.svc || ' · ' || r.plan || ' listing is confirmed until ' || _lagos_day(r.host_paid_until)
      || '. Open My Subs, then Shared by me, and tap "I will renew" or "I won''t renew".', r.id::text);
    n_ask := n_ask + 1;
  end loop;
  for r in select l.id, l.host_id, s.name svc from listings l join service_plans p on p.id = l.plan_id join services s on s.id = p.service_id
           where l.status = 'LIVE' and not l.host_stopping and l.host_paid_until < now() for update of l skip locked
  loop
    update listings set status = 'PAUSED', renew_paused = true, updated_at = now() where id = r.id;
    perform _notify(r.host_id, 'HOST_RENEW_ASK', 'Your ' || r.svc || ' listing is paused',
      'You did not confirm that your plan continues, so new members cannot join. Tap "I will renew" in My Subs to open it again.', r.id::text);
    n_pause := n_pause + 1;
  end loop;
  for r in select m.id, m.buyer_id, m.listing_id, m.auto_renew_note_at, m.ends_at, s.name svc,
                  _seat_price(p.normal_price_kobo, p.max_seats, l.markup_pct)
                    * (case when m.periods = any (p.allowed_months) then m.periods else (select min(x) from unnest(p.allowed_months) x) end) price
           from memberships m join listings l on l.id = m.listing_id join service_plans p on p.id = l.plan_id join services s on s.id = p.service_id
           where m.status = 'ACTIVE' and not m.renewed and m.auto_renew and coalesce(m.renew_choice, '') <> 'NO'
             and m.ends_at <= now() + interval '2 days' and m.ends_at > now() - make_interval(hours => st.auto_renew_grace_hours)
           order by m.ends_at
  loop
    begin
      perform _renew(r.id, null, true);
      n_auto := n_auto + 1;
    exception when others then
      v_msg := sqlerrm;
      if v_msg like 'You already renewed%' then continue; end if;
      n_fail := n_fail + 1;
      if r.auto_renew_note_at is null or r.auto_renew_note_at < now() - interval '20 hours' then
        update memberships set auto_renew_note_at = now() where id = r.id;
        v_need := r.price + buyer_fee_for(r.price) - _balance(r.buyer_id, 'WALLET');
        perform _notify(r.buyer_id, 'AUTO_RENEW_FAILED', 'We could not renew your ' || r.svc || ' seat yet',
          case when v_msg like 'Not enough money%' and v_need > 0
               then 'Add ' || _naira(v_need) || ' to your wallet before ' || _lagos_day(r.ends_at + make_interval(hours => st.auto_renew_grace_hours))
                    || ' and we will renew it automatically. After that the seat opens for someone else.'
               else v_msg || ' Your seat ends on ' || _lagos_day(r.ends_at) || '.' end, r.id::text);
      end if;
    end;
  end loop;
  return jsonb_build_object('asked_hosts', n_ask, 'paused', n_pause, 'auto_renewed', n_auto, 'auto_failed', n_fail);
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
    'host_id', l.host_id, 'host_username', h.username, 'host_name', split_part(h.full_name, ' ', 1),
    'host_verified', h.verified_host, 'note', l.note, 'renewal_date', l.renewal_date,
    'members_total', (select count(*) from memberships m where m.listing_id = l.id),
    'created_at', l.created_at)
  from listings l join service_plans p on p.id = l.plan_id join services s on s.id = p.service_id join profiles h on h.id = l.host_id
  where l.id = p_id;
$function$;

-- the shared renewal date moves forward by one calendar month (clamped to short months)
CREATE OR REPLACE FUNCTION public.host_renew_answer(p_listing uuid, p_yes boolean)
 RETURNS jsonb
 LANGUAGE plpgsql
 SECURITY DEFINER
 SET search_path TO 'public'
AS $function$
declare me profiles; l listings; p service_plans; s services; r record; v_refunded bigint := 0; v_n int := 0; v_until timestamptz;
        v_buyers uuid[]; v_b uuid; v_last timestamptz;
begin
  me := _me();
  select * into l from listings where id = p_listing and host_id = me.id for update;
  if not found then raise exception using errcode = '42501', message = 'You can only manage your own listings.'; end if;
  if l.status not in ('LIVE','PAUSED') then raise exception 'Only live or paused listings can be renewed.'; end if;
  select * into p from service_plans where id = l.plan_id;
  select * into s from services where id = p.service_id;
  if coalesce(p_yes, false) then
    v_until := _cycle_next_ts(greatest(coalesce(l.host_paid_until, now()), now()), p.duration_days);
    update listings set host_paid_until = v_until, host_renew_asked_at = null, host_stopping = false,
      renew_paused = false, status = case when l.renew_paused or l.host_stopping then 'LIVE' else status end, updated_at = now()
    where id = l.id;
    return jsonb_build_object('renewed', true, 'until', v_until);
  end if;
  v_until := greatest(coalesce(l.host_paid_until, now()), now());
  update listings set host_stopping = true, renew_paused = true, host_renew_asked_at = coalesce(host_renew_asked_at, now()),
    status = case when status = 'LIVE' then 'PAUSED' else status end, updated_at = now()
  where id = l.id;
  update memberships set auto_renew = false where listing_id = l.id and status = 'ACTIVE' and ends_at > now();
  v_buyers := array(select distinct buyer_id from memberships where listing_id = l.id and status in ('ACTIVE','DISPUTED') and ends_at > now());
  for r in select * from memberships where listing_id = l.id and status = 'ACTIVE' and escrow = 'HELD' and starts_at >= v_until order by starts_at desc loop
    perform _refund(r.id, null, 'the host is not renewing this plan');
    v_refunded := v_refunded + r.amount_kobo; v_n := v_n + 1;
  end loop;
  foreach v_b in array v_buyers loop
    select max(ends_at) into v_last from memberships where listing_id = l.id and buyer_id = v_b and status in ('ACTIVE','DISPUTED') and ends_at > now();
    perform _notify(v_b, 'HOST_NOT_RENEWING', 'Your ' || s.name || ' host is not renewing',
      case when v_last is not null then 'Your seat stays active until ' || _lagos_day(v_last) || '. ' else '' end
      || 'Any months that had not started were refunded to your wallet. You can find a new seat on Explore.', l.id::text);
  end loop;
  perform _notify_admins('ADMIN_ALERT', 'Host not renewing: ' || s.name, '@' || me.username || ' will not renew ' || s.name || ' · ' || p.name
    || '. ' || v_n || ' future month(s) refunded (' || _naira(v_refunded) || ').', l.id::text);
  return jsonb_build_object('renewed', false, 'refunded_kobo', v_refunded, 'refunded_months', v_n);
end $function$;
