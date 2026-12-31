-- Order numbers like NET001-L02: service letters + listing number (counted per service) + L + seat.
-- A later order on the same seat adds -2, -3. Old txn_ref values are kept and still work in searches.
alter table public.services add column if not exists code text;
alter table public.listings add column if not exists service_no int;
alter table public.memberships add column if not exists seat_no int, add column if not exists order_code text;

update services set code = case name when 'Apple One' then 'APO' when 'Goodnotes' then 'GDN' when 'Google One + YouTube Premium' then 'GOY' when 'YouTube Premium + Gemini' then 'YOG'
  else upper(left(regexp_replace(name,'[^A-Za-z0-9]','','g'),3)) end where code is null;

create or replace function public._number_listing() returns trigger language plpgsql security definer set search_path to 'public' as $f$
declare v_service uuid;
begin
  begin
    select service_id into v_service from service_plans where id = new.plan_id;
    perform pg_advisory_xact_lock(hashtext('lno:' || v_service::text));
    select coalesce(max(l.service_no),0) + 1 into new.service_no from listings l join service_plans p on p.id = l.plan_id where p.service_id = v_service;
  exception when others then new.service_no := null;
  end;
  return new;
end $f$;

create or replace function public._number_order() returns trigger language plpgsql security definer set search_path to 'public' as $f$
declare v_no int; v_code text; v_service uuid; v_seat int; v_n int;
begin
  begin
    perform pg_advisory_xact_lock(hashtext('ord:' || new.listing_id::text));
    select l.service_no, s.code, s.id into v_no, v_code, v_service from listings l join service_plans p on p.id = l.plan_id join services s on s.id = p.service_id where l.id = new.listing_id;
    if v_code is null then
      select upper(left(regexp_replace(name,'[^A-Za-z0-9]','','g'),3)) into v_code from services where id = v_service;
      if exists (select 1 from services where code = v_code) then v_code := left(v_code,2) || 'X'; end if;
      update services set code = v_code where id = v_service;
    end if;
    select seat_no into v_seat from memberships where listing_id = new.listing_id and buyer_id = new.buyer_id and seat_no is not null order by created_at desc limit 1;
    if v_seat is null then
      select min(g) into v_seat from generate_series(1,200) g where not exists (select 1 from memberships m where m.listing_id = new.listing_id and m.seat_no = g
        and m.status not in ('REFUNDED') and m.ends_at > coalesce(new.starts_at, now()));
    end if;
    select count(*) into v_n from memberships where listing_id = new.listing_id and seat_no = v_seat;
    new.seat_no := v_seat;
    new.order_code := v_code || lpad(v_no::text, greatest(3, length(v_no::text)), '0') || '-L' || lpad(v_seat::text, greatest(2, length(v_seat::text)), '0') || case when v_n > 0 then '-' || (v_n + 1) else '' end;
  exception when others then new.order_code := null;
  end;
  return new;
end $f$;
revoke all on function public._number_listing() from public, anon, authenticated;
revoke all on function public._number_order() from public, anon, authenticated;

update listings l set service_no = x.n from (select l2.id, row_number() over (partition by p.service_id order by l2.created_at, l2.id) n from listings l2 join service_plans p on p.id = l2.plan_id) x where x.id = l.id and l.service_no is null;

do $do$
declare r record; v_seat int; v_n int;
begin
  for r in select m.*, l.service_no, s.code from memberships m join listings l on l.id = m.listing_id join service_plans p on p.id = l.plan_id join services s on s.id = p.service_id
           where m.order_code is null order by m.created_at, m.period_no, m.id loop
    select seat_no into v_seat from memberships where listing_id = r.listing_id and buyer_id = r.buyer_id and seat_no is not null order by created_at desc limit 1;
    if v_seat is null then
      select min(g) into v_seat from generate_series(1,200) g where not exists (select 1 from memberships m where m.listing_id = r.listing_id and m.seat_no = g and m.status <> 'REFUNDED' and m.ends_at > r.starts_at);
    end if;
    select count(*) into v_n from memberships where listing_id = r.listing_id and seat_no = v_seat;
    update memberships set seat_no = v_seat, order_code = r.code || lpad(r.service_no::text, 3, '0') || '-L' || lpad(v_seat::text, 2, '0') || case when v_n > 0 then '-' || (v_n + 1) else '' end where id = r.id;
  end loop;
end $do$;

create index if not exists memberships_order_code_idx on public.memberships (order_code);
drop trigger if exists listing_number on public.listings;
create trigger listing_number before insert on public.listings for each row execute function _number_listing();
drop trigger if exists order_number on public.memberships;
create trigger order_number before insert on public.memberships for each row execute function _number_order();

do $do$
declare f record; d text;
begin
  for f in select * from (values
    ('my_subscriptions', $a$'txn_ref', m.txn_ref$a$, $b$'txn_ref', coalesce(m.order_code, m.txn_ref)$b$),
    ('my_subscriptions', $a$(select x.txn_ref from$a$, $b$(select coalesce(x.order_code, x.txn_ref) from$b$),
    ('my_listings', $a$'txn_ref', m.txn_ref$a$, $b$'txn_ref', coalesce(m.order_code, m.txn_ref)$b$),
    ('my_wallet', $a$'txn_ref', m.txn_ref$a$, $b$'txn_ref', coalesce(m.order_code, m.txn_ref)$b$),
    ('_order_obj', $a$'txn_ref', m.txn_ref$a$, $b$'txn_ref', coalesce(m.order_code, m.txn_ref)$b$),
    ('admin_memberships', $a$'txn_ref', m.txn_ref$a$, $b$'txn_ref', coalesce(m.order_code, m.txn_ref)$b$),
    ('admin_disputes', $a$'txn_ref', m.txn_ref$a$, $b$'txn_ref', coalesce(m.order_code, m.txn_ref)$b$),
    ('_receipt', $a$where txn_ref = p_ref and$a$, $b$where (txn_ref = p_ref or order_code = upper(p_ref)) and$b$),
    ('_receipt', $a$'txn_id', m.txn_ref$a$, $b$'txn_id', coalesce(m.order_code, m.txn_ref)$b$),
    ('admin_txn_search', $a$where txn_ref = v_ref or$a$, $b$where order_code = upper(v_ref) or txn_ref = v_ref or$b$),
    ('admin_order_chats', $a$coalesce(m.txn_ref, '')$a$, $b$coalesce(m.order_code, '') || ' ' || coalesce(m.txn_ref, '')$b$),
    ('_release', $a$coalesce(m.txn_ref, '')$a$, $b$coalesce(m.order_code, m.txn_ref, '')$b$),
    ('complete_order', $a$coalesce(m.txn_ref, '')$a$, $b$coalesce(m.order_code, m.txn_ref, '')$b$)
  ) v(fn, a, b) loop
    select pg_get_functiondef(p.oid) into strict d from pg_proc p join pg_namespace s on s.oid = p.pronamespace where s.nspname = 'public' and p.proname = f.fn;
    execute replace(d, f.a, f.b);
  end loop;
end $do$;
