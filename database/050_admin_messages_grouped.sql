-- Extra fields so the admin Messages page can group chats by listing.
do $do$
declare d text;
begin
  d := pg_get_functiondef('public.admin_order_chats(text)'::regprocedure);
  execute replace(d, $a$'buyer_avatar', b.avatar_id, 'host_avatar', h.avatar_id,$a$, $b$'buyer_avatar', b.avatar_id, 'host_avatar', h.avatar_id,
      'listing_id', m.listing_id, 'seat_no', m.seat_no, 'buyer_name', nullif(split_part(b.full_name, ' ', 1), ''),
      'list_code', (select s.code || lpad(l.service_no::text, 3, '0') from listings l join service_plans p on p.id = l.plan_id join services s on s.id = p.service_id where l.id = m.listing_id),
      'chat_at', (select max(created_at) from order_messages x where x.membership_id = m.id and x.sender_role <> 'SYSTEM'),$b$);
end $do$;
