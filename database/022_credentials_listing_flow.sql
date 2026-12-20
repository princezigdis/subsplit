-- =====================================================================
-- 022  CREDENTIALS + HOST LISTING FLOW
--  * Shared-account logins are encrypted at rest (pgcrypto, AES-256 with integrity
--    check) with a key that lives in Supabase Vault and never leaves the database.
--  * Listings get a visibility switch (is_public) and a validated renewal date.
--  * Additive and idempotent. No table or column is dropped.
-- =====================================================================
create extension if not exists pgcrypto;

-- ---- key management ---------------------------------------------------
-- Production: the key is a Supabase Vault secret created here (random, 256 bit). Nobody sees it.
-- Fallback (local test databases without Vault): a row in internal_secrets (RLS on, no policies).
do $$ begin
  if to_regclass('vault.decrypted_secrets') is not null then
    if not exists (select 1 from vault.decrypted_secrets where name = 'subsplit_credential_key') then
      perform vault.create_secret(encode(gen_random_bytes(32), 'hex'), 'subsplit_credential_key', 'Encrypts shared-account logins at rest (SplitSub)');
    end if;
  else
    insert into public.internal_secrets (name, value) values ('credential_key', encode(gen_random_bytes(32), 'hex')) on conflict (name) do nothing;
  end if;
end $$;

create or replace function public._cred_key() returns text
language plpgsql security definer set search_path = public, extensions as $$
declare k text;
begin
  if to_regclass('vault.decrypted_secrets') is not null then
    execute $q$select decrypted_secret from vault.decrypted_secrets where name = 'subsplit_credential_key'$q$ into k;
  else
    select value into k from public.internal_secrets where name = 'credential_key';
  end if;
  if k is null then raise exception 'The credential key is not set up.'; end if;
  return k;
end $$;
revoke all on function public._cred_key() from public, anon, authenticated, service_role;

alter table public.listing_access add column if not exists details_enc bytea;
alter table public.listing_access add column if not exists encrypted_at timestamptz;
alter table public.listing_access add column if not exists key_version int not null default 1;

-- every write that carries plaintext is encrypted before it is stored
create or replace function public._listing_access_encrypt() returns trigger
language plpgsql security definer set search_path = public, extensions as $$
begin
  if coalesce(new.details, '') <> '' then
    new.details_enc := pgp_sym_encrypt(new.details, _cred_key(), 'cipher-algo=aes256, compress-algo=0');
    new.details := '';
    new.encrypted_at := now();
    -- audit that a login changed (never the login itself)
    perform _audit_system('CREDENTIAL_CHANGED', 'listing', new.listing_id::text, null,
      jsonb_build_object('by', auth.uid()), '');
  end if;
  return new;
end $$;
drop trigger if exists listing_access_encrypt on public.listing_access;
create trigger listing_access_encrypt before insert or update on public.listing_access
  for each row execute function public._listing_access_encrypt();

-- the only way to read a login back (internal; callers do their own permission check)
create or replace function public._access_plain(p_listing uuid) returns text
language sql stable security definer set search_path = public, extensions as $$
  select case when a.details_enc is not null then pgp_sym_decrypt(a.details_enc, _cred_key()) else coalesce(a.details, '') end
  from listing_access a where a.listing_id = p_listing $$;
revoke all on function public._access_plain(uuid) from public, anon, authenticated, service_role;

-- encrypt every login that is still plaintext (existing rows)
update public.listing_access set details = details where coalesce(details, '') <> '';

-- ---- key rotation (admin only, audited, all-or-nothing) ---------------
create or replace function public.admin_rotate_credential_key(p_confirm text) returns jsonb
language plpgsql security definer set search_path = public, extensions as $$
declare r record; v_old text; v_new text := encode(gen_random_bytes(32), 'hex'); v_n int := 0; v_plain text;
begin
  perform _need_admin();
  if p_confirm is distinct from 'ROTATE' then raise exception 'Type ROTATE to confirm.'; end if;
  v_old := _cred_key();
  alter table public.listing_access disable trigger listing_access_encrypt;
  for r in select listing_id, details_enc from public.listing_access where details_enc is not null for update loop
    v_plain := pgp_sym_decrypt(r.details_enc, v_old);
    update public.listing_access set details_enc = pgp_sym_encrypt(v_plain, v_new, 'cipher-algo=aes256, compress-algo=0'),
      key_version = key_version + 1, encrypted_at = now() where listing_id = r.listing_id;
    v_n := v_n + 1;
  end loop;
  alter table public.listing_access enable trigger listing_access_encrypt;
  if to_regclass('vault.secrets') is not null then
    perform vault.update_secret((select id from vault.secrets where name = 'subsplit_credential_key'), v_new);
  else
    update public.internal_secrets set value = v_new where name = 'credential_key';
  end if;
  perform _audit('CREDENTIAL_KEY_ROTATED', 'listing_access', '*', null, jsonb_build_object('rows', v_n), '');
  return jsonb_build_object('rotated', v_n);
