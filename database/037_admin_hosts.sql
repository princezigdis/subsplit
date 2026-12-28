-- Admin > Hosts page: two new read-only, admin-only functions. Nothing existing is changed.
create or replace function public.admin_hosts(p_search text default '') returns jsonb
language plpgsql security definer set search_path to 'public' as $$
declare q text := '%' || lower(trim(coalesce(p_search, ''))) || '%';
begin
  perform _need_admin();
  return coalesce((select jsonb_agg(to_jsonb(h) order by h.members desc, h.earned_kobo desc, h.live desc, h.created_at desc) from (
    select p.id, p.full_name, p.username, p.email, p.phone, p.status, p.verified_host, p.created_at,
      (select count(*) from listings l where l.host_id = p.id) as plans,
      (select count(*) from listings l where l.host_id = p.id and l.status = 'LIVE') as live,
      (select count(*) from listings l where l.host_id = p.id and l.status = 'PENDING_REVIEW') as waiting,
      (select count(*) from listings l where l.host_id = p.id and l.status = 'DRAFT') as drafts,
      (select count(distinct m.buyer_id) from memberships m where m.host_id = p.id and m.status in ('ACTIVE','DISPUTED') and m.ends_at > now()) as members,
      coalesce((select sum(t.amount_kobo) from wallet_transactions t where t.user_id = p.id and t.type in ('HOST_EARNING_PENDING','EARNING_REVERSED')), 0) as earned_kobo,
      _balance(p.id, 'PENDING') as pending_kobo, _balance(p.id, 'EARNINGS') as available_kobo,
      coalesce((select sum(w.amount_kobo) from withdrawals w where w.user_id = p.id and w.status = 'PAID'), 0) as withdrawn_kobo
    from profiles p
    where exists (select 1 from listings l where l.host_id = p.id)
      and lower(p.full_name || ' ' || p.username || ' ' || p.email || ' ' || coalesce(p.phone, '')) like q
    limit 500) h), '[]'::jsonb);
end $$;

create or replace function public.admin_host_plans(p_id uuid) returns jsonb
language plpgsql security definer set search_path to 'public' as $$
begin
  perform _need_admin();
  return coalesce((select jsonb_agg(jsonb_build_object('id', l.id, 'service', s.name, 'plan', p.name, 'status', l.status,
      'seats', l.seats_offered, 'occupied', _occupied(l.id), 'markup_pct', l.markup_pct, 'created_at', l.created_at,
      'members', coalesce((select jsonb_agg(jsonb_build_object('id', m.id, 'buyer_id', b.id, 'full_name', b.full_name, 'username', b.username,
                    'email', b.email, 'phone', b.phone, 'contact', m.contact, 'status', m.status, 'paid_kobo', m.amount_kobo,
                    'host_kobo', m.host_kobo, 'starts_at', m.starts_at, 'ends_at', m.ends_at) order by m.starts_at desc)
                  from memberships m join profiles b on b.id = m.buyer_id where m.listing_id = l.id), '[]'::jsonb))
      order by (l.status = 'LIVE') desc, (l.status = 'PENDING_REVIEW') desc, l.created_at desc)
    from listings l join service_plans p on p.id = l.plan_id join services s on s.id = p.service_id where l.host_id = p_id), '[]'::jsonb);
end $$;

revoke all on function public.admin_hosts(text), public.admin_host_plans(uuid) from public, anon;
grant execute on function public.admin_hosts(text), public.admin_host_plans(uuid) to authenticated;
