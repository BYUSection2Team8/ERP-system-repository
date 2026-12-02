-- =============================================================================
-- promised_dates_check.sql — we promise the ready date (036, 037, 038). ROLLED BACK.
-- Success = "PROMISED DATES CHECKS PASSED".
--   * printer queue: more planned plates push the date out (queue_days)
--   * shipped: arrive_date = ship date + 1 + transit days; pickup has none
--   * portal: 500 of a printed item is promised later than 1; the quote's
--     need_date is the latest line date; a date the customer sends is ignored
--     and the saved order keeps the promise
--   * staff: an order without a need date gets the promise; one that is sent wins
--   * MRP: start-by = need date - printing time for the planned plates (big runs start earlier)
--   * 037: a promised order is backordered even when the queue pushes it out; a chosen far-out date is not
--   * 038: a custom print order (ready date from the quote) is promised, backordered and tracks as queued
-- =============================================================================
begin;

-- Clear the printer queue so the numbers are predictable.
update production_orders set status = 'cancelled' where status in ('planned', 'in_progress');

do $$
declare
  v_today date := (now() at time zone public.setting_text('time_zone'))::date;
  drg  uuid := (select id from items where sku = 'DRG-RED');
  pr   int := greatest(coalesce(public.setting_num('printer_count'), 1), 1)::int;
  pm   numeric := (select print_minutes from items where sku = 'DRG-RED');
  r0   jsonb;
  r1   jsonb;
begin
  r0 := _lead_time_for_qty(drg, 1, true);
  assert (r0->>'queue_days')::int = 0, format('empty queue: %s', r0);
  -- A week of planned plates on every printer.
  insert into production_orders (item_id, qty_planned, plates, location_id, output_location_id, status)
  values (drg, 1, ceil(7 * 1440 * pr / pm)::int, (select id from locations where code = 'PRINT_FARM'),
          (select id from locations where code = 'PRINT_FARM'), 'planned');
  r1 := _lead_time_for_qty(drg, 1, true);
  assert (r1->>'queue_days')::int >= 7, format('a week of queue: %s', r1);
  assert (r1->>'date')::date = v_today + greatest((r1->>'wait_days')::int, (r1->>'queue_days')::int) + (r1->>'print_days')::int,
    format('date = today + max(wait, queue) + printing: %s', r1);
  assert (r1->>'date')::date > (r0->>'date')::date, 'the queue pushes the date out';
end $$;

update production_orders set status = 'cancelled' where status = 'planned';

insert into customers (name, state, email) values ('Promise Test', 'UT', 'promise.test@example.com');
insert into auth.users (id, email) values ('00000000-0000-0000-0000-0000000000e8', 'promise.test@example.com');

set local role authenticated;
select set_config('request.jwt.claims', '{"sub":"00000000-0000-0000-0000-0000000000e8","role":"authenticated"}', true);

do $$
declare
  v_today date := current_date;  -- customers cannot call _local_date; any future date works below
  v_cp  uuid := (select id from locations where code = 'CAMPUS');
  drg   uuid := (select id from items where sku = 'DRG-RED');
  q1    jsonb;
  q500  jsonb;
  qs    jsonb;
  so    uuid;
begin
  q1   := portal_quote_order(jsonb_build_object('location_id', v_cp, 'lines', jsonb_build_array(jsonb_build_object('item_id', drg, 'qty', 1))));
  q500 := portal_quote_order(jsonb_build_object('location_id', v_cp, 'lines', jsonb_build_array(jsonb_build_object('item_id', drg, 'qty', 500))));
  assert jsonb_array_length(q500->'promise') = 1, format('one promise line: %s', q500->'promise');
  assert (q500->>'need_date')::date = (q500->'promise'->0->>'date')::date, 'need_date = the latest line date';
  assert q500->'arrive_date' = 'null'::jsonb, 'pickup: no arrival date';
  qs := portal_quote_order(jsonb_build_object('fulfillment_method', 'ship', 'lines', jsonb_build_array(jsonb_build_object('item_id', drg, 'qty', 500))));
  assert (qs->>'arrive_date')::date = (qs->>'need_date')::date + 1 + (select value::numeric::int from settings where key = 'transit_days_estimate'),
    format('ship: arrives = ship date + 1 + transit: %s / %s', qs->>'need_date', qs->>'arrive_date');
  assert (q500->>'need_date')::date > (q1->>'need_date')::date,
    format('500 Dragons take longer than 1: %s vs %s', q500->>'need_date', q1->>'need_date');
  assert (q500->'promise'->0->>'plates')::int >= 1 and not (q500->'promise'->0 ? 'parts'),
    'customers see plates and days, not part names';

  -- A need-by date the customer sends is ignored; the promise is saved.
  so := portal_place_order(jsonb_build_object('location_id', v_cp, 'need_date', (v_today + 60)::text,
          'lines', jsonb_build_array(jsonb_build_object('item_id', drg, 'qty', 500))));
  assert (select need_date from sales_orders where id = so) = (q500->>'need_date')::date,
    format('saved promise %s, expected %s', (select need_date from sales_orders where id = so), q500->>'need_date');
end $$;
reset role;
-- Back to no login (trusted), as the other checks run staff steps.
select set_config('request.jwt.claims', '', true);

