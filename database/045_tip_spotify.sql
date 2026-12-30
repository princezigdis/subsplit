-- Spotify tip: drop the line telling members which home address to type.
do $do$
declare d text := pg_get_functiondef('public._service_tip(text,text)'::regprocedure);
begin
  execute replace(d, '2. If Spotify asks for a home address, type exactly the address we send you here.', '2. If you have any problem joining, message us here.');
end $do$;
