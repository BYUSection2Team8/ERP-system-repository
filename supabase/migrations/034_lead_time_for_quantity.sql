-- =============================================================================
-- 034_lead_time_for_quantity.sql — total lead time for a quantity, while ordering
--
-- _available_date_info (027) checks whether each part covers ONE plate, so an
-- order for 30 Temples with 10 LED tealights on hand looked fully stocked.
-- lead_time_for_qty(item, qty, make_all) answers "when can we have this many?":
--   * finished stock covers it                -> today (kind in_stock)
--     (make_all = true, e.g. a new production order, skips this and makes all)
--   * otherwise plates = units still needed / units per plate
--     every part whose stock (sellable locations) is below plates x qty per plate
--     is listed with its own date: its open purchase order, else the supplier's
--     lead time (or, for a part we make, its own available date)
--   * date = today + wait for the slowest short part + production days, where
--     production = the item's lead time, or longer when the plates take more
--     printer time (plates spread over printer_count printers x print minutes).
-- Stock already promised to other orders is not set aside (same as 027).
-- Staff only (part and supplier names). Safe to run again.
-- =============================================================================

create or replace function public.lead_time_for_qty(p_item uuid, p_qty numeric, p_make_all boolean default false)
returns jsonb
language plpgsql stable security definer
set search_path = public, pg_temp
as $$
declare
  i          items%rowtype;
  v_today    date := (now() at time zone public.setting_text('time_zone'))::date;
  v_fg       numeric;
  v_short    numeric;
  v_plates   int;
  v_printers int := greatest(coalesce(public.setting_num('printer_count'), 1), 1)::int;
  v_prod     int;
  v_wait     int := 0;
  v_parts    jsonb := '[]'::jsonb;
  v_have     numeric;
  v_need     numeric;
  v_info     jsonb;
  v_d        date;
  c          record;
begin
  perform public._require_staff();
  select * into i from items where id = p_item;
  if not found then return null; end if;

  -- Bought items: when the next delivery or the supplier's lead time gets it here.
  if i.item_type = 'purchased' then
    return public._available_date_info(p_item);
  end if;

  select coalesce(sum(t.qty), 0) into v_fg
    from inventory_txn t join locations l on l.id = t.location_id
   where t.item_id = p_item and l.is_sellable;

  v_short := case when coalesce(p_make_all, false) then greatest(coalesce(p_qty, 1), 0)
                  else greatest(0, coalesce(p_qty, 1) - v_fg) end;
  if v_short = 0 then
    return jsonb_build_object('date', v_today, 'kind', 'in_stock', 'on_hand', v_fg, 'qty', p_qty);
  end if;

  v_plates := ceil(v_short / greatest(i.units_per_plate, 1))::int;
  v_prod := greatest(coalesce(i.lead_time_days, 2),
                     ceil(ceil(v_plates::numeric / v_printers) * coalesce(i.print_minutes, 60) / 1440.0)::int);

  for c in select b.component_item_id as id, b.qty_per_plate as per, ci.name, ci.uom
             from boms b join items ci on ci.id = b.component_item_id
            where b.parent_item_id = p_item
            order by ci.name loop
    v_need := c.per * v_plates;
    select coalesce(sum(t.qty), 0) into v_have
      from inventory_txn t join locations l on l.id = t.location_id
     where t.item_id = c.id and l.is_sellable;
    if v_have < v_need then
      v_info := public._available_date_info(c.id, 1);
      v_d := greatest(coalesce((v_info->>'date')::date, v_today), v_today);
      v_wait := greatest(v_wait, v_d - v_today);
      v_parts := v_parts || jsonb_build_array(jsonb_build_object(
        'name', c.name, 'uom', c.uom, 'need', v_need, 'have', v_have, 'short', v_need - v_have,
        'date', v_d, 'info', v_info));
    end if;
  end loop;

  return jsonb_build_object(
    'date', v_today + v_wait + v_prod, 'kind', 'make', 'qty', p_qty, 'on_hand', v_fg,
    'make_units', v_short, 'plates', v_plates, 'printers', v_printers,
    'print_days', v_prod, 'wait_days', v_wait, 'parts', v_parts);
end;
$$;

revoke execute on function public.lead_time_for_qty(uuid, numeric, boolean) from public, anon;
grant execute on function public.lead_time_for_qty(uuid, numeric, boolean) to authenticated;
