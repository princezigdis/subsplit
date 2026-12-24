-- 032: expose the buyer service-fee rule to the site (read only, public values) so every screen
-- shows exactly the fee the database charges. Additive: only two new keys in public_catalog().settings.
create or replace function public.public_catalog()
 returns jsonb language sql stable security definer set search_path to 'public'
as $function$
  select jsonb_build_object(
    'settings', (select jsonb_build_object('site_name', site_name, 'hero_title', hero_title, 'hero_text', hero_text, 'notice', notice,
                   'support_whatsapp', support_whatsapp, 'support_whatsapp_link', support_whatsapp_link, 'support_email', support_email,
                   'categories', to_jsonb(categories), 'min_withdrawal_kobo', min_withdrawal_kobo, 'min_topup_kobo', min_topup_kobo,
                   'max_topup_kobo', max_topup_kobo, 'renewal_window_days', renewal_window_days, 'reminder_days', reminder_days,
                   'host_reminder_days', host_reminder_days, 'auto_renew_grace_hours', auto_renew_grace_hours,
                   'buyer_fee_kobo', buyer_fee_kobo(), 'buyer_fee_bps', buyer_fee_bps, 'buyer_fee_tiers', buyer_fee_tiers,
                   'withdrawal_fee_kobo', withdrawal_fee_kobo(), 'withdrawal_fee_tiers', withdrawal_fee_tiers, 'escrow_days', escrow_days(),
                   'agreement_text', _agreement_text(),
                   'maintenance', case when maintenance_mode then maintenance_message end,
                   'manual_funding', manual_funding_enabled, 'card_payments', card_payments_enabled) from platform_settings where id = 1),
    'fee_bps', platform_fee_bps(),
    'promos', public_promos(),
    'services', coalesce((select jsonb_agg(jsonb_build_object(
        'id', s.id, 'name', s.name, 'category', s.category, 'logo_color', s.logo_color, 'logo_url', s.logo_url,
        'description', s.description, 'sharing_rules', s.sharing_rules,
        'plans', (select jsonb_agg(jsonb_build_object(
            'id', p.id, 'name', p.name, 'normal_kobo', p.normal_price_kobo, 'compare_kobo', coalesce(p.compare_price_kobo, p.normal_price_kobo), 'max_seats', p.max_seats, 'access_type', p.access_type,
            'duration_days', p.duration_days, 'allowed_months', to_jsonb(p.allowed_months), 'min_markup_pct', p.min_markup_pct, 'max_markup_pct', p.max_markup_pct,
            'host_proof_required', p.host_proof_required, 'verification_required', p.verification_required,
            'host_instructions', p.host_instructions, 'customer_instructions', p.customer_instructions) order by p.sort, p.name)
          from service_plans p where p.service_id = s.id and p.active)) order by s.sort, s.name)
      from services s where s.active and exists (select 1 from service_plans p where p.service_id = s.id and p.active)), '[]'::jsonb));
$function$;
