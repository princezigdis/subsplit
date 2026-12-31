-- Everything about the invite campaign can be edited on the admin page.
alter table public.promotions add column if not exists button_text text not null default '';
alter table public.promotions add column if not exists popup boolean not null default true;

create or replace function public.public_promos() returns jsonb language sql stable security definer set search_path to 'public' as $$
  select coalesce(jsonb_agg(jsonb_build_object('id', id, 'title', title, 'banner_url', banner_url, 'description', description, 'terms', terms,
      'reward_referrer_kobo', reward_referrer_kobo, 'reward_referee_kobo', reward_referee_kobo, 'min_purchase_kobo', min_purchase_kobo,
      'requires_referral', requires_referral, 'ends_at', ends_at, 'button_text', button_text, 'popup', popup) order by created_at desc), '[]'::jsonb)
  from promotions where active and starts_at <= now() and (ends_at is null or ends_at > now());
$$;

create or replace function public._invite_promo_id() returns uuid language sql stable security definer set search_path to 'public' as $$
  select id from promotions where requires_referral and reward_referrer_kobo = 0 and reward_referee_kobo = 0 and banner_url = ''
  order by active desc, created_at desc limit 1;
$$;
revoke all on function public._invite_promo_id() from public, anon, authenticated;

create or replace function public.admin_invite() returns jsonb language plpgsql security definer set search_path to 'public' as $$
begin
  perform _need_admin();
  return coalesce((select jsonb_build_object('active', p.active and (p.ends_at is null or p.ends_at > now()), 'title', p.title, 'description', p.description,
      'terms', p.terms, 'button_text', p.button_text, 'popup', p.popup) from promotions p where p.id = _invite_promo_id()), '{}'::jsonb)
    || jsonb_build_object('share_pct', (select referral_fee_share_bps / 100.0 from platform_settings where id = 1));
end $$;

create or replace function public.admin_save_invite(p jsonb) returns void language plpgsql security definer set search_path to 'public' as $$
declare v_id uuid; v_pct numeric; v_on boolean; old jsonb;
begin
  perform _need_admin();
  if length(trim(coalesce(p ->> 'title', ''))) < 3 then raise exception 'Write the banner text.'; end if;
  if length(trim(coalesce(p ->> 'description', ''))) < 10 then raise exception 'Write the message people will read.'; end if;
  v_pct := nullif(trim(p ->> 'share_pct'), '')::numeric;
  if v_pct is null or v_pct < 0 or v_pct > 100 then raise exception 'The share must be between 0 and 100 percent.'; end if;
  v_on := coalesce((p ->> 'active')::boolean, true);
  old := admin_invite();
  v_id := _invite_promo_id();
  if v_id is null then
    insert into promotions (title, requires_referral, reward_referrer_kobo, reward_referee_kobo, min_purchase_kobo, starts_at, created_by)
    values (trim(p ->> 'title'), true, 0, 0, 0, now(), auth.uid()) returning id into v_id;
  end if;
  update promotions set title = left(trim(p ->> 'title'), 80), description = left(trim(p ->> 'description'), 500), terms = left(trim(coalesce(p ->> 'terms', '')), 1000),
    button_text = left(trim(coalesce(p ->> 'button_text', '')), 40), popup = coalesce((p ->> 'popup')::boolean, true), active = v_on,
    ends_at = case when v_on then null else ends_at end where id = v_id;
  update platform_settings set referral_fee_share_bps = round(v_pct * 100)::int where id = 1;
  perform _audit('UPDATE_PROMO', 'promotion', v_id::text, old, p);
end $$;
revoke all on function public.admin_invite(), public.admin_save_invite(jsonb) from public, anon;
grant execute on function public.admin_invite(), public.admin_save_invite(jsonb) to authenticated;

-- the share can now be any percentage, so the wallet line no longer says "half"
do $$
declare d text;
begin
  d := pg_get_functiondef('public._referral_share(uuid,uuid)'::regprocedure);
  execute replace(replace(d, 'Referral reward · half of the service fee', 'Referral reward · share of the service fee'), '''Half of service fee''', '''Share of service fee''');
  d := pg_get_functiondef('public._locked_reward(uuid)'::regprocedure);
  if position('share of the service fee' in d) = 0 then
    execute replace(d, 't.description = ''Referral reward · half of the service fee''',
      't.description in (''Referral reward · half of the service fee'', ''Referral reward · share of the service fee'')');
  end if;
end $$;
