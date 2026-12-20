-- 029: waitlist for full plans + automatic "seat is open again" (auto-substitute).
-- Seats already reopen by themselves when a member's time ends or an order is refunded (the count is computed).
-- This adds the part that was missing: telling the host and the first people in line, in order, within minutes.
create table if not exists public.waitlist (
  id uuid primary key default gen_random_uuid(),
  user_id uuid not null references public.profiles(id) on delete cascade,
  listing_id uuid not null references public.listings(id) on delete cascade,
  created_at timestamptz not null default now(), notified_at timestamptz,
  unique (user_id, listing_id));
create index if not exists waitlist_listing on public.waitlist (listing_id, created_at);
create table if not exists public.listing_seat_watch (listing_id uuid primary key references public.listings(id) on delete cascade, was_full boolean not null default false);
alter table public.waitlist enable row level security;
alter table public.listing_seat_watch enable row level security;
revoke all on public.waitlist, public.listing_seat_watch from anon, authenticated;

create or replace function public._seats_free(p_listing uuid) returns int
language sql stable security definer set search_path = public as $$
  select greatest(l.seats_offered - _occupied(l.id), 0) from listings l where l.id = p_listing $$;

create or replace function public.waitlist_join(p_listing uuid) returns jsonb
language plpgsql security definer set search_path = public as $$
declare me profiles; l listings; v_pos int;
begin
  me := _me();
  select * into l from listings where id = p_listing;
  if not found or l.status <> 'LIVE' then raise exception 'This plan is not available.'; end if;
  if l.host_id = me.id then raise exception 'This is your own plan.'; end if;
  if exists (select 1 from memberships m where m.listing_id = l.id and m.buyer_id = me.id and m.status = 'ACTIVE' and m.ends_at > now()) then
    raise exception 'You are already in this plan.'; end if;
  if _seats_free(l.id) > 0 then raise exception 'A seat is open right now. You can join it directly.'; end if;
  if (select count(*) from waitlist where user_id = me.id) >= 10 then raise exception 'You can wait on up to 10 plans at a time.'; end if;
  insert into waitlist (user_id, listing_id) values (me.id, l.id) on conflict do nothing;
  select count(*) into v_pos from waitlist w where w.listing_id = l.id and w.created_at <= (select created_at from waitlist where user_id = me.id and listing_id = l.id);
  return jsonb_build_object('on_list', true, 'position', v_pos);
end $$;

create or replace function public.waitlist_leave(p_listing uuid) returns void
language plpgsql security definer set search_path = public as $$
declare me profiles;
begin me := _me(); delete from waitlist where user_id = me.id and listing_id = p_listing; end $$;

create or replace function public.waitlist_status(p_listing uuid) returns jsonb
language plpgsql stable security definer set search_path = public as $$
declare me profiles; w waitlist; v_pos int;
begin
  me := _me();
  select * into w from waitlist where user_id = me.id and listing_id = p_listing;
  if not found then return jsonb_build_object('on_list', false, 'waiting', (select count(*) from waitlist where listing_id = p_listing)); end if;
  select count(*) into v_pos from waitlist x where x.listing_id = p_listing and x.created_at <= w.created_at;
  return jsonb_build_object('on_list', true, 'position', v_pos, 'notified', w.notified_at is not null, 'waiting', (select count(*) from waitlist where listing_id = p_listing));
end $$;

create or replace function public.waitlist_scan() returns int
language plpgsql security definer set search_path = public as $$
declare l record; r record; n int := 0; v_free int; v_pending int; v_prev boolean; v_service text; v_open int; v_sent int;
begin
  delete from waitlist w using memberships m
    where m.buyer_id = w.user_id and m.listing_id = w.listing_id and m.status = 'ACTIVE' and m.ends_at > now();
  -- someone told about a seat has 12 hours to take it; after that they leave the line and the next person is told
  delete from waitlist where notified_at is not null and notified_at < now() - interval '12 hours';
  for l in select li.id, li.host_id, li.status from listings li where li.status = 'LIVE' loop
    v_free := _seats_free(l.id);
    select was_full into v_prev from listing_seat_watch where listing_id = l.id;
    if v_prev is null then v_prev := false; end if;
    select s.name into v_service from listings li join service_plans p on p.id = li.plan_id join services s on s.id = p.service_id where li.id = l.id;
    select count(*) into v_pending from waitlist where listing_id = l.id and notified_at is not null;
    if v_free > 0 then
      v_sent := 0;
      for r in select w.id, w.user_id, pr.email from waitlist w join profiles pr on pr.id = w.user_id
               where w.listing_id = l.id and w.notified_at is null and pr.status = 'ACTIVE' order by w.created_at limit greatest(v_free - v_pending, 0) loop
        update waitlist set notified_at = now() where id = r.id;
        perform _notify(r.user_id, 'WAITLIST_SEAT', 'A seat opened on ' || v_service, 'A seat is free on the ' || v_service || ' plan you were waiting for. First come, first served, so join now.', l.id::text);
        if coalesce(r.email, '') <> '' then
          insert into email_outbox (to_user, to_email, type, subject, body)
          values (r.user_id, r.email, 'WAITLIST_SEAT', 'A seat opened on ' || v_service, 'A seat is free on the ' || v_service || ' plan you were waiting for. It is first come, first served, so open SplitSub and join now.');
        end if;
        v_sent := v_sent + 1; n := n + 1;
      end loop;
      if v_prev then
        perform _notify(l.host_id, 'ADMIN_ALERT', 'A seat opened on your ' || v_service || ' plan',
          'It is listed for new members again automatically.' || case when v_sent > 0 then ' We told ' || v_sent || ' people on the waitlist.' else '' end, l.id::text);
      end if;
    end if;
    insert into listing_seat_watch (listing_id, was_full) values (l.id, v_free = 0)
      on conflict (listing_id) do update set was_full = excluded.was_full;
  end loop;
  return n;
end $$;
revoke all on function public.waitlist_scan() from public, anon, authenticated;
revoke all on function public._seats_free(uuid) from public, anon, authenticated;
do $$ declare f text; begin
  foreach f in array array['waitlist_join(uuid)','waitlist_leave(uuid)','waitlist_status(uuid)'] loop
    execute format('revoke all on function public.%s from public, anon', f);
    execute format('grant execute on function public.%s to authenticated', f);
  end loop;
end $$;
do $$ begin
  if to_regclass('cron.job') is not null then
    perform cron.unschedule(jobid) from cron.job where jobname = 'subsplit-waitlist';
    execute $c$select cron.schedule('subsplit-waitlist', '*/5 * * * *', 'select public.waitlist_scan()')$c$;
  end if;
exception when others then raise notice 'waitlist cron not scheduled: %', sqlerrm;
end $$;
