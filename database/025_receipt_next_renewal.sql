-- 025: purchase / renewal emails and receipts show the next renewal date; receipts name the real card provider.
-- Additive: only rewrites function bodies by text replacement; no table or data changes.
do $$
declare d text; n text;
begin
  -- 1. prorated join: notification body
  d := pg_get_functiondef('public._join_prorated(uuid,uuid,text,text,boolean,text)'::regprocedure);
  n := replace(d, $a$'Order ' || v_ref || ' · until ' || _lagos_day(v_end) || '. '$a$,
                  $a$'Order ' || v_ref || ' · until ' || _lagos_day(v_end) || '. Your next renewal date is ' || _lagos_day(v_end) || '. '$a$);
  if n = d then raise exception '025: _join_prorated text not found'; end if;
  execute n;

  -- 2. legacy months join
  d := pg_get_functiondef('public._join2(uuid,uuid,text,text,integer,date)'::regprocedure);
  n := replace(d, $a$_lagos_day(v_start) || ' to ' || _lagos_day(v_end) || '. '$a$,
                  $a$_lagos_day(v_start) || ' to ' || _lagos_day(v_end) || '. Your next renewal date is ' || _lagos_day(v_end) || '. '$a$);
  if n = d then raise exception '025: _join2 text not found'; end if;
  execute n;

  -- 3. renewal
  d := pg_get_functiondef('public._renew(uuid,integer,boolean)'::regprocedure);
  n := replace(d, $a$_lagos_day(v_start) || ' to ' || _lagos_day(v_end) || '.'
    || case when p_auto$a$,
                  $a$_lagos_day(v_start) || ' to ' || _lagos_day(v_end) || '. Your next renewal date is ' || _lagos_day(v_end) || '.'
    || case when p_auto$a$);
  if n = d then raise exception '025: _renew text not found'; end if;
  execute n;

  -- 4. receipt: provider name + next renewal date
  d := pg_get_functiondef('public._receipt(text,uuid)'::regprocedure);
  n := replace(d, $a$select channel into v_chan from payments where reference = m.payment_reference;
      v_method := 'Flutterwave' ||$a$,
                  $a$select channel, initcap(coalesce(nullif(provider, ''), 'Card')) into v_chan, v_host2 from payments where reference = m.payment_reference;
      v_method := coalesce(v_host2, 'Card') ||$a$);
  if n = d then raise exception '025: _receipt method text not found'; end if;
  n := replace(n, 'v_n int; v_refund bigint;', 'v_n int; v_refund bigint; v_host2 text;');
  n := replace(n, $a$'period_end', v_end,$a$, $a$'period_end', v_end, 'next_renewal', v_end,$a$);
  if position('next_renewal' in n) = 0 then raise exception '025: _receipt key text not found'; end if;
  execute n;
end $$;
