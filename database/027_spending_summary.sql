-- 027: spending summary for buyers (read-only). Compares each active seat with the plan's normal price.
create or replace function public.my_spending_summary() returns jsonb
language plpgsql stable security definer set search_path = public as $$
declare me profiles; v_items jsonb; v_pay bigint; v_full bigint; v_month bigint; v_all bigint;
begin
  me := _me();
  select coalesce(jsonb_agg(x order by x.save desc), '[]'::jsonb), coalesce(sum(x.pay), 0), coalesce(sum(x.full), 0)
    into v_items, v_pay, v_full
  from (
    select distinct on (m.listing_id)
      s.name as service, p.name as plan,
      _seat_price(p.normal_price_kobo, p.max_seats, l.markup_pct) as pay,
      greatest(coalesce(p.compare_price_kobo, p.normal_price_kobo), _seat_price(p.normal_price_kobo, p.max_seats, l.markup_pct)) as full,
      greatest(coalesce(p.compare_price_kobo, p.normal_price_kobo) - _seat_price(p.normal_price_kobo, p.max_seats, l.markup_pct), 0) as save
    from memberships m
      join listings l on l.id = m.listing_id
      join service_plans p on p.id = m.plan_id
      join services s on s.id = p.service_id
    where m.buyer_id = me.id and m.status = 'ACTIVE' and m.ends_at > now()
    order by m.listing_id, m.ends_at desc
  ) x;
  select coalesce(sum(amount_kobo + buyer_fee_kobo - refund_kobo), 0) into v_month
    from memberships where buyer_id = me.id and created_at >= now() - interval '30 days' and status not in ('REFUNDED');
  select coalesce(sum(amount_kobo + buyer_fee_kobo - refund_kobo), 0) into v_all
    from memberships where buyer_id = me.id and status not in ('REFUNDED');
  return jsonb_build_object('items', v_items, 'monthly_pay_kobo', v_pay, 'monthly_full_kobo', v_full,
    'monthly_saved_kobo', greatest(v_full - v_pay, 0), 'yearly_saved_kobo', greatest(v_full - v_pay, 0) * 12,
    'spent_30d_kobo', v_month, 'spent_total_kobo', v_all);
end $$;
revoke all on function public.my_spending_summary() from public, anon;
grant execute on function public.my_spending_summary() to authenticated;
