-- The admin Users page stopped at the newest 300 accounts. Show everyone. Only the limit changes.
do $$ declare d text; begin
  d := pg_get_functiondef('public.admin_users(text)'::regprocedure);
  if position('limit 300' in d) > 0 then execute replace(d, 'limit 300', 'limit 100000'); end if;
end $$;
