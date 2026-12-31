-- Referral campaign: whoever invited a friend gets half of the service fee on the friend's first paid order.
alter table public.platform_settings add column if not exists referral_fee_share_bps int not null default 0;

create or replace function public._referral_share(p_buyer uuid, p_membership uuid) returns boolean
language plpgsql security definer set search_path to 'public' as $$
declare v_bps int; rf referrals; m memberships; v_fee bigint; v_amt bigint; v_ref text;
begin
  select referral_fee_share_bps into v_bps from platform_settings where id = 1;
  if coalesce(v_bps, 0) <= 0 then return false; end if;
  select * into rf from referrals where referred_id = p_buyer and status = 'SIGNED_UP' for update;
  if not found or rf.referrer_id = p_buyer then return false; end if;
  select * into m from memberships where id = p_membership and buyer_id = p_buyer;
  if not found or m.gifted_by is not null then return false; end if;   -- the friend must be the one who paid
  if exists (select 1 from memberships x where x.buyer_id = p_buyer and x.order_ref is distinct from m.order_ref and x.created_at < m.created_at) then return false; end if;
  if not exists (select 1 from profiles where id = rf.referrer_id and status = 'ACTIVE') then return false; end if;
  if exists (select 1 from creators where user_id = rf.referrer_id and active) then return false; end if;   -- creators have their own deal
  select coalesce(sum(buyer_fee_kobo), 0) into v_fee from memberships
    where buyer_id = p_buyer and (id = m.id or order_ref = m.order_ref);
  v_amt := v_fee * v_bps / 10000;
  if v_amt <= 0 then return false; end if;
  v_ref := _ref('REF');
  update referrals set status = 'REWARDED', membership_id = p_membership, rewarded_at = now(), reward_referrer_kobo = v_amt, reward_referee_kobo = 0 where id = rf.id;
  perform _post(rf.referrer_id, 'WALLET', 'REFERRAL_REWARD', v_amt, 'Referral reward · half of the service fee', v_ref, p_membership);
  perform _post(null, 'PLATFORM', 'REFERRAL_REWARD', -v_amt, 'Referral reward · half of the service fee', v_ref, p_membership);
  perform _notify(rf.referrer_id, 'REFERRAL_REWARD', 'You earned ' || _naira(v_amt), 'A friend you invited made their first payment. It is in your wallet.', p_membership::text);
  perform _audit_system('REFERRAL_REWARD', 'referral', rf.id::text, null,
    jsonb_build_object('referrer', rf.referrer_id, 'referred', p_buyer, 'service_fee_kobo', v_fee, 'referrer_kobo', v_amt), 'Half of service fee');
  return true;
end $$;
revoke all on function public._referral_share(uuid, uuid) from public, anon, authenticated;

do $$
declare d text := pg_get_functiondef('public._referral_check(uuid,uuid,bigint)'::regprocedure);
begin
  if position('_referral_share' in d) > 0 then return; end if;
  d := regexp_replace(d, '\nbegin\n', E'\nbegin\n  begin\n    if _referral_share(p_buyer, p_membership) then return; end if;\n  exception when others then null;   -- a reward problem never blocks a purchase\n  end;\n');
  execute d;
end $$;

update public.platform_settings set referral_fee_share_bps = 5000 where id = 1;

insert into public.promotions (title, description, terms, reward_referrer_kobo, reward_referee_kobo, min_purchase_kobo, requires_referral, active, starts_at)
select 'Invite friends, earn money',
  'Share your invite link. When your friend makes their first payment, you get half of our service fee in your wallet.',
  'Your friend must sign up with your link or code and pay for a seat. Paid once for each friend, on their first payment. Gifted seats and accounts that already bought before do not count.',
  0, 0, 0, true, true, now()
where not exists (select 1 from public.promotions where title = 'Invite friends, earn money');

-- Follow-up (migration referral_share_follows_promo_switch):
-- the display promo (zero fixed rewards) must never consume a referral in the old promo path,
-- and switching it off in admin must stop the reward.
do $$
declare d text;
begin
  d := pg_get_functiondef('public._referral_share(uuid,uuid)'::regprocedure);
  if position('from promotions' in d) = 0 then
    d := replace(d, 'if coalesce(v_bps, 0) <= 0 then return false; end if;',
      'if coalesce(v_bps, 0) <= 0 then return false; end if;
  if not exists (select 1 from promotions where active and requires_referral and reward_referrer_kobo = 0 and reward_referee_kobo = 0
      and starts_at <= now() and (ends_at is null or ends_at > now())) then return false; end if;');
    execute d;
  end if;
  d := pg_get_functiondef('public._referral_check(uuid,uuid,bigint)'::regprocedure);
  if position('reward_referrer_kobo > 0 or reward_referee_kobo > 0' in d) = 0 then
    d := replace(d, 'and p_amount >= min_purchase_kobo', 'and p_amount >= min_purchase_kobo and (reward_referrer_kobo > 0 or reward_referee_kobo > 0)');
    execute d;
  end if;
end $$;
