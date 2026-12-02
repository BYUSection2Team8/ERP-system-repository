-- =============================================================================
-- 038_custom_orders_promised.sql — custom print orders count as promised (037)
--
-- A custom print order (from a quote, staff or portal) saves the quote's ready
-- date as its need date. That date includes the printer queue (020), so with a
-- busy queue it fell outside the backorder window (031): the order was not
-- backordered and tracking did not show "Queued for printing". Paste 2 on the
-- demo database caught it (quotes_printers_capacity_check: "tracking shows
-- queued"). The ready date is a promise, so the order is now marked
-- need_date_promised (037) and always counts as due. Same as 014 otherwise.
-- Orders placed before this migration are not marked. Safe to run again.
-- =============================================================================

create or replace function public._create_custom_order(p jsonb, p_customer uuid, p_channel text)
returns uuid
language plpgsql security definer
set search_path = public, pg_temp
as $$
declare
  q      jsonb := public._custom_quote(p);
  v_item uuid;
  v_sku  text := 'CUST-' || nextval('public.custom_item_seq');
  v_so   uuid;
  v_mo   uuid;
  v_no   text;
  v_qty  numeric := (q->>'qty')::numeric;
begin
  insert into items (sku, barcode, name, description, item_type, category, product_family, color, uom, price,
                     stocking_policy, units_per_plate, print_minutes, assembly_minutes, lead_time_days, is_custom)
  values (v_sku, 'PP-' || v_sku, 'Custom: ' || (q->>'name'), q->>'description', 'finished', 'product',
          'Custom print', q->>'color', 'ea', (q->>'unit_price')::numeric, 'make_to_order', 1,
          round((q->>'print_hours')::numeric * 60, 2), (q->>'assembly_minutes')::numeric, 2, true)
  returning id into v_item;
  insert into boms (parent_item_id, component_item_id, qty_per_plate)
  values (v_item, (q->>'filament_item_id')::uuid, (q->>'grams')::numeric);

  v_so := public._insert_sales_order(jsonb_build_object(
    'customer_id', p_customer, 'channel', p_channel, 'fulfillment_method', q->>'fulfillment_method',
    'ship_state', q->>'ship_state', 'location_id', nullif(p->>'location_id', ''),
    'location_code', case when q->>'fulfillment_method' = 'ship' then 'FULFILLMENT' else 'CAMPUS' end,
    'need_date', q->>'ready_date', 'notes', left(nullif(trim(p->>'notes'), ''), 500),
    'payment_method', nullif(p->>'payment_method', ''),
    'lines', jsonb_build_array(jsonb_build_object('item_id', v_item, 'qty', v_qty))));
  -- 038: the need date is the quote's ready date, a promise (always due, like 037).
  update sales_orders set need_date_promised = true where id = v_so;

  -- Planned production order for the custom item (one plate per unit).
  insert into production_orders (item_id, qty_planned, plates, location_id, output_location_id, status, so_id, due_date, notes, created_by)
  values (v_item, v_qty, v_qty::int, public._location_id('PRINT_FARM'), public._location_id('FULFILLMENT'),
          'planned', v_so, (q->>'ready_date')::date, 'Custom print from a quote', auth.uid())
  returning id, mo_no into v_mo, v_no;
  insert into production_order_components (mo_id, item_id, qty_required)
  values (v_mo, (q->>'filament_item_id')::uuid, (q->>'grams')::numeric * v_qty);
  perform public._log('production.created', 'production_order', v_mo,
    format('%s planned: %s x Custom: %s (from a quote)', v_no, trim_scale(v_qty), q->>'name'), '/production/' || v_mo, now());
  return v_so;
end;
$$;
