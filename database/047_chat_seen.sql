-- Chat marks: 'seen' is true once the other person has opened the chat at or after that message.
-- order_chat_ping is a tiny "did anything change?" check so open chats can refresh often and cheaply.
do $do$
declare d text;
begin
  d := pg_get_functiondef('public._chat_json(uuid,uuid)'::regprocedure);
  execute replace(d, '''edited'', x.edited_at is not null,', '''seen'', x.sender_id is not distinct from p_me and exists (select 1 from order_reads r where r.membership_id = x.membership_id and r.user_id <> x.sender_id and r.last_read_id >= x.id),
      ''edited'', x.edited_at is not null,');
  d := pg_get_functiondef('public.order_chat(uuid)'::regprocedure);
  execute replace(d, 'greatest(order_reads.last_read_id, excluded.last_read_id);', 'excluded.last_read_id where excluded.last_read_id > order_reads.last_read_id;');
end $do$;

create or replace function public.order_chat_ping(p_membership uuid) returns text
language plpgsql stable security definer set search_path to 'public' as $f$
declare me profiles; v text;
begin
  me := _me();
  if _chat_role(p_membership, me.id) is null then raise exception using errcode = '42501', message = 'Order not found.'; end if;
  select concat_ws('|', count(*), max(id), max(edited_at), max(deleted_at),
      (select max(last_read_id) from order_reads where membership_id = p_membership and user_id <> me.id))
    into v from order_messages where membership_id = p_membership and (visible_to_user or deleted_at is not null or is_admin());
  return v;
end $f$;
revoke all on function public.order_chat_ping(uuid) from public, anon;
grant execute on function public.order_chat_ping(uuid) to authenticated;
