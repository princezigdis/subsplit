-- Admin can delete any listing, and change a listing's renewal date.
alter table public.listings add column if not exists removed_at timestamptz;

create or replace function public.admin_remove_listing(p_id uuid) returns jsonb
language plpgsql security definer set search_path to 'public' as $$
declare l listings; v_history boolean; v_members int;
begin
  perform _need_admin();
  select * into l from listings where id = p_id for update;
  if not found then raise exception 'Listing not found.'; end if;
  v_history := exists (select 1 from memberships where listing_id = p_id)
    or exists (select 1 from payments where listing_id = p_id)
    or exists (select 1 from disputes where listing_id = p_id)
    or exists (select 1 from seat_moves where from_listing = p_id or to_listing = p_id)
    or exists (select 1 from access_requests where listing_id = p_id)
    or exists (select 1 from wallet_transactions where listing_id = p_id);
  select count(distinct buyer_id) into v_members from memberships
    where listing_id = p_id and status in ('ACTIVE','DISPUTED') and ends_at > now();
  perform _audit('DELETE_LISTING', 'listing', p_id::text, to_jsonb(l) - 'agreement_text', jsonb_build_object('kept_history', v_history), '');
  if not v_history then
    delete from listings where id = p_id;
  else
    -- money records stay; the listing leaves the market and the lists, and members keep their seat until it ends
    update listings set status = 'EXPIRED', removed_at = now(), updated_at = now() where id = p_id;
    update memberships set auto_renew = false where listing_id = p_id and status = 'ACTIVE' and ends_at > now();
  end if;
  return jsonb_build_object('erased', not v_history, 'members', v_members);
end $$;

create or replace function public.admin_set_renewal_date(p_id uuid, p_date date) returns jsonb
language plpgsql security definer set search_path to 'public' as $$
declare l listings; v_days int; v_today date := (now() at time zone 'Africa/Lagos')::date;
begin
  perform _need_admin();
  select * into l from listings where id = p_id and removed_at is null for update;
  if not found then raise exception 'Listing not found.'; end if;
  select duration_days into v_days from service_plans where id = l.plan_id;
  if p_date is null or p_date <= v_today or p_date > _cycle_next(v_today, v_days) then
    raise exception 'Choose a date after today and within one billing cycle.';
  end if;
  update listings set renewal_date = p_date, host_renew_asked_at = null, updated_at = now() where id = p_id;
  perform _audit('SET_RENEWAL_DATE', 'listing', p_id::text, jsonb_build_object('renewal_date', l.renewal_date), jsonb_build_object('renewal_date', p_date), '');
  return jsonb_build_object('renewal_date', p_date);
end $$;

revoke all on function public.admin_remove_listing(uuid), public.admin_set_renewal_date(uuid, date) from public, anon;
grant execute on function public.admin_remove_listing(uuid), public.admin_set_renewal_date(uuid, date) to authenticated;

-- hide removed listings from the lists (a host still sees one while it has members to look after)
do $$
declare r record; d text;
begin
  for r in select * from (values
    ('admin_listings(text)', $q$where p_status is null or p_status = '' or l.status = p_status$q$,
       $q$where l.removed_at is null and (p_status is null or p_status = '' or l.status = p_status)$q$),
    ('my_listings()', $q$where l.host_id = me.id)$q$,
       $q$where l.host_id = me.id and (l.removed_at is null or exists (select 1 from memberships x where x.listing_id = l.id and x.status in ('ACTIVE','DISPUTED') and x.ends_at > now())))$q$),
    ('admin_hosts(text)', $q$where exists (select 1 from listings l where l.host_id = p.id)$q$,
       $q$where exists (select 1 from listings l where l.host_id = p.id and l.removed_at is null)$q$),
    ('admin_hosts(text)', $q$from listings l where l.host_id = p.id) as plans$q$, $q$from listings l where l.host_id = p.id and l.removed_at is null) as plans$q$),
    ('admin_host_plans(uuid)', $q$where l.host_id = p_id)$q$, $q$where l.host_id = p_id and l.removed_at is null)$q$)
  ) as t(f, a, b)
  loop
    d := pg_get_functiondef(('public.' || r.f)::regprocedure);
    if (length(d) - length(replace(d, r.a, ''))) / length(r.a) <> 1 then raise exception 'unexpected text in %', r.f; end if;
    execute replace(d, r.a, r.b);
  end loop;
end $$;

create or replace function public._listing_removed_guard() returns trigger
language plpgsql set search_path to 'public' as $$
begin
  if new.removed_at is not null and new.status <> 'EXPIRED' then
    raise exception 'This listing was deleted and cannot be opened again.';
  end if;
  return new;
end $$;
drop trigger if exists listing_removed_guard on public.listings;
create trigger listing_removed_guard before update of status on public.listings
  for each row execute function public._listing_removed_guard();
