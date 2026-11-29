-- =============================================================================
-- 027_byu_code_finish_times_available_dates.sql
--
-- 1) BYU discount by code: no more automatic student discount. Code BYU (10%,
--    any capitalization) works for anyone, at POS, on sales orders and in the
--    portal. Business discounts stay automatic in the portal. Past orders keep
--    the discounts they had.
-- 2) A production order cannot be completed with good units before
--    start + print + assembly time (mo_estimated_finish). Later times, also in
--    the future, are fine. Report failure (any finish time) and completing with
--    everything scrapped are exempt.
-- 3) Estimated available dates count missing parts: a made item whose parts
--    are short waits for the slowest missing part (its open purchase order, else
--    its supplier lead time), then production time. Breakdowns for staff
--    (available_date_breakdown) and customers (portal_available_dates).
-- Needs 023 (promo codes). Safe to run more than once.
-- =============================================================================

-- ---------------------------------------------------------------- 1) BYU code
insert into public.promo_codes (code, pct, description)
values ('BYU', public.setting_num('byu_discount_pct'), 'BYU student discount (cashier checks the student ID)')
on conflict (code) do nothing;

-- Same as 023 except that a BYU customer no longer gets 10% without the code.
create or replace function public._portal_order_payload(p jsonb)
returns jsonb
language plpgsql stable security definer
set search_path = public, pg_temp
as $$
declare
  v_cust  customers%rowtype;
  v_loc   locations%rowtype;
  v_item  items%rowtype;
  v_today date := public._local_date(now());
  v_lines jsonb := '[]'::jsonb;
  v_units numeric := 0;
  v_qty   numeric;
  v_need  date;
  v_dtype text := 'none';
  v_promo text;
  v_ppct  numeric;
  r       jsonb;
begin
  if auth.uid() is null then
    raise exception 'Please sign in first.' using errcode = '42501';
  end if;
  select c.* into v_cust from customers c where c.id = public.my_customer_id() and c.is_active;
  if not found then
    raise exception 'Your login is not linked to a customer account yet. Please contact Poulson Prints.';
  end if;
  if jsonb_typeof(p->'lines') is distinct from 'array' or jsonb_array_length(p->'lines') = 0 then
    raise exception 'Add at least one item to your order.';
  end if;
  if jsonb_array_length(p->'lines') > 50 then
    raise exception 'Please keep an online order to 50 lines or fewer.';
  end if;

  select l.* into v_loc from locations l
   where l.id = case when coalesce(p->>'location_id', '') ~ '^[0-9a-fA-F-]{36}$' then (p->>'location_id')::uuid end
     and l.is_active and l.is_sellable and l.kind in ('retail','storage');
  if not found then raise exception 'Choose a pickup location.'; end if;

  for r in select * from jsonb_array_elements(p->'lines') loop
    if coalesce(r->>'item_id', '') !~ '^[0-9a-fA-F-]{36}$' then
      raise exception 'One of the items is not available to order online.';
    end if;
    select i.* into v_item from items i where i.id = (r->>'item_id')::uuid;
    if not found or v_item.category <> 'product' or not v_item.is_active or v_item.price is null
       or v_item.stocking_policy = 'not_sold' or v_item.is_custom
       or not public._in_season(v_item.stocking_policy, v_item.season_start, v_item.season_end, v_today) then
      raise exception 'One of the items is not available to order online.';
    end if;
    if coalesce(r->>'qty', '') !~ '^\s*\d+\s*$' then
      raise exception 'Quantity of % must be a whole number.', v_item.name;
    end if;
    v_qty := (r->>'qty')::numeric;
    if v_qty < 1 then raise exception 'Quantity of % must be at least 1.', v_item.name; end if;
    if v_qty > 500 then
      raise exception 'For more than 500 of % please contact us for a bulk quote.', v_item.name;
    end if;
    v_units := v_units + v_qty;
    v_lines := v_lines || jsonb_build_object('item_id', v_item.id, 'qty', v_qty);
  end loop;

  if coalesce(p->>'need_date', '') <> '' then
    if p->>'need_date' !~ '^\d{4}-\d{2}-\d{2}$' then raise exception 'Enter a valid date you need the order by.'; end if;
    v_need := (p->>'need_date')::date;
    if v_need < v_today then raise exception 'The date you need it by cannot be in the past.'; end if;
  end if;

  if v_cust.segment = 'business' and v_units >= public.setting_num('business_discount_min_units') then
    v_dtype := 'business';
  end if;

  -- Promo code (BYU, PASSWORD, ...): one discount per order, the best one applies.
  if coalesce(trim(p->>'promo_code'), '') <> '' then
    v_ppct := public._promo_pct(p->>'promo_code');
    if v_ppct > (case v_dtype when 'business' then public.setting_num('business_discount_pct') else 0 end) then
      v_dtype := 'promo';
      v_promo := upper(trim(p->>'promo_code'));
    end if;
  end if;

  return jsonb_build_object(
    'customer_id', v_cust.id, 'channel', 'portal', 'fulfillment_method', 'pickup',
    'location_id', v_loc.id, 'discount_type', v_dtype,
    'payment_method', case when v_cust.terms_days > 0 then 'account' else 'card' end,
    'promo_code', v_promo,
    'need_date', v_need, 'notes', left(nullif(trim(p->>'notes'), ''), 500),
    'lines', v_lines);
