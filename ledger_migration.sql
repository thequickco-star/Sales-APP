-- Party ledger: old (opening) balance per clinic + search by party in admin.
-- Ledger balance of a party = opening_balance + unpaid balance of its live Credit / COD orders.

create table if not exists so_parties (
  party_key text primary key,
  name text not null,
  phone text,
  opening_balance numeric not null default 0,
  updated_at timestamptz not null default now(),
  updated_by text
);
alter table so_parties enable row level security;   -- reached only through the functions below

alter table so_orders add column if not exists old_balance numeric;   -- old balance entered at checkout (snapshot)

create or replace function so__pkey(p_name text) returns text language sql immutable as $$
  select lower(regexp_replace(btrim(coalesce(p_name, '')), '\s+', ' ', 'g'))
$$;

create index if not exists so_orders_pkey_idx on so_orders (so__pkey(clinic_name));

-- unpaid amount on a party's live credit / COD orders (optionally leaving one order out)
create or replace function so__party_due(p_key text, p_exclude bigint default null) returns numeric
language sql stable security definer set search_path to 'public', 'extensions' as $$
  select coalesce(sum(greatest(total_value - coalesce(amount_paid, 0), 0)), 0)
    from so_orders
   where so__pkey(clinic_name) = p_key and status not in ('Deleted', 'Cancelled')
     and payment_status in ('Credit', 'COD') and (p_exclude is null or id <> p_exclude)
$$;

-- salesperson: current ledger balance of a clinic (shown at checkout)
create or replace function rep_party_balance(p_token uuid, p_name text) returns json
language plpgsql security definer set search_path to 'public', 'extensions' as $$
declare v_key text := so__pkey(p_name); v_open numeric; v_known boolean;
begin
  perform so__rep(p_token);
  select opening_balance into v_open from so_parties where party_key = v_key;
  v_known := found or exists (select 1 from so_orders where so__pkey(clinic_name) = v_key and status <> 'Deleted');
  return json_build_object('known', v_known, 'opening', coalesce(v_open, 0), 'due', so__party_due(v_key),
                           'balance', coalesce(v_open, 0) + so__party_due(v_key));
end $$;

-- order submit: same as before, plus the old balance updates the party's opening balance
create or replace function public.rep_submit_order(p_token uuid, p_order jsonb)
 returns json language plpgsql security definer set search_path to 'public', 'extensions' as $function$
declare
  v_rep uuid := so__rep(p_token);
  v_id bigint;
  v_visit uuid := (p_order->>'visit_id')::uuid;
  v_old numeric := nullif(p_order->>'old_balance', '')::numeric;
  v_key text := so__pkey(p_order->>'clinic_name');
begin
  select id into v_id from so_orders where client_id = (p_order->>'client_id')::uuid;
  if v_id is not null then return json_build_object('order_id', v_id, 'duplicate', true); end if;

  if jsonb_array_length(coalesce(p_order->'items', '[]'::jsonb)) = 0 then raise exception 'Order has no items'; end if;
  if exists (select 1 from jsonb_array_elements(p_order->'items') i
              where coalesce((i->>'qty')::numeric, 0) <= 0 or coalesce((i->>'price')::numeric, 0) <= 0) then
    raise exception 'Every item needs a quantity and a price';
  end if;
  if v_old is not null and v_old < 0 then raise exception 'Old balance cannot be negative'; end if;

  insert into so_visits (id, rep_id, clinic_name, phone, area, started_at, status)
  values (v_visit, v_rep, btrim(p_order->>'clinic_name'), p_order->>'phone', p_order->>'area',
          coalesce((p_order->>'visit_started_at')::timestamptz, now()), 'ordered')
  on conflict (id) do update set status = 'ordered' where so_visits.rep_id = v_rep;

  insert into so_orders (client_id, visit_id, rep_id, clinic_name, phone, area, remarks, created_at, old_balance)
  values ((p_order->>'client_id')::uuid, v_visit, v_rep, btrim(p_order->>'clinic_name'), p_order->>'phone',
          p_order->>'area', nullif(btrim(coalesce(p_order->>'remarks', '')), ''),
          coalesce((p_order->>'created_at')::timestamptz, now()), v_old)
  returning id into v_id;

  perform so__write_items(v_id, p_order->'items');
  perform so__set_payment(v_id, p_order->'payment'->>'status', p_order->'payment'->>'mode',
                          (p_order->'payment'->>'credit_days')::int, 'salesperson',
                          (p_order->'payment'->>'amount')::numeric, null, 'order');

  -- old balance = what the clinic owed before this order; opening = that minus what the app already shows as due
  if v_old is not null then
    insert into so_parties (party_key, name, phone, opening_balance, updated_at, updated_by)
    values (v_key, btrim(p_order->>'clinic_name'), nullif(p_order->>'phone', ''), v_old - so__party_due(v_key, v_id), now(),
            (select name from so_reps where id = v_rep))
    on conflict (party_key) do update set opening_balance = excluded.opening_balance, name = excluded.name,
           phone = coalesce(excluded.phone, so_parties.phone), updated_at = now(), updated_by = excluded.updated_by;
  end if;
  return json_build_object('order_id', v_id, 'duplicate', false);
