-- =============================================================================
-- lead_time_check.sql — total lead time for a quantity (034). ROLLED BACK.
-- Success = "LEAD TIME CHECKS PASSED".
--   * more Temples than LED tealights on hand -> the LED tealight is listed as
--     short (need / have) and the date waits for it, then adds production
--   * 1 Temple with LEDs on hand -> the LED tealight is not short
--   * many plates take longer than the lead time (spread over the printers)
--   * finished stock that covers the order -> in stock today
--   * staff can call it; customers cannot
-- =============================================================================
begin;

do $$
declare
  v_today date := (now() at time zone public.setting_text('time_zone'))::date;
  tmp  uuid;
  led  uuid := (select id from items where sku = 'CMP-LED');
  have numeric;
  r    jsonb;
  p    jsonb;
  pr   int := greatest(coalesce(public.setting_num('printer_count'), 1), 1)::int;
  pm   numeric;
  fg   uuid;
  fgq  numeric;
begin
  select i.id, i.print_minutes into tmp, pm from items i
   where i.product_family = 'Temple LED Tealight' and i.is_active order by i.sku limit 1;
  assert tmp is not null and led is not null, 'a Temple and the LED tealight exist';
  -- Make sure there is at least one LED on hand for the "1 Temple" case.
  insert into inventory_txn (txn_at, item_id, location_id, qty, unit_cost, source_type, note)
  values (now(), led, (select id from locations where code = 'PRINT_FARM'), 5, 0.40, 'adjustment', 'lead_time_check');
  select coalesce(sum(t.qty), 0) into have from inventory_txn t join locations l on l.id = t.location_id
   where t.item_id = led and l.is_sellable;

  -- More Temples than LEDs: the LED tealight is short.
  r := lead_time_for_qty(tmp, have + 5, true);
  assert r->>'kind' = 'make', format('made item: %s', r);
  select x into p from jsonb_array_elements(r->'parts') x where x->>'name' = 'LED tealight';
  assert p is not null, format('LED tealight listed as short: %s', r);
  assert (p->>'need')::numeric = have + 5 and (p->>'have')::numeric = have and (p->>'short')::numeric = 5,
    format('need / have / short: %s', p);
  assert (r->>'wait_days')::int >= (p->>'date')::date - v_today, 'waits at least for the LED tealight';
  assert (r->>'date')::date = v_today + greatest((r->>'wait_days')::int, coalesce((r->>'queue_days')::int, 0)) + (r->>'print_days')::int,
    'date = today + max(wait, printer queue) + production';

  -- One Temple: one LED is enough.
  r := lead_time_for_qty(tmp, 1, true);
  assert not exists (select 1 from jsonb_array_elements(r->'parts') x where x->>'name' = 'LED tealight'),
    format('1 Temple: LED not short: %s', r);

  -- Many plates: production takes longer than the item's lead time.
  r := lead_time_for_qty(tmp, 400, true);
  assert (r->>'print_days')::int = greatest(coalesce((select lead_time_days from items where id = tmp), 2),
                                            ceil(ceil(400.0 / pr) * coalesce(pm, 60) / 1440.0)::int),
    format('400 Temples print days: %s', r->>'print_days');

  -- A stocked product with finished units on hand: in stock today.
  select t.item_id, sum(t.qty) into fg, fgq from inventory_txn t
    join locations l on l.id = t.location_id join items i on i.id = t.item_id
   where l.is_sellable and i.item_type = 'finished'
   group by t.item_id having sum(t.qty) >= 1 order by sum(t.qty) desc limit 1;
  if fg is not null then
    r := lead_time_for_qty(fg, 1, false);
    assert r->>'kind' = 'in_stock' and (r->>'date')::date = v_today, format('in stock: %s', r);
  end if;
end $$;

-- Staff can call it (the order screens run as the signed-in user).
insert into auth.users (id, email) values ('00000000-0000-0000-0000-0000000000d3', 'lead.staff@example.com');
update profiles set role = 'staff' where id = '00000000-0000-0000-0000-0000000000d3';
insert into auth.users (id, email) values ('00000000-0000-0000-0000-0000000000d4', 'lead.customer@example.com');
set local role authenticated;
select set_config('request.jwt.claims', '{"sub":"00000000-0000-0000-0000-0000000000d3","role":"authenticated"}', true);
do $$
begin
  assert lead_time_for_qty((select id from items where sku = 'DRG-RED'), 3) is not null, 'staff can call lead_time_for_qty';
end $$;
select set_config('request.jwt.claims', '{"sub":"00000000-0000-0000-0000-0000000000d4","role":"authenticated"}', true);
do $$
declare v_ok boolean := false;
begin
  begin perform lead_time_for_qty((select id from items where sku = 'DRG-RED'), 3);
  exception when insufficient_privilege then v_ok := true; end;
  assert v_ok, 'customers cannot see part and supplier details';
end $$;
reset role;

do $$ begin raise notice 'LEAD TIME CHECKS PASSED'; end $$;
rollback;