end $$;
revoke all on function public.admin_rotate_credential_key(text) from public, anon;
grant execute on function public.admin_rotate_credential_key(text) to authenticated;

-- ---- listings: visibility ----------------------------------------------
-- (renewal_date and is_public columns were added in 021)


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
    'customer_instructions', p.customer_instructions, 'access_status', m.access_status, 'contact', m.contact);
end $function$;


CREATE OR REPLACE FUNCTION public.my_listings()
 RETURNS jsonb
 LANGUAGE plpgsql
 SECURITY DEFINER
 SET search_path TO 'public'
AS $function$
declare me profiles; st platform_settings;
begin
  me := _me();
  select * into st from platform_settings where id = 1;
  return coalesce((select jsonb_agg(jsonb_build_object(
      'id', l.id, 'status', l.status, 'service', s.name, 'plan', p.name, 'plan_id', p.id, 'logo_color', s.logo_color, 'logo_url', s.logo_url,
      'access_type', p.access_type, 'duration_days', p.duration_days, 'normal_kobo', p.normal_price_kobo, 'max_seats', p.max_seats,
      'min_markup_pct', p.min_markup_pct, 'max_markup_pct', p.max_markup_pct, 'markup_pct', l.markup_pct, 'seats_offered', l.seats_offered,
      'seats_occupied', _occupied(l.id),
      'seat_kobo', _seat_price(p.normal_price_kobo, p.max_seats, l.markup_pct),
      'fee_kobo', _fee(_seat_price(p.normal_price_kobo, p.max_seats, l.markup_pct)),
      'host_kobo', _seat_price(p.normal_price_kobo, p.max_seats, l.markup_pct) - _fee(_seat_price(p.normal_price_kobo, p.max_seats, l.markup_pct)),
      'host_proof_required', p.host_proof_required, 'host_instructions', p.host_instructions,
      'note', l.note, 'renewal_date', l.renewal_date, 'is_public', l.is_public, 'access_details', _access_plain(l.id), 'proof_uploaded', l.proof_path <> '', 'proof_note', l.proof_note,
      'proof_status', l.proof_status,
      'proof_reason', coalesce((select h.reason from host_proofs h where h.listing_id = l.id order by h.submitted_at desc limit 1), ''),
      'agreement_accepted_at', l.agreement_accepted_at,
      'review_note', l.review_note, 'created_at', l.created_at,
      'host_paid_until', l.host_paid_until, 'host_stopping', l.host_stopping, 'renew_paused', l.renew_paused,
      'ask_renew', (l.status in ('LIVE','PAUSED') and l.host_paid_until is not null
                    and (l.renew_paused or l.host_paid_until <= now() + make_interval(days => st.host_reminder_days))),
      'members', coalesce((select jsonb_agg(jsonb_build_object('id', m.id, 'buyer_username', b.username, 'buyer_name', split_part(b.full_name, ' ', 1),
            'contact', m.contact, 'starts_at', m.starts_at, 'ends_at', m.ends_at, 'status', m.status, 'access_status', m.access_status,
            'host_kobo', m.host_kobo, 'escrow', m.escrow, 'txn_ref', m.txn_ref, 'release_at', m.release_at,
            'order_status', _order_status(m), 'completed_at', m.completed_at, 'period_no', m.period_no, 'periods', m.periods,
            'auto_renew', m.auto_renew, 'renew_choice', m.renew_choice, 'renewed', m.renewed,
            'unread', (select count(*) from order_messages x where x.membership_id = m.id and x.sender_role <> 'SYSTEM'
                       and x.sender_id is distinct from me.id and x.id > coalesce((select r.last_read_id from order_reads r where r.membership_id = m.id and r.user_id = me.id), 0)))
            order by m.starts_at desc)
          from memberships m join profiles b on b.id = m.buyer_id where m.listing_id = l.id), '[]'::jsonb),
      'disputes', coalesce((select jsonb_agg(jsonb_build_object('id', d.id, 'membership_id', d.membership_id, 'status', d.status,
            'reason', d.reason, 'details', d.details, 'host_response', d.host_response, 'resolution', d.resolution,
            'raised_by_role', d.raised_by_role, 'created_at', d.created_at)
            order by d.created_at desc) from disputes d where d.listing_id = l.id), '[]'::jsonb))
    order by l.created_at desc)
  from listings l join service_plans p on p.id = l.plan_id join services s on s.id = p.service_id
  left join listing_access a on a.listing_id = l.id
  where l.host_id = me.id), '[]'::jsonb);