end $function$;

-- order object for admin, now with the old balance snapshot
create or replace function public.so__order_obj(p_id bigint)
 returns json language sql security definer set search_path to 'public', 'extensions' as $function$
  select json_build_object('id', o.id, 'client_id', o.client_id, 'rep_id', o.rep_id, 'rep', r.name,
    'clinic_name', o.clinic_name, 'phone', o.phone, 'area', o.area, 'item_count', o.item_count,
    'total_qty', o.total_qty, 'total_value', o.total_value, 'status', o.status,
    'remarks', o.remarks, 'created_at', o.created_at, 'updated_at', o.updated_at, 'edit_count', o.edit_count,
    'payment_status', o.payment_status, 'payment_mode', o.payment_mode, 'credit_days', o.credit_days,
    'due_date', o.due_date, 'paid_at', o.paid_at, 'paid_by', o.paid_by, 'amount_paid', o.amount_paid,
    'old_balance', o.old_balance,
    'paid_at_order', (select coalesce(sum(amount), 0) from so_payments where order_id = o.id and source = 'order'),
    'payments', (select json_agg(json_build_object('amount', amount, 'mode', mode, 'source', source, 'paid_by', paid_by,
                 'paid_at', paid_at) order by paid_at, id) from so_payments where order_id = o.id),
    'items', (select json_agg(json_build_object('code', product_code, 'name', product_name,
              'brand', brand, 'category', category, 'pack', pack, 'mrp', mrp, 'qty', qty,
              'price', price, 'line_total', line_total, 'note', note) order by id)
              from so_order_items where order_id = o.id))
  from so_orders o join so_reps r on r.id = o.rep_id where o.id = p_id;
$function$;

-- admin: every party with its ledger
create or replace function admin_parties(p_token uuid) returns json
language plpgsql security definer set search_path to 'public', 'extensions' as $$
begin
  perform so__admin(p_token);
  return (select coalesce(json_agg(x order by x.balance desc, x.name), '[]'::json) from (
    select k.party_key as key,
           coalesce((select o.clinic_name from so_orders o where so__pkey(o.clinic_name) = k.party_key order by o.created_at desc limit 1), p.name) as name,
           coalesce((select o.phone from so_orders o where so__pkey(o.clinic_name) = k.party_key and coalesce(o.phone, '') <> '' order by o.created_at desc limit 1), p.phone) as phone,
           (select o.area from so_orders o where so__pkey(o.clinic_name) = k.party_key and coalesce(o.area, '') <> '' order by o.created_at desc limit 1) as area,
           coalesce(p.opening_balance, 0) as opening,
           s.orders, s.billed, s.paid, s.due, s.last_at,
           coalesce(p.opening_balance, 0) + coalesce(s.due, 0) as balance
      from (select party_key from so_parties union select so__pkey(clinic_name) from so_orders where status <> 'Deleted') k
      left join so_parties p on p.party_key = k.party_key
      left join lateral (
        select count(*) as orders, coalesce(sum(total_value), 0) as billed, coalesce(sum(amount_paid), 0) as paid,
               coalesce(sum(case when payment_status in ('Credit', 'COD') then greatest(total_value - coalesce(amount_paid, 0), 0) end), 0) as due,
               max(created_at) as last_at
          from so_orders o where so__pkey(o.clinic_name) = k.party_key and o.status not in ('Deleted', 'Cancelled')) s on true
     where k.party_key <> '') x);
end $$;

-- admin: one party's orders (all dates)
create or replace function admin_party(p_token uuid, p_key text) returns json
language plpgsql security definer set search_path to 'public', 'extensions' as $$
begin
  perform so__admin(p_token);
  return json_build_object(
    'opening', coalesce((select opening_balance from so_parties where party_key = p_key), 0),
    'opening_updated_at', (select updated_at from so_parties where party_key = p_key),
    'opening_updated_by', (select updated_by from so_parties where party_key = p_key),
    'orders', (select coalesce(json_agg(so__order_obj(o.id) order by o.created_at desc), '[]'::json)
                 from so_orders o where so__pkey(o.clinic_name) = p_key and o.status <> 'Deleted'));
end $$;

-- admin: set / correct a party's opening (old) balance
create or replace function admin_set_opening(p_token uuid, p_key text, p_name text, p_amount numeric) returns json
language plpgsql security definer set search_path to 'public', 'extensions' as $$
begin
  perform so__admin(p_token);
  if p_amount is null then raise exception 'Enter the old balance'; end if;
  insert into so_parties (party_key, name, opening_balance, updated_at, updated_by)
  values (p_key, btrim(p_name), p_amount, now(), 'office')
  on conflict (party_key) do update set opening_balance = excluded.opening_balance, updated_at = now(), updated_by = 'office';
  return json_build_object('ok', true);
end $$;

grant execute on function rep_party_balance(uuid, text), admin_parties(uuid), admin_party(uuid, text), admin_set_opening(uuid, text, text, numeric) to anon, authenticated;
revoke execute on function so__party_due(text, bigint) from anon, authenticated, public;
