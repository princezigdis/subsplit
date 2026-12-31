-- The Paystack reference of a seat payment carries the listing code (SS-NET001-<random>).
create or replace function public.listing_code(p_listing uuid) returns text
language sql stable security definer set search_path to 'public' as $$
  select s.code || lpad(l.service_no::text, greatest(3, length(l.service_no::text)), '0')
  from listings l join service_plans p on p.id = l.plan_id join services s on s.id = p.service_id where l.id = p_listing
$$;
revoke all on function public.listing_code(uuid) from public, anon, authenticated;
grant execute on function public.listing_code(uuid) to service_role;