end;
$$;

-- ------------------------------------------------- 2) earliest finish time
create or replace function public._check_finish_time()
returns trigger
language plpgsql
set search_path = public, pg_temp
as $$
declare v_min timestamptz;
begin
  if new.status = 'completed' and old.status = 'in_progress' and new.qty_good > 0
     and coalesce(current_setting('pp.early_finish_ok', true), '') <> 'on' then
    v_min := public.mo_estimated_finish(new.id);
    if new.finished_at < v_min then
      raise exception 'Too soon: % cannot be finished before % (start time + print and assembly time). Choose a later finish time, or use Report print failure if the print failed.',
        new.mo_no, to_char(v_min at time zone public.setting_text('time_zone'), 'Mon DD, HH12:MI AM');
    end if;
  end if;
  return new;
end;
$$;

drop trigger if exists check_finish_time on public.production_orders;
create trigger check_finish_time
  before update on public.production_orders
  for each row execute function public._check_finish_time();

-- Same as 013, plus: a failed print may end at any time after it started.
create or replace function public.report_print_failure(
  p_mo_id uuid, p_reason text, p_qty_failed numeric default null, p_at timestamptz default null)
returns uuid
language plpgsql security definer
set search_path = public, pg_temp
as $$
declare
  mo       production_orders%rowtype;
  v_at     timestamptz := coalesce(p_at, now());
  v_failed numeric;
  v_reason text;
  v_new    uuid;
  v_new_no text;
  v_issued boolean := false;
begin
  perform public._require_staff();
  select * into mo from production_orders where id = p_mo_id;
  if not found then raise exception 'Unknown production order.'; end if;
  if mo.status <> 'in_progress' then
    raise exception '% is %; only a print in progress can fail.', mo.mo_no, mo.status;
  end if;
  select description into v_reason from reason_codes where code = p_reason and category = 'scrap' and is_active;
  if not found then raise exception 'Choose what went wrong (a scrap reason).'; end if;
  v_failed := coalesce(p_qty_failed, mo.qty_started);
  if v_failed <= 0 or v_failed > mo.qty_started or v_failed <> trunc(v_failed) then
    raise exception 'Failed quantity must be a whole number from 1 to %.', trim_scale(mo.qty_started);
  end if;

  perform set_config('pp.early_finish_ok', 'on', true);
  perform public.complete_production_order(mo.id, mo.qty_started - v_failed, v_failed, p_reason, v_at);
  perform set_config('pp.early_finish_ok', '', true);

  v_new := public.create_production_order(mo.item_id, least(v_failed, mo.qty_planned), mo.due_date, mo.so_id,
             mo.location_id, mo.output_location_id, format('Reprint of %s (%s)', mo.mo_no, v_reason), v_at);
  select mo_no into v_new_no from production_orders where id = v_new;
  begin
    perform public.issue_production_order(v_new, v_at);
    v_issued := true;
  exception when others then
    v_issued := false;  -- not enough components: the reprint waits as planned
  end;

  perform public._log('production.failure', 'production_order', mo.id,
    format('%s failed (%s, %s scrapped); reprint %s %s', mo.mo_no, v_reason, trim_scale(v_failed), v_new_no,
           case when v_issued then 'started' else 'queued (components short)' end),
    '/production/' || v_new, v_at);
  return v_new;
end;
$$;

