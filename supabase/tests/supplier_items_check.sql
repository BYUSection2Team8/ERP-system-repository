-- =============================================================================
-- supplier_items_check.sql — 026: "Other" needs a note, supplier price lists,
-- and purchase-order expected dates. Everything is ROLLED BACK.
-- Success = "SUPPLIER ITEM CHECKS PASSED".
-- =============================================================================
begin;

do $$
declare
  v_cp uuid := (select id from locations where code = 'CAMPUS');
  v_today date := (now() at time zone 'America/Denver')::date;
  it uuid; fg uuid; s1 uuid; s2 uuid; po uuid; po2 uuid;
  v_ok boolean;
  r record;
begin
  insert into items (sku, barcode, name, item_type, category, uom, stocking_policy)
  values ('SICHK-PART', 'SICHK-PART', 'Supplier item test part', 'purchased', 'component', 'ea', 'not_sold')
  returning id into it;
  insert into items (sku, barcode, name, item_type, category, uom, price, stocking_policy)
  values ('SICHK-FG', 'SICHK-FG', 'Supplier item test product', 'finished', 'product', 'ea', 5, 'stock')
  returning id into fg;
  insert into suppliers (name, quoted_lead_days, payment_terms, terms_days)
  values ('SICHK One', 3, 'Net 30', 30) returning id into s1;
  insert into suppliers (name, quoted_lead_days, payment_terms, terms_days)
  values ('SICHK Two', 5, 'Net 30', 30) returning id into s2;

  -- "Other" needs a note.
  perform receive_opening_inventory(it, v_cp, 10, 1.00);
  v_ok := false;
  begin perform adjust_inventory(it, v_cp, -1, 'ADJ_OTHER', '  ');
  exception when others then v_ok := sqlerrm like '%Add a note%'; end;
  assert v_ok, 'Other without a note is refused';
  perform adjust_inventory(it, v_cp, -1, 'ADJ_OTHER', 'given away at a booth');
  perform count_inventory(it, v_cp, 8, 'ADJ_OTHER', 'one more missing');
  assert (select sum(qty) from inventory_txn where item_id = it) = 8, 'two Other movements posted';

  -- The first supplier of an item becomes preferred.
  perform save_supplier_item(jsonb_build_object('supplier_id', s1, 'item_id', it, 'unit_cost', 2,
            'purchase_uom', 'Box', 'stock_per_purchase_unit', 10));
  assert (select is_preferred and purchase_uom = 'box' from item_suppliers where supplier_id = s1 and item_id = it), 'first is preferred';
  assert (select preferred_supplier_id from items where id = it) = s1, 'item points at supplier one';

  -- A second one is not, until asked; then the first loses the preference.
  perform save_supplier_item(jsonb_build_object('supplier_id', s2, 'item_id', it, 'unit_cost', 1,
            'purchase_uom', 'ea', 'stock_per_purchase_unit', 1, 'lead_time_days', 9));
  assert (select not is_preferred from item_suppliers where supplier_id = s2 and item_id = it), 'second is not preferred';
  perform save_supplier_item(jsonb_build_object('supplier_id', s2, 'item_id', it, 'unit_cost', 1.5,
            'purchase_uom', 'ea', 'stock_per_purchase_unit', 1, 'lead_time_days', 9, 'is_preferred', true));
  assert (select count(*) from item_suppliers where item_id = it and is_preferred) = 1, 'exactly one preferred';
  assert (select preferred_supplier_id from items where id = it) = s2, 'item points at supplier two';
  assert (select unit_cost from item_suppliers where supplier_id = s2 and item_id = it) = 1.5, 'price updated';

  -- Bad input.
  v_ok := false;
  begin perform save_supplier_item(jsonb_build_object('supplier_id', s1, 'item_id', fg, 'unit_cost', 1,
                  'purchase_uom', 'ea', 'stock_per_purchase_unit', 1));
  exception when others then v_ok := sqlerrm like '%purchased item%'; end;
  assert v_ok, 'finished goods cannot be listed';
  v_ok := false;
  begin perform save_supplier_item(jsonb_build_object('supplier_id', s1, 'item_id', it, 'unit_cost', -1,
                  'purchase_uom', 'ea', 'stock_per_purchase_unit', 1));
  exception when others then v_ok := sqlerrm like '%zero or more%'; end;
  assert v_ok, 'negative price refused';

  -- Expected date: the item's lead time from this supplier, else the quoted one.
  po := create_purchase_order(jsonb_build_object('supplier_id', s2, 'lines',
          jsonb_build_array(jsonb_build_object('item_id', it, 'qty', 5))));
  select * into r from purchase_orders where id = po;
  assert r.lead_days = 9 and r.expected_date = v_today + 9, format('item lead time: %s %s', r.lead_days, r.expected_date);
  po2 := create_purchase_order(jsonb_build_object('supplier_id', s1, 'lines',
          jsonb_build_array(jsonb_build_object('item_id', it, 'qty', 1))));
  select * into r from purchase_orders where id = po2;
  assert r.lead_days = 3 and r.expected_date = v_today + 3, format('quoted lead time: %s %s', r.lead_days, r.expected_date);

  -- Removing the preferred row hands the preference to what is left.
  perform remove_supplier_item(s2, it);
  assert (select is_preferred from item_suppliers where supplier_id = s1 and item_id = it), 'preference moved back';
  assert (select preferred_supplier_id from items where id = it) = s1, 'item follows';
  perform remove_supplier_item(s1, it);
  assert (select preferred_supplier_id from items where id = it) is null, 'no supplier left';
  assert (select count(*) from purchase_orders where id in (po, po2)) = 2, 'past orders stay';
end $$;

do $$ begin raise notice 'SUPPLIER ITEM CHECKS PASSED'; end $$;
rollback;
