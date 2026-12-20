-- 026: avatars can wear an outfit and a colour. avatar_id stays one text value, e.g. 'av01', 'av01:suit', 'av01:gown:3'.
-- Additive: the old plain ids stay valid; the check constraint is widened, not removed; no data changes.
create or replace function public._avatar_ok(p text) returns boolean language sql immutable as $$
  select p ~ '^av(0[1-9]|1[0-2])(:(tee|hoodie|shirt|suit|jacket|gown|kaftan)(:[0-7])?)?$'
$$;
alter table public.profiles drop constraint if exists profiles_avatar_valid;
alter table public.profiles add constraint profiles_avatar_valid check (avatar_id is null or public._avatar_ok(avatar_id));

-- new accounts start as Kai (av01)
create or replace function public._profile_avatar_default() returns trigger language plpgsql as $$
begin
  if new.avatar_id is null then new.avatar_id := 'av01'; end if;
  return new;
end $$;

create or replace function public.set_my_avatar(p_avatar text) returns jsonb
language plpgsql security definer set search_path = public as $$
declare me profiles;
begin
  me := _me();
  if p_avatar is null or not _avatar_ok(p_avatar) then raise exception 'Pick one of the avatars shown.'; end if;
  update profiles set avatar_id = p_avatar where id = me.id;
  return jsonb_build_object('avatar_id', p_avatar);
end $$;
revoke all on function public.set_my_avatar(text) from public, anon;
grant execute on function public.set_my_avatar(text) to authenticated;
