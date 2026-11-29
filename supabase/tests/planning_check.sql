-- =============================================================================
-- planning_check.sql — 028: ordering cost per supplier, MRP in daily / weekly
-- periods with forecast, auto-reorder drafts. Everything is ROLLED BACK.
-- Success = "PLANNING CHECKS PASSED".
--
-- Window = last 10 days. PLCHK-PART (bought from PLCHK Supplier) sells 2 on 5
-- of the 10 days; PLCHK-P (made, BOM = 1 part) sells 3 on 5 days -> forecast
-- 15 / 10 = 1.5 a day. An order for 5 PLCHK-P is needed in 3 days.
--   EOQ = sqrt(2 D S / H): the supplier's $60 instead of the default $15 -> 2x.
-- =============================================================================
begin;

do $$
declare
  v_cp uuid := (select id from locations where code = 'CAMPUS');
  v_today date := (now() at time zone 'America/Denver')::date;
  v_w0 date := date_trunc('week', (now() at time zone 'America/Denver')::date::timestamp)::date;
  v_cust uuid := (select id from customers where state is not null order by created_at limit 1);
  part uuid; par uuid; s uuid; so uuid;
  e1 numeric; e2 numeric; k int; n int;
  r record;
begin
  update settings set value = '10' where key = 'demand_history_days';
  update settings set value = '15' where key = 'ordering_cost';
  update settings set value = 'false' where key = 'auto_reorder';

  insert into suppliers (name, quoted_lead_days, payment_terms, terms_days)
  values ('PLCHK Supplier', 4, 'Net 30', 30) returning id into s;
  insert into items (sku, barcode, name, item_type, category, uom, price, stocking_policy)
  values ('PLCHK-PART', 'PLCHK-PART', 'Planning test part', 'purchased', 'component', 'ea', 1, 'not_sold')
  returning id into part;
  insert into item_suppliers (item_id, supplier_id, purchase_uom, stock_per_purchase_unit, unit_cost, is_preferred)
  values (part, s, 'ea', 1, 0.50, true);
  insert into items (sku, barcode, name, item_type, category, uom, price, stocking_policy, units_per_plate, print_minutes, lead_time_days)
  values ('PLCHK-P', 'PLCHK-P', 'Planning test product', 'finished', 'product', 'ea', 9, 'make_to_order', 1, 30, 1)
  returning id into par;
  insert into boms (parent_item_id, component_item_id, qty_per_plate) values (par, part, 1);

  perform receive_opening_inventory(part, v_cp, 30, 0.50, ((v_today - 15)::timestamp + interval '9 hours') at time zone 'America/Denver');
  perform receive_opening_inventory(par, v_cp, 50, 3.00, ((v_today - 15)::timestamp + interval '9 hours') at time zone 'America/Denver');
  for k in 1 .. 5 loop
    perform pos_sale(jsonb_build_object('order_date', ((v_today - 2 * k)::timestamp + interval '12 hours') at time zone 'America/Denver',
      'lines', jsonb_build_array(jsonb_build_object('item_id', part, 'qty', 2), jsonb_build_object('item_id', par, 'qty', 3))));
  end loop;

  -- ------------------------------------------------ 1) ordering cost per supplier
  select * into r from v_reorder_plan where item_id = part;
  assert r.order_cost = 15 and r.order_cost_source = 'default', format('default S: %s %s', r.order_cost, r.order_cost_source);
  e1 := r.eoq;
  update suppliers set ordering_cost = 60 where id = s;
  select * into r from v_reorder_plan where item_id = part;
  assert r.order_cost = 60 and r.order_cost_source = 'supplier', format('supplier S: %s %s', r.order_cost, r.order_cost_source);
  e2 := r.eoq;
  assert abs(e2 - 2 * e1) <= 0.02, format('4x the ordering cost doubles EOQ: %s -> %s', e1, e2);
  -- (Reorder planning lists stocked made items only; PLCHK-P is made to order.)
  assert (select order_cost_source from v_reorder_plan where sku = 'DRG-RED') = 'setup', 'made items use the setup cost';

  -- ------------------------------------------------ 2) MRP periods and forecast
  so := create_sales_order(jsonb_build_object('customer_id', v_cust, 'need_date', v_today + 3,
          'lines', jsonb_build_array(jsonb_build_object('item_id', par, 'qty', 5))));

  select * into r from mrp_parent_buckets(28, 1, false) where item_id = par and period_no = 3;
  assert r.period_start = v_today + 3 and r.order_demand = 5 and r.gross_demand = 5 and r.forecast_demand = 0,
    format('daily: order lands on day 3: %s', r);
  assert (select gross_demand from mrp_parent_buckets(28, 1, false) where item_id = par and period_no = 1) = 0, 'no forecast: day 1 empty';
  select * into r from mrp_parent_buckets(4, 7, false) where item_id = par and period_no = (v_today + 3 - v_w0) / 7;
  assert r.gross_demand = 5 and r.period_start = v_w0 + 7 * ((v_today + 3 - v_w0) / 7), format('weekly: %s', r);
  assert (select sum(gross_demand) from mrp_parent_plan(4) where item_id = par) = 5, 'old weekly function unchanged';

  select * into r from mrp_parent_buckets(28, 1, true) where item_id = par and period_no = 1;
  assert r.forecast_demand = 1.5 and r.order_demand = 0 and r.gross_demand = 1.5, format('forecast 1.5 a day: %s', r);
  select * into r from mrp_parent_buckets(28, 1, true) where item_id = par and period_no = 3;
  assert r.gross_demand = 5, format('orders win when larger than the forecast: %s', r);
  assert (select sum(gross_demand) from mrp_parent_buckets(28, 1, true) where item_id = par) = 5 + 27 * 1.5,
    'forecast every other day';

  -- ------------------------------------------------ 3) auto-reorder drafts
  perform pos_sale(jsonb_build_object('lines', jsonb_build_array(jsonb_build_object('item_id', part, 'qty', 19))));
  select * into r from v_reorder_plan where item_id = part;
  assert r.below_reorder_point and r.suggested_units > 0, format('part at its reorder point: position %s, ROP %s', r.position, r.reorder_point);
  assert auto_reorder() = 0, 'setting off: nothing created';
  update settings set value = 'true' where key = 'auto_reorder';
  perform auto_reorder();
  select count(*), max(l.qty_ordered) into n, e1
    from purchase_order_lines l join purchase_orders po on po.id = l.po_id
   where l.item_id = part and po.status = 'draft' and po.supplier_id = s and po.source = 'reorder';
  assert n = 1 and e1 = r.suggested_units, format('one draft with the suggested quantity: %s x %s', n, e1);
  perform auto_reorder();
  assert (select count(*) from purchase_order_lines l join purchase_orders po on po.id = l.po_id
           where l.item_id = part and po.status = 'draft') = 1, 'a second run does not draft it again';
  assert (select count(*) from purchase_orders where supplier_id = s and status <> 'draft') = 0, 'nothing was sent';
end $$;

do $$ begin raise notice 'PLANNING CHECKS PASSED'; end $$;
rollback;
