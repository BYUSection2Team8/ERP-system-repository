-- =============================================================================
-- 026_other_reason_supplier_items.sql
--
-- 1) "Other" reason for cycle counts and adjustments; it needs a note, so the
--    movement history still says what happened.
-- 2) Suppliers screen: add / change / remove the purchased items a supplier
--    sells (save_supplier_item, remove_supplier_item). Each item keeps exactly
--    one preferred supplier while it has any.
-- 3) A purchase order's expected date uses the longest lead time of its lines
--    (an item's own lead time from this supplier, else the supplier's quoted
--    lead time) — the same rule reorder planning and MRP already use.
-- Safe to run more than once. Needs 001-022; run it on each database in use.
-- =============================================================================

insert into public.reason_codes (code, category, description, is_quality, charges_restocking_fee, sort_order)
values ('ADJ_OTHER', 'adjustment', 'Other (explain in the note)', false, false, 70)
on conflict (code) do nothing;

-- Checked on the stock movement itself, so it covers counts and adjustments.
create or replace function public._require_other_note()
returns trigger
language plpgsql
set search_path = public, pg_temp
as $$
begin
  if new.reason_code = 'ADJ_OTHER' and nullif(trim(new.note), '') is null then
    raise exception 'Add a note to explain the "Other" reason.';
  end if;
  return new;
end;
$$;

drop trigger if exists require_other_note on public.inventory_txn;
create trigger require_other_note
  before insert on public.inventory_txn
  for each row execute function public._require_other_note();

-- Keep items.preferred_supplier_id and the price list in step: one preferred
-- supplier per item (the one asked for, else the current one, else the cheapest).
create or replace function public._set_preferred_supplier(p_item uuid, p_supplier uuid default null)
returns void
language plpgsql security definer
set search_path = public, pg_temp
as $$
declare v_sup uuid;
begin
  select supplier_id into v_sup
    from item_suppliers
   where item_id = p_item
   order by (supplier_id = p_supplier) desc nulls last, is_preferred desc, unit_cost
   limit 1;
  update item_suppliers set is_preferred = coalesce(supplier_id = v_sup, false) where item_id = p_item;
  update items set preferred_supplier_id = v_sup where id = p_item;
end;
$$;

-- p = { supplier_id, item_id, unit_cost (per purchase unit), purchase_uom,
--       stock_per_purchase_unit, supplier_part_no?, lead_time_days?, is_preferred? }
create or replace function public.save_supplier_item(p jsonb)
returns void
language plpgsql security definer
set search_path = public, pg_temp
as $$
declare
  v_sup  uuid := (p->>'supplier_id')::uuid;
  v_item items%rowtype;
  v_cost numeric := (p->>'unit_cost')::numeric;
  v_pack numeric := (p->>'stock_per_purchase_unit')::numeric;
  v_uom  text := lower(nullif(trim(p->>'purchase_uom'), ''));
  v_lead int := (p->>'lead_time_days')::int;
begin
  perform public._require_staff();
  if not exists (select 1 from suppliers where id = v_sup) then raise exception 'Unknown supplier.'; end if;
  select * into v_item from items where id = (p->>'item_id')::uuid;
  if not found or v_item.item_type <> 'purchased' then raise exception 'Choose a purchased item.'; end if;
  if v_cost is null or v_cost < 0 then raise exception 'Enter a price of zero or more.'; end if;
  if v_uom is null then raise exception 'Enter how the item is bought (each, spool, tube…).'; end if;
  if v_pack is null or v_pack <= 0 then raise exception 'Enter how much is in one purchase unit.'; end if;
  if v_lead < 0 then raise exception 'Lead time cannot be negative.'; end if;

  insert into item_suppliers (item_id, supplier_id, supplier_part_no, purchase_uom,
                              stock_per_purchase_unit, unit_cost, lead_time_days)
  values (v_item.id, v_sup, nullif(trim(p->>'supplier_part_no'), ''), v_uom, v_pack, v_cost, v_lead)
  on conflict (item_id, supplier_id) do update
     set supplier_part_no = excluded.supplier_part_no,
         purchase_uom = excluded.purchase_uom,
         stock_per_purchase_unit = excluded.stock_per_purchase_unit,
         unit_cost = excluded.unit_cost,
         lead_time_days = excluded.lead_time_days;

  perform public._set_preferred_supplier(v_item.id,
    case when coalesce((p->>'is_preferred')::boolean, false) then v_sup end);
end;
$$;

-- Removing a price-list row does not touch past purchase orders.
create or replace function public.remove_supplier_item(p_supplier uuid, p_item uuid)
returns void
language plpgsql security definer
set search_path = public, pg_temp
as $$
begin
  perform public._require_staff();
  delete from item_suppliers where supplier_id = p_supplier and item_id = p_item;
  if not found then raise exception 'That supplier does not list this item.'; end if;
  perform public._set_preferred_supplier(p_item);
end;
$$;

create or replace function public.send_purchase_order(p_po_id uuid, p_at timestamptz default null)
returns void
language plpgsql security definer
set search_path = public, pg_temp
as $$
declare
  po     purchase_orders%rowtype;
  v_sup  suppliers%rowtype;
  v_at   timestamptz := coalesce(p_at, now());
  v_lead int;
begin
  perform public._require_staff();
  select * into po from purchase_orders where id = p_po_id for update;
  if not found then raise exception 'Unknown purchase order.'; end if;
  if po.status <> 'draft' then raise exception '% is already %.', po.po_no, po.status; end if;
  select * into v_sup from suppliers where id = po.supplier_id;

  select coalesce(max(coalesce(i.lead_time_days, s.lead_time_days, v_sup.quoted_lead_days)), v_sup.quoted_lead_days)
    into v_lead
    from purchase_order_lines l
    join items i on i.id = l.item_id
    left join item_suppliers s on s.item_id = l.item_id and s.supplier_id = po.supplier_id
   where l.po_id = po.id;

  update purchase_orders
     set status = 'sent', order_date = v_at, lead_days = v_lead,
         expected_date = public._local_date(v_at) + v_lead,
         terms_days = v_sup.terms_days
   where id = po.id;

  perform public._log('purchase_order.sent', 'purchase_order', po.id,
    format('%s sent to %s, expected %s', po.po_no, v_sup.name,
           to_char(public._local_date(v_at) + v_lead, 'Mon DD')),
    '/purchasing/' || po.id, v_at);
end;
$$;

revoke execute on function public._require_other_note(), public._set_preferred_supplier(uuid, uuid)
  from public, anon, authenticated;
revoke execute on function public.save_supplier_item(jsonb), public.remove_supplier_item(uuid, uuid)
  from public, anon;
grant execute on function public.save_supplier_item(jsonb), public.remove_supplier_item(uuid, uuid)
  to authenticated;
