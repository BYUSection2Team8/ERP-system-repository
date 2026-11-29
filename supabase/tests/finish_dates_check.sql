-- =============================================================================
-- finish_dates_check.sql — 027: BYU code at POS, earliest finish time,
-- parts-aware available dates. Everything is ROLLED BACK.
-- Success = "FINISH + DATES CHECKS PASSED".
--
-- Test product FDCHK-P: 2 per plate, 90 min print, 10 min assembly per plate,
-- production lead 2 days; BOM per plate: 50 g filament + 1 part.
-- 6 units = 3 plates on 4 printers -> 1 round: earliest finish = start + 90 + 3 x 10 = 120 min.
-- The part's supplier quotes 5 days; with no part in stock the product is
-- available today + 5 + 2 days; with an open PO expected in 3 days, today + 3 + 2.
-- =============================================================================
begin;

do $$
declare
  v_pf uuid := (select id from locations where code = 'PRINT_FARM');
  v_today date := (now() at time zone 'America/Denver')::date;
  v_start timestamptz := now() - interval '10 hours';
  fil uuid; part uuid; par uuid; s uuid; mo uuid; mo2 uuid; po uuid;
  q jsonb; i jsonb; v_ok boolean;
begin
  update settings set value = '4' where key = 'printer_count';

  -- ------------------------------------------------ BYU code at the counter
  q := quote_sales_order(jsonb_build_object('channel', 'pos', 'discount_type', 'promo', 'promo_code', ' Byu ',
         'lines', jsonb_build_array(jsonb_build_object('item_id', (select id from items where sku = 'KEY-BW'), 'qty', 2))));
  assert q->>'discount_type' = 'promo' and q->>'promo_code' = 'BYU'
     and (q->>'discount_pct')::numeric = setting_num('byu_discount_pct'), format('BYU code at POS: %s', q);

  -- ------------------------------------------------ test product and part
  insert into suppliers (name, quoted_lead_days, payment_terms, terms_days)
  values ('FDCHK Supplier', 5, 'Net 30', 30) returning id into s;
  insert into items (sku, barcode, name, item_type, category, uom, stocking_policy)
  values ('FDCHK-FIL', 'FDCHK-FIL', 'Finish test filament', 'purchased', 'filament', 'g', 'not_sold') returning id into fil;
  insert into items (sku, barcode, name, item_type, category, uom, stocking_policy)
  values ('FDCHK-PART', 'FDCHK-PART', 'Finish test part', 'purchased', 'component', 'ea', 'not_sold') returning id into part;
  insert into item_suppliers (item_id, supplier_id, purchase_uom, stock_per_purchase_unit, unit_cost, is_preferred)
  values (part, s, 'ea', 1, 0.50, true), (fil, s, 'spool', 1000, 20, true);
  insert into items (sku, barcode, name, item_type, category, uom, price, stocking_policy,
                     units_per_plate, print_minutes, assembly_minutes, lead_time_days)
  values ('FDCHK-P', 'FDCHK-P', 'Finish test product', 'finished', 'product', 'ea', 12, 'make_to_order', 2, 90, 10, 2)
  returning id into par;
  insert into boms (parent_item_id, component_item_id, qty_per_plate) values (par, fil, 50), (par, part, 1);
  perform receive_opening_inventory(fil, v_pf, 1000, 0.02);

  -- ------------------------------------------------ available dates
  i := (select info from available_date_breakdown(array[par]));
  assert i->>'kind' = 'make' and (i->>'date')::date = v_today + 7 and (i->>'wait_days')::int = 5
     and (i->>'print_days')::int = 2 and i->>'part' = 'Finish test part'
     and i->'part_info'->>'kind' = 'supplier_lead' and i->'part_info'->>'supplier' = 'FDCHK Supplier',
    format('missing part, supplier lead: %s', i);
  assert estimate_available_date(par) = v_today + 7, 'v_backorders / portal use the same date';
  assert (select available_date from portal_available_dates(array[par])) = v_today + 7, 'customer date';

  po := create_purchase_order(jsonb_build_object('supplier_id', s, 'lines',
          jsonb_build_array(jsonb_build_object('item_id', part, 'qty', 10))));
  update purchase_orders set expected_date = v_today + 3 where id = po;
  i := (select info from available_date_breakdown(array[par]));
  assert (i->>'date')::date = v_today + 5 and (i->>'wait_days')::int = 3 and i->'part_info'->>'kind' = 'on_order',
    format('part on order: %s', i);

  perform receive_purchase_order(po);
  i := (select info from available_date_breakdown(array[par]));
  assert (i->>'date')::date = v_today + 2 and (i->>'wait_days')::int = 0 and i->>'part' is null,
    format('parts on hand: production time only: %s', i);

  -- ------------------------------------------------ earliest finish time
  mo := create_production_order(par, 6);
  perform issue_production_order(mo, v_start);
  assert mo_estimated_finish(mo) = v_start + interval '120 minutes', format('earliest finish %s', mo_estimated_finish(mo));
  v_ok := false;
  begin perform complete_production_order(mo, 6, 0, null, v_start + interval '119 minutes');
  exception when others then v_ok := sqlerrm like 'Too soon%'; end;
  assert v_ok, 'one minute early is refused';
  assert (select status from production_orders where id = mo) = 'in_progress', 'still printing after the refusal';
  i := (select info from available_date_breakdown(array[par]));
  assert i->>'kind' = 'printing', format('printing now: %s', i);
  perform complete_production_order(mo, 6, 0, null, v_start + interval '120 minutes');
  assert (select status from production_orders where id = mo) = 'completed', 'on time is fine';

  -- A later finish (even in the future) is fine.
  mo := create_production_order(par, 2);
  perform issue_production_order(mo, now());
  perform complete_production_order(mo, 2, 0, null, now() + interval '3 hours');
  assert (select finished_at from production_orders where id = mo) > now(), 'future finish allowed';

  -- Failures and all-scrap completions may end early.
  mo := create_production_order(par, 2);
  perform issue_production_order(mo, now());
  perform complete_production_order(mo, 0, 2, 'SCRAP_WARPING', now());
  assert (select qty_scrap from production_orders where id = mo) = 2, 'all scrapped, early is fine';
  mo := create_production_order(par, 4);
  perform issue_production_order(mo, now());
  mo2 := report_print_failure(mo, 'SCRAP_WARPING', 2, now());
  assert (select qty_good || '/' || qty_scrap from production_orders where id = mo) = '2/2', 'report failure with 2 good, early';
  assert mo2 is not null, 'reprint created';
  v_ok := false;
  begin perform complete_production_order(mo2, 2, 0, null, now());
  exception when others then v_ok := sqlerrm like 'Too soon%'; end;
  assert v_ok, 'the reprint follows the normal rule again';
end $$;

do $$ begin raise notice 'FINISH + DATES CHECKS PASSED'; end $$;
rollback;