end $function$;


CREATE OR REPLACE FUNCTION public.admin_listing_detail(p_id uuid)
 RETURNS jsonb
 LANGUAGE plpgsql
 SECURITY DEFINER
 SET search_path TO 'public'
AS $function$
declare l listings;
begin
  perform _need_admin();
  select * into l from listings where id = p_id;
  if not found then raise exception 'Listing not found.'; end if;
  perform _audit('CREDENTIAL_VIEWED', 'listing', p_id::text, null, null, '');
  return _listing_obj(p_id) || jsonb_build_object(
    'access_details', _access_plain(p_id),
    'proof_path', l.proof_path, 'proof_note', l.proof_note, 'proof_status', l.proof_status, 'review_note', l.review_note, 'submitted_at', l.submitted_at,
    'agreement_at', l.agreement_accepted_at, 'agreement_text', l.agreement_text,
    'host_paid_until', l.host_paid_until, 'host_stopping', l.host_stopping, 'renew_paused', l.renew_paused,
    'proofs', coalesce((select jsonb_agg(jsonb_build_object('id', h.id, 'file_path', h.file_path, 'status', h.status, 'reason', h.reason,
        'submitted_at', h.submitted_at) order by h.submitted_at desc) from host_proofs h where h.listing_id = p_id), '[]'::jsonb),
    'host_email', (select email from profiles where id = l.host_id), 'host_phone', (select phone from profiles where id = l.host_id),
    'members', coalesce((select jsonb_agg(jsonb_build_object('id', m.id, 'buyer', b.username, 'contact', m.contact, 'status', m.status,
        'escrow', m.escrow, 'amount_kobo', m.amount_kobo, 'starts_at', m.starts_at, 'ends_at', m.ends_at, 'period_no', m.period_no, 'periods', m.periods,
        'auto_renew', m.auto_renew) order by m.starts_at desc)
      from memberships m join profiles b on b.id = m.buyer_id where m.listing_id = p_id), '[]'::jsonb));
end $function$;


CREATE OR REPLACE FUNCTION public.host_update_listing(p_listing uuid, p_markup_pct integer, p_seats integer, p_access text, p_note text)
 RETURNS void
 LANGUAGE plpgsql
 SECURITY DEFINER
 SET search_path TO 'public'
AS $function$
declare me profiles; l listings; p service_plans; v_occ int;
begin
  me := _me();
  select * into l from listings where id = p_listing and host_id = me.id for update;
  if not found then raise exception using errcode = '42501', message = 'You can only manage your own listings.'; end if;
  if l.status = 'SUSPENDED' then raise exception 'This listing is suspended. Please contact support.'; end if;
  select * into p from service_plans where id = l.plan_id;
  if p_markup_pct < p.min_markup_pct or p_markup_pct > p.max_markup_pct then
    raise exception using message = format('Markup must be between %s%% and %s%%.', p.min_markup_pct, p.max_markup_pct);
  end if;
  v_occ := _occupied(l.id);
  if p_seats < greatest(v_occ, 1) or p_seats > p.max_seats then
    raise exception 'Seats must be between % and %.', greatest(v_occ, 1), p.max_seats;
  end if;
  if p.access_type = 'LOGIN' and length(trim(coalesce(p_access, ''))) < 5 then raise exception 'Login details cannot be empty.'; end if;
  update listings set markup_pct = p_markup_pct, seats_offered = p_seats, note = left(trim(coalesce(p_note, '')), 300), updated_at = now()
  where id = l.id;
  insert into listing_access (listing_id, details) values (l.id, left(trim(coalesce(p_access, '')), 2000))
  on conflict (listing_id) do update set details = excluded.details, details_enc = excluded.details_enc,
    encrypted_at = excluded.encrypted_at, updated_at = now();
