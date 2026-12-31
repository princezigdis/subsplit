-- Referral share rewards can buy plans but cannot be withdrawn.
-- Nothing is added to the ledger: the locked part is worked out from it.
-- Reward money is spent first, so deposits and earnings stay withdrawable; refunds put it back.
create or replace function public._locked_reward(p_user uuid) returns bigint
language plpgsql stable security definer set search_path to 'public' as $$
declare t record; v_locked bigint := 0; v_used bigint := 0; v_x bigint;
begin
  for t in select w.type, w.amount_kobo, w.balance_after_kobo, w.description from wallet_transactions w
           where w.user_id = p_user and w.account_kind = 'WALLET' order by w.id loop
    if t.type = 'REFERRAL_REWARD' and t.amount_kobo > 0 and t.description = 'Referral reward · half of the service fee' then
      v_locked := v_locked + t.amount_kobo;
    elsif t.amount_kobo < 0 and t.type in ('SUBSCRIPTION', 'PURCHASE_FEE') then
      v_x := least(v_locked, -t.amount_kobo); v_locked := v_locked - v_x; v_used := v_used + v_x;
    elsif t.amount_kobo > 0 and t.type = 'REFUND' then
      v_x := least(v_used, t.amount_kobo); v_used := v_used - v_x; v_locked := v_locked + v_x;
    end if;
    v_locked := least(v_locked, greatest(t.balance_after_kobo, 0));
  end loop;
  return v_locked;
end $$;
revoke all on function public._locked_reward(uuid) from public, anon, authenticated;

do $$
declare d text; o text;
begin
  d := pg_get_functiondef('public.request_withdrawal(bigint,text,text,text)'::regprocedure);
  if position('_locked_reward' in d) = 0 then
    o := 'v_avail := _balance(me.id, ''WALLET'') + _balance(me.id, ''EARNINGS'');';
    if position(o in d) = 0 then raise exception 'request_withdrawal changed'; end if;
    -- lock the wallet row first so a second request or purchase cannot slip in between
    execute replace(d, o, 'perform 1 from wallet_accounts where owner_id = me.id for update;
  v_avail := _balance(me.id, ''WALLET'') + _balance(me.id, ''EARNINGS'') - _locked_reward(me.id);');
  end if;
  d := pg_get_functiondef('public.my_overview()'::regprocedure);
  if position('withdrawable_kobo' in d) = 0 then
    o := '''available_kobo'', _balance(me.id, ''WALLET'') + _balance(me.id, ''EARNINGS''),';
    if position(o in d) = 0 then raise exception 'my_overview changed'; end if;
    execute replace(d, o, o || '
       ''withdrawable_kobo'', _balance(me.id, ''WALLET'') + _balance(me.id, ''EARNINGS'') - _locked_reward(me.id),');
  end if;
end $$;
