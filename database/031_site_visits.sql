-- 031: visitor log for the admin "Visitors" page (additive: one new table and three functions; nothing else is touched).
create table if not exists public.site_visits (
  id bigint generated always as identity primary key,
  created_at timestamptz not null default now(),
  visitor_id text, session_id text, user_id uuid references public.profiles(id) on delete set null,
  path text, referrer text, ref_host text, utm_source text, utm_medium text, utm_campaign text, ad_click boolean not null default false,
  ip text, country text, city text, region text,
  ua text, browser text, os text, device text, screen text, lang text, tz text, is_new boolean not null default false
);
create index if not exists site_visits_created_idx on public.site_visits (created_at desc);
create index if not exists site_visits_visitor_idx on public.site_visits (visitor_id);
create index if not exists site_visits_session_idx on public.site_visits (session_id);
create index if not exists site_visits_ip_idx on public.site_visits (ip, created_at desc);
alter table public.site_visits enable row level security;
revoke all on public.site_visits from anon, authenticated;

create or replace function public.admin_visit_stats(p_days int default 7) returns jsonb
language plpgsql stable security definer set search_path = public as $$
declare d int := greatest(1, least(coalesce(p_days, 7), 90)); since timestamptz := now() - make_interval(days => d); r jsonb;
begin
  perform _need_admin();
  select jsonb_build_object(
    'days', d,
    'visits', (select count(*) from site_visits where created_at >= since),
    'visitors', (select count(distinct visitor_id) from site_visits where created_at >= since),
    'new_visitors', (select count(*) from site_visits where created_at >= since and is_new),
    'signed_in', (select count(distinct user_id) from site_visits where created_at >= since and user_id is not null),
    'ad_clicks', (select count(*) from site_visits where created_at >= since and ad_click),
    'today', (select count(*) from site_visits where created_at >= date_trunc('day', now() at time zone 'Africa/Lagos') at time zone 'Africa/Lagos'),
    'by_day', coalesce((select jsonb_agg(jsonb_build_object('day', x.day, 'visits', x.n, 'visitors', x.v) order by x.k) from (
        select to_char(created_at at time zone 'Africa/Lagos', 'DD Mon') as day, date_trunc('day', created_at at time zone 'Africa/Lagos') as k, count(*) n, count(distinct visitor_id) v
        from site_visits where created_at >= since group by 1, 2) x), '[]'::jsonb),
    'countries', coalesce((select jsonb_agg(jsonb_build_object('k', k, 'n', n)) from (select coalesce(nullif(country, ''), 'Unknown') k, count(*) n from site_visits where created_at >= since group by 1 order by 2 desc limit 8) q), '[]'::jsonb),
    'sources', coalesce((select jsonb_agg(jsonb_build_object('k', k, 'n', n)) from (select case when ad_click then 'Ads (Facebook/Instagram)' when nullif(utm_source, '') is not null then utm_source when nullif(ref_host, '') is not null then ref_host else 'Direct' end k, count(*) n from site_visits where created_at >= since group by 1 order by 2 desc limit 8) q), '[]'::jsonb),
    'devices', coalesce((select jsonb_agg(jsonb_build_object('k', k, 'n', n)) from (select coalesce(nullif(device, ''), 'Unknown') k, count(*) n from site_visits where created_at >= since group by 1 order by 2 desc limit 5) q), '[]'::jsonb),
    'browsers', coalesce((select jsonb_agg(jsonb_build_object('k', k, 'n', n)) from (select coalesce(nullif(browser, ''), 'Unknown') k, count(*) n from site_visits where created_at >= since group by 1 order by 2 desc limit 6) q), '[]'::jsonb)
  ) into r;
  return r;
end $$;

create or replace function public.admin_visits(p_days int default 7, p_search text default '', p_limit int default 100) returns jsonb
language plpgsql stable security definer set search_path = public as $$
declare d int := greatest(1, least(coalesce(p_days, 7), 90)); q text := '%' || lower(trim(coalesce(p_search, ''))) || '%';
begin
  perform _need_admin();
  return coalesce((select jsonb_agg(x order by x.created_at desc) from (
    select v.id, v.created_at, v.visitor_id, v.user_id, p.full_name, p.username, p.email, v.path, v.referrer, v.ref_host, v.utm_source, v.utm_medium, v.utm_campaign, v.ad_click,
           v.ip, v.country, v.city, v.region, v.browser, v.os, v.device, v.screen, v.lang, v.tz, v.is_new,
           (select count(*) from site_visits z where z.visitor_id = v.visitor_id) as visits_by_visitor
    from site_visits v left join profiles p on p.id = v.user_id
    where v.created_at >= now() - make_interval(days => d)
      and (trim(coalesce(p_search, '')) = '' or lower(concat_ws(' ', v.ip, v.country, v.city, v.browser, v.os, v.device, v.ref_host, v.utm_source, v.utm_campaign, p.full_name, p.username, p.email)) like q)
    order by v.created_at desc limit greatest(1, least(coalesce(p_limit, 100), 500))) x), '[]'::jsonb);
end $$;

create or replace function public.site_visits_purge() returns int
language sql security definer set search_path = public as $$
  with d as (delete from site_visits where created_at < now() - interval '90 days' returning 1) select count(*)::int from d;
$$;
revoke all on function public.site_visits_purge() from public, anon, authenticated;
revoke execute on function public.admin_visit_stats(int), public.admin_visits(int, text, int) from public, anon;
grant execute on function public.admin_visit_stats(int), public.admin_visits(int, text, int) to authenticated;
