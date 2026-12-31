-- One chat per member per listing: a 2-month purchase (or a renewal) keeps talking in the first order's chat.
create or replace function public._thread(p_membership uuid) returns uuid
language sql stable security definer set search_path to 'public' as $f$
  select coalesce((select b.id from memberships a join memberships b on b.listing_id = a.listing_id and b.buyer_id = a.buyer_id and b.host_id = a.host_id
    where a.id = p_membership order by b.created_at, b.period_no, b.id limit 1), p_membership);
$f$;
create or replace function public._message_thread() returns trigger language plpgsql security definer set search_path to 'public' as $f$
begin
  new.membership_id := _thread(new.membership_id);
  return new;
end $f$;
revoke all on function public._thread(uuid) from public, anon, authenticated;
revoke all on function public._message_thread() from public, anon, authenticated;
drop trigger if exists message_thread on public.order_messages;
create trigger message_thread before insert on public.order_messages for each row execute function _message_thread();

-- messages already written in a second-month chat join the first one (moved, not deleted)
update order_messages set membership_id = _thread(membership_id) where membership_id <> _thread(membership_id);

do $do$
declare f record; d text; n text;
begin
  for f in select * from (values
    ('order_chat', $a$from order_messages where membership_id = p_membership;$a$, $b$from order_messages where membership_id = _thread(p_membership);$b$),
    ('order_chat', $a$values (p_membership, me.id, v_max)$a$, $b$values (_thread(p_membership), me.id, v_max)$b$),
    ('order_chat', $a$_chat_json(p_membership, me.id)$a$, $b$_chat_json(_thread(p_membership), me.id)$b$),
    ('order_send', $a$set last_read_id = (select max(id) from order_messages where membership_id = p_membership)$a$, $b$set last_read_id = (select max(id) from order_messages where membership_id = _thread(p_membership))$b$),
    ('order_send', $a$where membership_id = p_membership and user_id = me.id;$a$, $b$where membership_id = _thread(p_membership) and user_id = me.id;$b$),
    ('order_chat_ping', $a$from order_reads where membership_id = p_membership and$a$, $b$from order_reads where membership_id = _thread(p_membership) and$b$),
    ('order_chat_ping', $a$from order_messages where membership_id = p_membership and$a$, $b$from order_messages where membership_id = _thread(p_membership) and$b$),
    ('admin_order_chat', $a$_chat_json(p_membership, auth.uid())$a$, $b$_chat_json(_thread(p_membership), auth.uid())$b$)
  ) v(fn, a, b) loop
    select pg_get_functiondef(p.oid) into strict d from pg_proc p where p.pronamespace = 'public'::regnamespace and p.proname = f.fn;
    n := replace(d, f.a, f.b);
    if n = d then raise exception 'no match in %', f.fn; end if;
    execute n;
  end loop;
end $do$;
