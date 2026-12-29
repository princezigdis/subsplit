-- Admin: people whose payment failed or was left unfinished, and a reminder email to the chosen ones.
create or replace function public._unpaid() returns table(user_id uuid, what text, is_seat boolean, status text, amount_kobo bigint, last_at timestamptz, tries bigint)
language sql stable security definer set search_path to 'public' as $$
  select x.user_id, coalesce(s.name || ' ' || pl.name, 'your wallet top-up'), s.id is not null, x.status, x.amount_kobo, x.created_at, x.tries
  from (select distinct on (p.user_id) p.user_id, p.listing_id, p.status, p.amount_kobo, p.created_at,
          count(*) over (partition by p.user_id) tries
        from payments p where p.status in ('FAILED','ABANDONED') order by p.user_id, p.created_at desc) x
  left join listings l on l.id = x.listing_id left join service_plans pl on pl.id = l.plan_id left join services s on s.id = pl.service_id
  where not exists (select 1 from payments ok where ok.user_id = x.user_id and ok.status = 'SUCCESS' and ok.created_at > x.created_at)
    and not exists (select 1 from memberships m where m.buyer_id = x.user_id and m.created_at > x.created_at);
$$;

create or replace function public.admin_unpaid() returns jsonb
language plpgsql stable security definer set search_path to 'public' as $$
begin
  perform _need_admin();
  return coalesce((select jsonb_agg(jsonb_build_object('id', p.id, 'full_name', p.full_name, 'username', p.username, 'email', p.email, 'phone', p.phone,
      'what', u.what, 'status', u.status, 'amount_kobo', u.amount_kobo, 'last_at', u.last_at, 'tries', u.tries,
      'emailed_at', (select max(e.created_at) from email_outbox e where e.to_user = p.id and e.type = 'PAYMENT_REMINDER'))
      order by u.last_at desc)
    from _unpaid() u join profiles p on p.id = u.user_id where p.status = 'ACTIVE' and coalesce(p.email, '') <> ''), '[]'::jsonb);
end $$;

create or replace function public.admin_email_unpaid(p_users uuid[]) returns jsonb
language plpgsql security definer set search_path to 'public' as $$
declare r record; n int := 0; skipped int := 0;
begin
  perform _need_admin();
  if coalesce(cardinality(p_users), 0) = 0 then raise exception 'Choose at least one person.'; end if;
  if cardinality(p_users) > 100 then raise exception 'Choose 100 people or fewer at a time.'; end if;
  for r in select p.id, p.email, split_part(trim(coalesce(p.full_name, '')), ' ', 1) first, u.what, u.is_seat
           from _unpaid() u join profiles p on p.id = u.user_id
           where p.id = any (p_users) and p.status = 'ACTIVE' and coalesce(p.email, '') <> '' loop
    if exists (select 1 from email_outbox where to_user = r.id and type = 'PAYMENT_REMINDER' and created_at > now() - interval '24 hours') then
      skipped := skipped + 1; continue;
    end if;
    insert into email_outbox (to_user, to_email, type, subject, body) values (r.id, r.email, 'PAYMENT_REMINDER',
      case when r.is_seat then 'Your ' || r.what || ' payment did not finish' else 'Your wallet top-up did not finish' end,
      'Hi ' || coalesce(nullif(r.first, ''), 'there') || E',\n\nYou started a payment for ' || r.what
      || E' on SplitSub, but it did not finish.\n\nIf you still want it, you can try again here: https://splitsub.app\n\nIf money left your bank, or you had a problem paying, chat with us on WhatsApp so we can check it: https://wa.me/2347085002123\n\nSplitSub');
    n := n + 1;
  end loop;
  perform _audit('EMAIL_UNPAID', 'payment', '', null, jsonb_build_object('queued', n, 'skipped', skipped), '');
  return jsonb_build_object('queued', n, 'skipped', skipped);
end $$;

revoke all on function public._unpaid() from public, anon, authenticated;
revoke all on function public.admin_unpaid(), public.admin_email_unpaid(uuid[]) from public, anon;
grant execute on function public.admin_unpaid(), public.admin_email_unpaid(uuid[]) to authenticated;
