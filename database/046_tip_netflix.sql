-- Netflix tip: no mention of a profile lock.
do $do$
declare d text := pg_get_functiondef('public._service_tip(text,text)'::regprocedure);
begin
  execute replace(d, '1. Use only the profile given to you, and you can set a PIN on it.', '1. Use only the profile given to you.');
end $do$;
