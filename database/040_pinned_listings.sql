-- Plans shown first on Explore: 1 = top, 2 = next. Null = normal order.
alter table public.listings add column if not exists pin int;

create or replace function public.explore_listings() returns jsonb
language sql stable security definer set search_path to 'public' as $$
  select coalesce(jsonb_agg(_listing_obj(l.id) || jsonb_build_object('pin', l.pin) order by l.pin nulls last, l.created_at desc), '[]'::jsonb)
  from listings l join service_plans p on p.id = l.plan_id join services s on s.id = p.service_id join profiles h on h.id = l.host_id
  where l.status = 'LIVE' and l.is_public and p.active and s.active and h.status = 'ACTIVE';
$$;

update public.listings set pin = 1 where id = 'c5fd9ee8-41e5-491c-a7c3-f25c88f10ca4'; -- Claude Pro
update public.listings set pin = 2 where id = 'f4097f57-bded-4f7f-b862-624bea714d8b'; -- Netflix, 6 seats
