-- Show the new order number everywhere. The old SUB- id stays on the order (memberships.txn_ref)
-- and in the money ledger, so searching by it still works and no money record is changed.
create or replace function public._pretty(p text) returns text
language plpgsql stable security definer set search_path to 'public' as $$
declare r record; v text := p;
begin
  if p is null or position('SUB-' in p) = 0 then return p; end if;
  for r in select distinct (regexp_matches(p, 'SUB-[0-9A-F]{6,}', 'g'))[1] as old loop
    v := replace(v, r.old, coalesce((select order_code from memberships where txn_ref = r.old limit 1), r.old));
  end loop;
  return v;
end $$;
revoke all on function public._pretty(text) from public, anon, authenticated;

create or replace function public._pretty_row() returns trigger
language plpgsql security definer set search_path to 'public' as $$
begin
  begin
    new.body := _pretty(new.body);
    if tg_table_name = 'email_outbox' then new.subject := _pretty(new.subject); end if;
    if tg_table_name = 'notifications' then new.title := _pretty(new.title); end if;
  exception when others then null; -- never block a message
  end;
  return new;
end $$;
revoke all on function public._pretty_row() from public, anon, authenticated;

create or replace trigger zz_order_number before insert or update of body on public.order_messages for each row execute function _pretty_row();
create or replace trigger zz_order_number before insert or update of body on public.notifications for each row execute function _pretty_row();
create or replace trigger zz_order_number before insert or update of body, subject on public.email_outbox for each row execute function _pretty_row();

update public.order_messages set body = _pretty(body) where body like '%SUB-%';
update public.notifications set body = _pretty(body), title = _pretty(title) where body like '%SUB-%' or title like '%SUB-%';
update public.email_outbox set body = _pretty(body), subject = _pretty(subject) where body like '%SUB-%' or subject like '%SUB-%';
update public.broadcast_jobs set subject = _pretty(subject) where subject like '%SUB-%';

-- wallet history, admin ledger and admin user pages: show the new number for SUB- references
do $$
declare r record; d text;
begin
  for r in select p.oid from pg_proc p where p.pronamespace = 'public'::regnamespace and p.proname in
    ('my_wallet','admin_ledger','admin_user_detail','admin_user_full','admin_txn_search','_v3_admin_search_txn_18466') loop
    d := pg_get_functiondef(r.oid);
    d := regexp_replace(d, '''reference'', (t|l|x)\.reference(?=[,)])', '''reference'', case when \1.reference like ''SUB-%'' then _pretty(\1.reference) else \1.reference end', 'g');
    execute d;
  end loop;
end $$;