end $function$;


-- listings the host switched to private stay reachable by link but are not shown on Explore
CREATE OR REPLACE FUNCTION public.explore_listings()
 RETURNS jsonb
 LANGUAGE sql
 STABLE SECURITY DEFINER
 SET search_path TO 'public'
AS $function$
  select coalesce(jsonb_agg(_listing_obj(l.id) order by l.created_at desc), '[]'::jsonb)
  from listings l join service_plans p on p.id = l.plan_id join services s on s.id = p.service_id join profiles h on h.id = l.host_id
  where l.status = 'LIVE' and l.is_public and p.active and s.active and h.status = 'ACTIVE';
$function$;


-- ---- the 3-step host flow ---------------------------------------------
-- Creates the draft like host_create_listing, then stores the shared renewal date and visibility.
-- The renewal date must be in the future and no more than one billing cycle away.
create or replace function public.host_create_listing_v2(p_plan uuid, p_markup_pct int, p_seats int, p_access text, p_note text,
  p_renewal_date date, p_public boolean default true, p_agree boolean default false) returns jsonb
language plpgsql security definer set search_path = public as $$
declare me profiles; p service_plans; v_today date := (now() at time zone 'Africa/Lagos')::date; o jsonb; v_id uuid;
begin
  me := _me();
  if not coalesce(p_agree, false) then raise exception 'Please accept the host agreement to continue.'; end if;
  select * into p from service_plans where id = p_plan;
  if not found or not p.active then raise exception 'Pick a service plan.'; end if;
  if p_renewal_date is null then raise exception 'Choose the next renewal date of your subscription.'; end if;
  if p_renewal_date <= v_today then raise exception 'The next renewal date must be after today.'; end if;
  if p_renewal_date > _cycle_next(v_today, p.duration_days) then
    raise exception 'The next renewal date cannot be more than one billing cycle away (by %).', to_char(_cycle_next(v_today, p.duration_days), 'DD Mon YYYY');
  end if;
  o := host_create_listing(p_plan, p_markup_pct, p_seats, p_access, p_note);
  v_id := (o ->> 'listing_id')::uuid;
  update listings set renewal_date = p_renewal_date, is_public = coalesce(p_public, true),
    agreement_accepted_at = now(), agreement_text = _agreement_text() where id = v_id;
  return o || jsonb_build_object('renewal_date', p_renewal_date);
end $$;
revoke all on function public.host_create_listing_v2(uuid, int, int, text, text, date, boolean, boolean) from public, anon;
grant execute on function public.host_create_listing_v2(uuid, int, int, text, text, date, boolean, boolean) to authenticated;

-- Host changes visibility any time; the renewal date only while nobody holds a paid seat
-- (members have already paid up to the current date; it moves forward only when the host renews).
create or replace function public.host_set_listing_options(p_listing uuid, p_renewal_date date default null, p_public boolean default null) returns jsonb
language plpgsql security definer set search_path = public as $$
declare me profiles; l listings; p service_plans; v_today date := (now() at time zone 'Africa/Lagos')::date;
begin
  me := _me();
  select * into l from listings where id = p_listing and host_id = me.id for update;
  if not found then raise exception using errcode = '42501', message = 'You can only manage your own listings.'; end if;
  select * into p from service_plans where id = l.plan_id;
  if p_renewal_date is not null and p_renewal_date is distinct from l.renewal_date then
    if exists (select 1 from memberships where listing_id = l.id and status in ('ACTIVE','DISPUTED') and ends_at > now()) then
      raise exception 'Members have already paid up to the current renewal date. It moves forward when you confirm the next cycle.';
    end if;
    if p_renewal_date <= v_today or p_renewal_date > _cycle_next(v_today, p.duration_days) then
      raise exception 'Choose a renewal date after today and within one billing cycle.';
    end if;
    update listings set renewal_date = p_renewal_date, updated_at = now() where id = l.id;
  end if;
  if p_public is not null then update listings set is_public = p_public, updated_at = now() where id = l.id; end if;
  return jsonb_build_object('renewal_date', (select renewal_date from listings where id = l.id), 'is_public', (select is_public from listings where id = l.id));
end $$;
revoke all on function public.host_set_listing_options(uuid, date, boolean) from public, anon;
grant execute on function public.host_set_listing_options(uuid, date, boolean) to authenticated;

