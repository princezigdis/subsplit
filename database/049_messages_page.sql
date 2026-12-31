-- Extra fields for the Messages page (grouped by listing).
do $do$
declare d text;
begin
  d := pg_get_functiondef('public.my_orders()'::regprocedure);
  execute replace(d, $a$'role', case when m.buyer_id = me.id then 'BUYER' else 'HOST' end,$a$, $b$'role', case when m.buyer_id = me.id then 'BUYER' else 'HOST' end,
      'listing_id', m.listing_id, 'seat_no', m.seat_no,
      'list_code', (select s.code || lpad(l.service_no::text, 3, '0') from listings l join service_plans p on p.id = l.plan_id join services s on s.id = p.service_id where l.id = m.listing_id),
      'counterparty_name', case when m.buyer_id = me.id then null else nullif(split_part(b.full_name, ' ', 1), '') end,
      'last_mine', (select x.sender_id is not distinct from me.id from order_messages x where x.membership_id = m.id and x.visible_to_user and x.sender_role <> 'SYSTEM' order by id desc limit 1),
      'last_seen', (select exists (select 1 from order_reads r where r.membership_id = m.id and r.user_id <> me.id and r.last_read_id >= x.id) from order_messages x where x.membership_id = m.id and x.visible_to_user and x.sender_role <> 'SYSTEM' order by id desc limit 1),
      'chat_at', (select max(created_at) from order_messages x where x.membership_id = m.id and x.visible_to_user and x.sender_role <> 'SYSTEM'),$b$);
end $do$;
