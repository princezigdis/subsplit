-- 034: more than 15 days left in the cycle = full price; 15 days or fewer = part price with a 20% extra on the fraction (capped at the full price).
-- Settings (additive): platform_settings.prorate_full_days (15) and prorate_extra_pct (20). Only _prorate() changed; joins, gifts and card payments all use it.
-- See the function in the live database (applied via migration 034_prorate_full_price_rule).
alter table public.platform_settings
  add column if not exists prorate_full_days integer not null default 15,
  add column if not exists prorate_extra_pct integer not null default 20;