-- --------------------------------------------- 3) parts-aware available dates
-- One item's estimated available date and how it was reached:
--   bought item: {date, kind: on_order, po_no}  or  {date, kind: supplier_lead, lead_days, supplier}
--   made item:   {date, kind: printing}  (already printing: the print's due date)
--                {date, kind: make, print_days, wait_days, part, part_info, planned_due}
--                date = today + wait for the slowest missing part + production days,
--                or a planned production order's later due date.
-- A part is "missing" when stock at sellable locations is below one plate's need.
create or replace function public._available_date_info(p_item uuid, p_depth int default 0)
returns jsonb
language plpgsql stable security definer
set search_path = public, pg_temp
as $$
declare
  i        items%rowtype;
  v_today  date := public._local_date(now());
  v_tz     text := public.setting_text('time_zone');
  v_date   date;
  v_po     text;
  v_lead   int;
  v_sup    text;
  v_prod   int;
  v_wait   int := 0;
  v_part   text;
  v_pinfo  jsonb;
  v_info   jsonb;
  v_have   numeric;
  v_plan   date;
  c        record;
begin
  select * into i from items where id = p_item;
  if not found then return null; end if;

  if i.item_type = 'purchased' then
    select po.expected_date, po.po_no into v_date, v_po
      from purchase_order_lines l join purchase_orders po on po.id = l.po_id
     where l.item_id = p_item and po.status in ('sent','partial') and l.qty_received < l.qty_ordered
     order by po.expected_date limit 1;
    if v_date is not null then
      return jsonb_build_object('date', greatest(v_date, v_today), 'kind', 'on_order', 'po_no', v_po);
    end if;
    select coalesce(i.lead_time_days, s.lead_time_days, sup.quoted_lead_days), sup.name into v_lead, v_sup
      from item_suppliers s join suppliers sup on sup.id = s.supplier_id
     where s.item_id = p_item
     order by s.is_preferred desc limit 1;
    v_lead := coalesce(v_lead, i.lead_time_days, 7);
    return jsonb_build_object('date', v_today + v_lead, 'kind', 'supplier_lead', 'lead_days', v_lead, 'supplier', v_sup);
  end if;

  select min(coalesce(mo.due_date, (public.mo_estimated_finish(mo.id) at time zone v_tz)::date)) into v_date
    from production_orders mo where mo.item_id = p_item and mo.status = 'in_progress';
  if v_date is not null then
    return jsonb_build_object('date', greatest(v_date, v_today), 'kind', 'printing');
  end if;

  v_prod := coalesce(i.lead_time_days, 2);
  if p_depth < 3 then
    for c in select b.component_item_id as id, b.qty_per_plate as need, ci.name
               from boms b join items ci on ci.id = b.component_item_id
              where b.parent_item_id = p_item loop
      select coalesce(sum(t.qty), 0) into v_have
        from inventory_txn t join locations l on l.id = t.location_id
       where t.item_id = c.id and l.is_sellable;
      if v_have < c.need then
        v_info := public._available_date_info(c.id, p_depth + 1);
        if v_part is null or (v_info->>'date')::date - v_today > v_wait then
          v_wait := greatest(0, (v_info->>'date')::date - v_today);
          v_part := c.name;
          v_pinfo := v_info;
        end if;
      end if;
    end loop;
  end if;

  v_date := v_today + v_wait + v_prod;
  select min(due_date) into v_plan from production_orders where item_id = p_item and status = 'planned';
  if v_plan > v_date then v_date := v_plan; end if;
  return jsonb_build_object('date', v_date, 'kind', 'make', 'print_days', v_prod, 'wait_days', v_wait,
                            'part', v_part, 'part_info', v_pinfo, 'planned_due', v_plan);
end;
$$;

-- Used by v_backorders, portal_catalog and order tracking: now parts-aware.
create or replace function public.estimate_available_date(p_item uuid)
returns date
language sql stable security definer
set search_path = public, pg_temp
as $$
  select (public._available_date_info(p_item)->>'date')::date;
$$;

-- Staff: the full breakdown (part names, purchase orders, suppliers).
create or replace function public.available_date_breakdown(p_items uuid[])
returns table (item_id uuid, info jsonb)
language plpgsql stable security definer
set search_path = public, pg_temp
as $$
begin
  perform public._require_staff();
  return query select x.id, public._available_date_info(x.id) from unnest(p_items) as x(id);
end;
$$;

-- Customers: only days, no part or supplier names. Products they may see only.
create or replace function public.portal_available_dates(p_items uuid[])
returns table (item_id uuid, available_date date, wait_days int, print_days int, printing_now boolean)
language plpgsql stable security definer
set search_path = public, pg_temp
as $$
begin
  perform public._require_signed_in();
  return query
  select i.id, (d.info->>'date')::date, (d.info->>'wait_days')::int, (d.info->>'print_days')::int,
         d.info->>'kind' = 'printing'
    from items i
   cross join lateral (select public._available_date_info(i.id) as info) d
   where i.id = any(p_items) and i.category = 'product'
     and (not i.is_custom or public.is_staff() or exists (
           select 1 from sales_order_lines l join sales_orders so on so.id = l.so_id
            where l.item_id = i.id and so.customer_id = public.my_customer_id()));
end;
$$;

revoke execute on function public._check_finish_time(), public._available_date_info(uuid, int)
  from public, anon, authenticated;
revoke execute on function public.available_date_breakdown(uuid[]), public.portal_available_dates(uuid[]),
  public.estimate_available_date(uuid) from public, anon;
grant execute on function public.available_date_breakdown(uuid[]), public.portal_available_dates(uuid[]),
  public.estimate_available_date(uuid) to authenticated;
