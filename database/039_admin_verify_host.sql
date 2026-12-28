-- Admin can verify or unverify a host from the Hosts page. Changes nothing else on the account.
create or replace function public.admin_set_host_verified(p_id uuid, p_verified boolean) returns void
language plpgsql security definer set search_path to 'public' as $$
declare v_old boolean;
begin
  perform _need_admin();
  select verified_host into v_old from profiles where id = p_id for update;
  if not found then raise exception 'Host not found.'; end if;
  update profiles set verified_host = coalesce(p_verified, false) where id = p_id;
  perform _audit('SET_HOST_VERIFIED', 'user', p_id::text, jsonb_build_object('verified_host', v_old), jsonb_build_object('verified_host', coalesce(p_verified, false)), '');
end $$;
revoke all on function public.admin_set_host_verified(uuid, boolean) from public, anon;
grant execute on function public.admin_set_host_verified(uuid, boolean) to authenticated;