-- Staff: no need date -> the promise; a need date that is sent wins.
do $$
declare
  v_today date := public._local_date(now());
  cust uuid := (select id from customers where email = 'promise.test@example.com');
  drg  uuid := (select id from items where sku = 'DRG-RED');
  lines jsonb := jsonb_build_array(jsonb_build_object('item_id', drg, 'qty', 500));
  q    jsonb;
  so   uuid;
begin
  q  := quote_sales_order(jsonb_build_object('customer_id', cust, 'fulfillment_method', 'ship', 'ship_state', 'UT', 'lines', lines));
  so := create_sales_order(jsonb_build_object('customer_id', cust, 'fulfillment_method', 'ship', 'ship_state', 'UT', 'lines', lines));
  assert (select need_date from sales_orders where id = so) = (q->>'need_date')::date and (q->>'need_date')::date > v_today,
    format('staff promise: %s', q->>'need_date');
  so := create_sales_order(jsonb_build_object('customer_id', cust, 'fulfillment_method', 'ship', 'ship_state', 'UT',
          'need_date', (v_today + 90)::text, 'lines', lines));
  assert (select need_date from sales_orders where id = so) = v_today + 90, 'a need date that is sent wins';
end $$;

-- MRP: a big run starts earlier than the item's lead time (printing time for its plates).
do $$
declare
  drg uuid := (select id from items where sku = 'DRG-RED');
  i   items%rowtype;
  b   record;
begin
  select * into i from items where id = drg;
  select * into b from mrp_parent_buckets(8, 7, false) x where x.item_id = drg and x.planned_plates > 0
   order by x.planned_plates desc limit 1;
  assert b.item_id is not null, '500-Dragon orders need planned plates';
  assert b.lead_days = _mrp_lead(coalesce(i.lead_time_days, 0), b.planned_plates, i.print_minutes)
     and b.start_by = b.need_date - b.lead_days, format('MRP lead = printing time: %s', row_to_json(b));
  assert b.lead_days > coalesce(i.lead_time_days, 0), format('%s plates take longer than %s days', b.planned_plates, i.lead_time_days);
end $$;

-- 037: with a busy printer queue the promise is past the backorder window, but a
-- promised order is still due: it shows as backordered and counts as committed.
do $$
declare
  cust uuid := (select id from customers where email = 'promise.test@example.com');
  air  uuid := (select id from items where sku = 'AIR-MC');
  pr   int := greatest(coalesce(public.setting_num('printer_count'), 1), 1)::int;
  so   uuid;
begin
  -- Out of stock everywhere, and a month of planned plates on every printer.
  insert into inventory_txn (txn_at, item_id, location_id, qty, unit_cost, source_type, note)
  select now(), air, x.location_id, -x.q, 0, 'adjustment', 'promised_dates_check'
    from (select location_id, sum(qty) as q from inventory_txn where item_id = air group by location_id having sum(qty) > 0) x;
  insert into production_orders (item_id, qty_planned, plates, location_id, output_location_id, status)
  values ((select id from items where sku = 'DRG-RED'), 1, ceil(30 * 1440 * pr / 69.0)::int,
          (select id from locations where code = 'PRINT_FARM'), (select id from locations where code = 'PRINT_FARM'), 'planned');

  so := create_sales_order(jsonb_build_object('customer_id', cust, 'fulfillment_method', 'ship', 'ship_state', 'UT',
          'lines', jsonb_build_array(jsonb_build_object('item_id', air, 'qty', 1))));
  assert (select need_date_promised from sales_orders where id = so), 'marked as a promised date';
  assert (select need_date from sales_orders where id = so) > current_date + 10,
    format('the queue pushes the promise out: %s', (select need_date from sales_orders where id = so));
  assert (select qty_backordered from v_backorders where so_id = so) = 1, 'a promised order is backordered even when far out';

  -- A need date someone chose keeps the 031 rule (far out = not due yet).
  so := create_sales_order(jsonb_build_object('customer_id', cust, 'fulfillment_method', 'ship', 'ship_state', 'UT',
          'need_date', (current_date + 90)::text, 'lines', jsonb_build_array(jsonb_build_object('item_id', air, 'qty', 1))));
  assert not (select need_date_promised from sales_orders where id = so), 'a chosen date is not a promise';
  assert not exists (select 1 from v_backorders where so_id = so), 'a chosen far-out date is not due yet';

  -- 038: a custom print order's ready date is a promise too (the month of queue above is still planned).
  so := create_custom_print_order(jsonb_build_object('customer_id', cust, 'name', 'Promise lamp', 'print_hours', 2,
          'grams', 50, 'color', 'blue', 'assembly_minutes', 10, 'qty', 2, 'fulfillment_method', 'pickup'));
  assert (select need_date_promised from sales_orders where id = so), 'custom order marked as promised';
  assert (select need_date from sales_orders where id = so) > current_date + 10,
    format('the queue pushes the custom ready date out: %s', (select need_date from sales_orders where id = so));
  assert (select sum(qty_backordered) from v_backorders where so_id = so) = 2, 'custom order is backordered';
  assert track_order((select tracking_token from sales_orders where id = so))->>'stage' = 'queued', 'custom order tracks as queued';
end $$;

do $$ begin raise notice 'PROMISED DATES CHECKS PASSED'; end $$;
rollback;
