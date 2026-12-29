-- Admin: see the signed-in people who searched, and email the chosen ones that a subscription is available.
create or replace function public.admin_search_users(p_days int default 30) returns jsonb
language plpgsql stable security definer set search_path to 'public' as $$
declare d int := greatest(1, least(coalesce(p_days, 30), 365));
begin
  perform _need_admin();
  return coalesce((
    select jsonb_agg(jsonb_build_object('id', p.id, 'full_name', p.full_name, 'username', p.username, 'email', p.email,
        'last_at', x.last_at, 'terms', x.terms,
        'emailed', (select jsonb_build_object('subject', e.subject, 'at', e.created_at) from email_outbox e
                     where e.to_user = p.id and e.type = 'SERVICE_AVAILABLE' order by e.id desc limit 1))
      order by x.last_at desc)
    from (select user_id, max(created_at) last_at,
            (select jsonb_agg(t.term order by t.at desc) from (select term, max(created_at) at from search_log s2
               where s2.user_id = s.user_id and s2.created_at > now() - make_interval(days => d) group by term order by 2 desc limit 8) t) terms
          from search_log s where user_id is not null and created_at > now() - make_interval(days => d) group by user_id) x
    join profiles p on p.id = x.user_id
    where p.status = 'ACTIVE' and coalesce(p.email, '') <> ''), '[]'::jsonb);
end $$;

create or replace function public.admin_email_available(p_users uuid[], p_name text) returns jsonb
language plpgsql security definer set search_path to 'public' as $$
declare v_name text := trim(regexp_replace(coalesce(p_name, ''), '[[:cntrl:][:space:]]+', ' ', 'g'));
  v_subject text; r record; n int := 0; skipped int := 0;
begin
  perform _need_admin();
  if length(v_name) < 2 or length(v_name) > 60 then raise exception 'Write the subscription name (2 to 60 letters).'; end if;
  if coalesce(cardinality(p_users), 0) = 0 then raise exception 'Choose at least one person.'; end if;
  if cardinality(p_users) > 100 then raise exception 'Choose 100 people or fewer at a time.'; end if;
  v_subject := v_name || ' is now available on SplitSub';
  -- only people who have actually searched can be emailed from here
  for r in select p.id, p.email, split_part(trim(coalesce(p.full_name, '')), ' ', 1) first from profiles p
           where p.id = any (p_users) and p.status = 'ACTIVE' and coalesce(p.email, '') <> ''
             and exists (select 1 from search_log s where s.user_id = p.id) loop
    if exists (select 1 from email_outbox where to_user = r.id and type = 'SERVICE_AVAILABLE'
               and lower(subject) = lower(v_subject) and created_at > now() - interval '24 hours') then
      skipped := skipped + 1; continue;
    end if;
    insert into email_outbox (to_user, to_email, type, subject, body) values (r.id, r.email, 'SERVICE_AVAILABLE', v_subject,
      'Hi ' || coalesce(nullif(r.first, ''), 'there') || E',\n\nYou searched on SplitSub recently, so I wanted to let you know that '
      || v_name || E' is now available.\n\nYou can pick a seat here: https://splitsub.app\n\nAny question, chat with us on WhatsApp: https://wa.me/2347085002123\n\nSplitSub');
    n := n + 1;
  end loop;
  perform _audit('EMAIL_AVAILABLE', 'search', v_name, null, jsonb_build_object('queued', n, 'skipped', skipped), '');
  return jsonb_build_object('queued', n, 'skipped', skipped);
end $$;

revoke all on function public.admin_search_users(int), public.admin_email_available(uuid[], text) from public, anon;
grant execute on function public.admin_search_users(int), public.admin_email_available(uuid[], text) to authenticated;
