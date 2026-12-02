-- =============================================================================
-- 036_promised_dates.sql — we tell the customer when the order is ready
--
-- Before: customers (portal) and staff typed a "Need it by" date, and the
-- portal showed a ONE-plate date whatever the quantity, so 500 Dragons looked
-- as quick as 1. Now:
--   1) _lead_time_for_qty = 034's lead_time_for_qty (unchanged rules) plus
--      * p_on_hand: stock to use first (the portal passes what is available at
--        the pickup / ship-from location, net of other orders' reservations)
--      * the printer queue: plates already planned or printing take the
--        printers first. queue_days = that work spread over printer_count.
--        Printing starts after max(waiting on parts, queue): the printers work
--        through the queue while parts are on their way.
--      date = today + max(wait_days, queue_days) + print_days.
--   2) _with_promise(p): for a live pickup / ship order (no order_date, not a
--      counter sale) works out each line's date at the order's location and
--      sets need_date = the latest one (the promised ready / ship date).
--      Shipped orders also get arrive_date = ship date + 1 + transit_days_estimate
--      (shown only; the saved need date stays the ship date, which MRP plans to).
--      Staff callers may still pass need_date (simulator, checks); the portal
--      always gets the promise (whatever the customer sends is ignored).
--   3) quote_sales_order, create_sales_order, portal_quote_order and
--      portal_place_order use it; quotes also return 'promise' (per line).
--   4) MRP start-by dates (and the parts' order-by dates) use the printing
--      time for the planned plates when that is longer than the lead time.
-- Customers see days only (no part or supplier names). Safe to run again.
-- =============================================================================

-- ------------------------------------------------------------ 1) lead time
create or replace function public._lead_time_for_qty(
  p_item uuid, p_qty numeric, p_make_all boolean default false, p_on_hand numeric default null)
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
  v_queue_min numeric := 0;
  v_queue    int := 0;
  v_wait     int := 0;
  v_parts    jsonb := '[]'::jsonb;
  v_have     numeric;
  v_need     numeric;
  v_info     jsonb;
  v_d        date;
  c          record;
begin
  select * into i from items where id = p_item;
  if not found then return null; end if;

  -- Bought items: when the next delivery or the supplier's lead time gets it here.
  if i.item_type = 'purchased' then
    return public._available_date_info(p_item);
  end if;

  if p_on_hand is not null then
    v_fg := greatest(p_on_hand, 0);
  else
    select coalesce(sum(t.qty), 0) into v_fg
      from inventory_txn t join locations l on l.id = t.location_id
     where t.item_id = p_item and l.is_sellable;
  end if;

  v_short := case when coalesce(p_make_all, false) then greatest(coalesce(p_qty, 1), 0)
                  else greatest(0, coalesce(p_qty, 1) - v_fg) end;
  if v_short = 0 then
    return jsonb_build_object('date', v_today, 'kind', 'in_stock', 'on_hand', v_fg, 'qty', p_qty);
  end if;

  v_plates := ceil(v_short / greatest(i.units_per_plate, 1))::int;
  v_prod := greatest(coalesce(i.lead_time_days, 2),
                     ceil(ceil(v_plates::numeric / v_printers) * coalesce(i.print_minutes, 60) / 1440.0)::int);

  -- Printer queue: planned plates, plus what is left of prints running now.
  select coalesce(sum(case when mo.status = 'planned'
                           then coalesce(mo.plates, 0) * coalesce(it.print_minutes, 60)
                           else greatest(0, extract(epoch from (public.mo_estimated_finish(mo.id) - now())) / 60.0)
                                * least(greatest(coalesce(mo.plates, 1), 1), v_printers) end), 0)
    into v_queue_min
    from production_orders mo join items it on it.id = mo.item_id
   where mo.status in ('planned', 'in_progress');
  v_queue := ceil(v_queue_min / v_printers / 1440.0)::int;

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
    'date', v_today + greatest(v_wait, v_queue) + v_prod, 'kind', 'make', 'qty', p_qty, 'on_hand', v_fg,
    'make_units', v_short, 'plates', v_plates, 'printers', v_printers,
    'print_days', v_prod, 'wait_days', v_wait, 'queue_days', v_queue, 'parts', v_parts);
end;
$$;

-- Staff wrapper (same signature as 034): part and supplier names included.
create or replace function public.lead_time_for_qty(p_item uuid, p_qty numeric, p_make_all boolean default false)
returns jsonb
language plpgsql stable security definer
set search_path = public, pg_temp
as $$
begin
  perform public._require_staff();
  return public._lead_time_for_qty(p_item, p_qty, p_make_all, null);
end;
$$;

-- ------------------------------------------------------------ 2) promise
-- p is an order payload (customer_id, fulfillment_method, location_id, lines...).
-- Returns p with need_date = promised date and 'promise' = per-line dates
-- (days only, safe for customers). p_force: replace a need_date that was sent.
create or replace function public._with_promise(p jsonb, p_force boolean default false)
returns jsonb
language plpgsql stable security definer
set search_path = public, pg_temp
as $$
declare
  v_method text := lower(coalesce(nullif(trim(p->>'fulfillment_method'), ''),
                                  case when p->>'channel' = 'pos' then 'counter' else 'ship' end));
  v_loc    uuid;
  v_lines  jsonb := '[]'::jsonb;
  v_latest date;
  v_avail  numeric;
  lt       jsonb;
  r        jsonb;
begin
  if v_method not in ('ship', 'pickup') or coalesce(p->>'order_date', '') <> ''
     or jsonb_typeof(p->'lines') is distinct from 'array' then
    return p;
  end if;
  if not p_force and coalesce(p->>'need_date', '') <> '' then return p; end if;
  if coalesce(p->>'location_id', '') ~ '^[0-9a-fA-F-]{36}$' then v_loc := (p->>'location_id')::uuid; end if;

  for r in select * from jsonb_array_elements(p->'lines') loop
    continue when coalesce(r->>'item_id', '') !~ '^[0-9a-fA-F-]{36}$'
               or coalesce(r->>'qty', '') !~ '^\s*\d+(\.\d+)?\s*$';
    v_avail := null;
    if v_loc is not null then
      select greatest(coalesce(sum(a.qty_available), 0), 0) into v_avail
        from v_availability a where a.item_id = (r->>'item_id')::uuid and a.location_id = v_loc;
    end if;
    lt := public._lead_time_for_qty((r->>'item_id')::uuid, (r->>'qty')::numeric, false, v_avail);
    continue when lt is null;
    v_lines := v_lines || jsonb_build_array(jsonb_build_object(
      'item_id', r->>'item_id', 'qty', (r->>'qty')::numeric, 'date', lt->>'date',
      'in_stock', lt->>'kind' = 'in_stock', 'on_hand', lt->'on_hand', 'make_units', lt->'make_units',
      'plates', lt->'plates', 'printers', lt->'printers', 'wait_days', lt->'wait_days',
      'queue_days', lt->'queue_days', 'print_days', coalesce(lt->'print_days', lt->'lead_days')));
    if v_latest is null or (lt->>'date')::date > v_latest then v_latest := (lt->>'date')::date; end if;
  end loop;

  v_latest := coalesce(v_latest, public._local_date(now()));
  -- Shipped: arrives about ship date + 1 (packing) + transit days (same rule as the tracking page).
  return p || jsonb_build_object('need_date', v_latest, 'promise', v_lines,
    'arrive_date', case when v_method = 'ship'
                        then v_latest + 1 + coalesce(public.setting_num('transit_days_estimate'), 3)::int end);
end;
$$;

-- ------------------------------------------------------------ 3) callers
-- Staff: same as 007 / 012, with the promise. A need_date that is sent wins.
create or replace function public.quote_sales_order(p jsonb)
returns jsonb
language plpgsql stable security definer
set search_path = public, pg_temp
as $$
declare x jsonb;
begin
  perform public._require_staff();
  x := public._with_promise(p);
  return public._price_sales_order(x) || jsonb_build_object('promise', coalesce(x->'promise', '[]'::jsonb),
                                                             'arrive_date', x->'arrive_date');
end;
$$;

create or replace function public.create_sales_order(p jsonb)
returns uuid
language plpgsql security definer
set search_path = public, pg_temp
as $$
begin
  perform public._require_staff();
  return public._insert_sales_order(public._with_promise(p));
end;
$$;

-- Portal: the customer does not choose a date; we promise one.
create or replace function public.portal_quote_order(p jsonb)
returns jsonb
language plpgsql stable security definer
set search_path = public, pg_temp
as $$
declare x jsonb;
begin
  x := public._with_promise(public._portal_order_payload(p - 'need_date'), true);
  return public._price_sales_order(x) || jsonb_build_object('promise', coalesce(x->'promise', '[]'::jsonb),
                                                             'arrive_date', x->'arrive_date');
end;
$$;

create or replace function public.portal_place_order(p jsonb)
returns uuid
language plpgsql security definer
set search_path = public, pg_temp
as $$
begin
  return public._insert_sales_order(public._with_promise(public._portal_order_payload(p - 'need_date'), true));
end;
$$;

revoke execute on function public._lead_time_for_qty(uuid, numeric, boolean, numeric),
  public._with_promise(jsonb, boolean) from public, anon, authenticated;
revoke execute on function public.lead_time_for_qty(uuid, numeric, boolean) from public, anon;
grant execute on function public.lead_time_for_qty(uuid, numeric, boolean) to authenticated;

-- ------------------------------------------------------------ 4) MRP timing
-- MRP already scaled HOW MUCH (plates, parts) with the quantity, but WHEN used
-- the item's fixed lead time: 500 Dragons were "start 1 day before". Now the
-- lead time for planned plates is the larger of the item's lead time and the
-- printing time for those plates on printer_count printers (same formula as
-- the promise). Start-by dates, and so the parts' need and order-by dates,
-- move earlier for big runs. Planned production orders already on file get
-- the same rule for their parts. The printer queue is NOT added here: MRP is
-- what builds that queue. Otherwise the same as 028.
create or replace function public._mrp_lead(p_lead int, p_plates int, p_print_minutes numeric)
returns int
language sql stable
set search_path = public, pg_temp
as $$
  select greatest(coalesce(p_lead, 0),
                  case when coalesce(p_plates, 0) > 0
                       then ceil(ceil(p_plates::numeric / greatest(coalesce(public.setting_num('printer_count'), 1), 1)::int)
                                 * coalesce(p_print_minutes, 60) / 1440.0)::int
                       else 0 end);
$$;

create or replace function public.mrp_parent_buckets(p_periods int default 4, p_period_days int default 7, p_forecast boolean default false)
returns table (
  item_id uuid, period_no int, period_start date,
  gross_demand numeric, order_demand numeric, forecast_demand numeric,
  on_hand numeric, scheduled_output numeric,
  projected_balance numeric, net_requirement numeric,
  planned_plates int, planned_qty numeric,
  need_date date, start_by date, lead_days int)
language sql stable
set search_path = public, pg_temp
as $$
with p as (
  select x.d as today,
         case when x.pd = 7 then date_trunc('week', x.d::timestamp)::date else x.d end as w0,
         x.pd, greatest(coalesce(p_periods, 4), 1) as nw,
         greatest(public.setting_num('demand_history_days'), 7)::int as hist,
         public.setting_text('time_zone') as tz
    from (select (now() at time zone public.setting_text('time_zone'))::date as d,
                 case when p_period_days = 1 then 1 else 7 end as pd) x
), dem as (
  select l.item_id,
         greatest(0, (coalesce(so.need_date, p.today) - p.w0) / p.pd) as wk,
         sum(l.qty - l.qty_fulfilled) as qty,
         min(greatest(coalesce(so.need_date, p.today), p.today)) as need_date
    from public.sales_order_lines l
    join public.sales_orders so on so.id = l.so_id
   cross join p
   where so.status = 'placed' and l.qty > l.qty_fulfilled
     and exists (select 1 from public.boms b where b.parent_item_id = l.item_id)
   group by l.item_id, 2
), fc as (
  select t.item_id, -sum(t.qty) / p.hist as daily
    from public.inventory_txn t
   cross join p
   where coalesce(p_forecast, false)
     and t.source_type = 'sale'
     and t.txn_at >= ((p.today - p.hist)::timestamp at time zone p.tz)
     and t.txn_at <  (p.today::timestamp at time zone p.tz)
     and exists (select 1 from public.boms b where b.parent_item_id = t.item_id)
   group by t.item_id, p.hist
  having -sum(t.qty) > 0
), parents as (
  select d.item_id from dem d cross join p where d.wk < p.nw
  union
  select fc.item_id from fc
), oh as (
  select t.item_id, sum(t.qty) as qty
    from public.inventory_txn t
    join public.locations loc on loc.id = t.location_id
   where loc.is_sellable and t.item_id in (select item_id from parents)
   group by t.item_id
), sched as (
  select mo.item_id,
         greatest(0, (coalesce(mo.due_date, p.today) - p.w0) / p.pd) as wk,
         sum(case when mo.status = 'in_progress' then mo.qty_started
                  else mo.plates * i.units_per_plate end) as qty
    from public.production_orders mo
    join public.items i on i.id = mo.item_id
   cross join p
   where mo.status in ('planned', 'in_progress') and mo.item_id in (select item_id from parents)
   group by mo.item_id, 2
), grid as (
  select pa.item_id, g.wk, p.w0 + p.pd * g.wk as week_start,
         coalesce(d.qty, 0) as orders,
         round(coalesce(fc.daily, 0) * case when g.wk = 0 then p.w0 + p.pd - p.today else p.pd end, 1) as fcst,
         coalesce(s.qty, 0) as sched,
         coalesce(d.need_date, case when coalesce(fc.daily, 0) > 0 then greatest(p.w0 + p.pd * g.wk, p.today) end) as need_date,
         coalesce(oh.qty, 0) as on_hand, i.units_per_plate as upp,
         coalesce(i.lead_time_days, 0) as lead, i.print_minutes as pm, p.today
    from parents pa
   cross join p
   cross join lateral generate_series(0, p.nw - 1) as g(wk)
    join public.items i on i.id = pa.item_id
    left join dem d   on d.item_id = pa.item_id and d.wk = g.wk
    left join fc      on fc.item_id = pa.item_id
    left join sched s on s.item_id = pa.item_id and s.wk = g.wk
    left join oh      on oh.item_id = pa.item_id
), g2 as (
  select g.*, greatest(g.orders, g.fcst) as gross from grid g
), cum as (
  select g.*,
         sum(g.gross) over w as cum_gross,
         g.on_hand + sum(g.sched) over w as cum_supply
    from g2 g
  window w as (partition by g.item_id order by g.wk)
), net as (
  select c.*,
         greatest(0, c.cum_gross - c.cum_supply) as net_cum,
         max(ceil(greatest(0, c.cum_gross - c.cum_supply) / c.upp)::int)
           over (partition by c.item_id order by c.wk rows unbounded preceding) as plates_cum
    from cum c
)
select n.item_id, n.wk, n.week_start, n.gross, n.orders, n.fcst, n.on_hand, n.sched,
       n.cum_supply + n.plates_cum * n.upp - n.cum_gross,
       greatest(0, n.net_cum - coalesce(lag(n.net_cum) over w, 0)),
       n.plates_cum - coalesce(lag(n.plates_cum) over w, 0),
       ((n.plates_cum - coalesce(lag(n.plates_cum) over w, 0)) * n.upp)::numeric,
       n.need_date,
       n.need_date - public._mrp_lead(n.lead, n.plates_cum - coalesce(lag(n.plates_cum) over w, 0), n.pm),
       public._mrp_lead(n.lead, n.plates_cum - coalesce(lag(n.plates_cum) over w, 0), n.pm)
  from net n
window w as (partition by n.item_id order by n.wk)
order by n.item_id, n.wk;
$$;


create or replace function public.mrp_component_buckets(p_periods int default 4, p_period_days int default 7, p_forecast boolean default false)
returns table (
  item_id uuid, period_no int, period_start date,
  gross_requirement numeric, scheduled_receipts numeric, on_hand numeric,
  projected_balance numeric, net_requirement numeric,
  planned_order_qty numeric, planned_order_units numeric,
  purchase_uom text, stock_per_purchase_unit numeric,
  need_date date, order_by_date date, lead_days int,
  supplier_id uuid, unit_cost numeric)
language sql stable
set search_path = public, pg_temp
as $$
with p as (
  select x.d as today,
         case when x.pd = 7 then date_trunc('week', x.d::timestamp)::date else x.d end as w0,
         x.pd, greatest(coalesce(p_periods, 4), 1) as nw
    from (select (now() at time zone public.setting_text('time_zone'))::date as d,
                 case when p_period_days = 1 then 1 else 7 end as pd) x
), req as (
  select b.component_item_id as item_id,
         greatest(pp.start_by, p.today) as need_date,
         pp.planned_plates * b.qty_per_plate as qty
    from public.mrp_parent_buckets(p_periods, p_period_days, p_forecast) pp
    join public.boms b on b.parent_item_id = pp.item_id
   cross join p
   where pp.planned_plates > 0
  union all
  select c.item_id,
         greatest(coalesce(mo.due_date - public._mrp_lead(coalesce(i.lead_time_days, 0), mo.plates, i.print_minutes), p.today), p.today),
         c.qty_required - c.qty_issued
    from public.production_order_components c
    join public.production_orders mo on mo.id = c.mo_id
    join public.items i on i.id = mo.item_id
   cross join p
   where mo.status = 'planned' and c.qty_required > c.qty_issued
), gross as (
  select r.item_id, (r.need_date - p.w0) / p.pd as wk, sum(r.qty) as qty, min(r.need_date) as need_date
    from req r cross join p
   group by r.item_id, 2
), comps as (
  select distinct g.item_id from gross g cross join p where g.wk < p.nw
), oh as (
  select t.item_id, sum(t.qty) as qty
    from public.inventory_txn t
    join public.locations loc on loc.id = t.location_id
   where loc.is_sellable and t.item_id in (select item_id from comps)
   group by t.item_id
), rcpt as (
  select l.item_id,
         greatest(0, (coalesce(po.expected_date, p.today) - p.w0) / p.pd) as wk,
         sum((l.qty_ordered - l.qty_received) * l.stock_per_purchase_unit) as qty
    from public.purchase_order_lines l
    join public.purchase_orders po on po.id = l.po_id
   cross join p
   where po.status in ('sent', 'partial') and l.qty_received < l.qty_ordered
     and l.item_id in (select item_id from comps)
   group by l.item_id, 2
), src as (
  select i.id as item_id, s.supplier_id, s.purchase_uom, s.stock_per_purchase_unit as pack, s.unit_cost,
         coalesce(i.lead_time_days, s.lead_time_days, sup.quoted_lead_days, 7) as lead
    from public.items i
    left join lateral (
      select x.* from public.item_suppliers x
       where x.item_id = i.id
       order by x.is_preferred desc, x.unit_cost
       limit 1) s on true
    left join public.suppliers sup on sup.id = s.supplier_id
   where i.id in (select item_id from comps)
), grid as (
  select c.item_id, g.wk, p.w0 + p.pd * g.wk as week_start,
         coalesce(gr.qty, 0) as gross, coalesce(rc.qty, 0) as rcpt, gr.need_date,
         coalesce(oh.qty, 0) as on_hand, coalesce(src.pack, 1) as pack, coalesce(src.purchase_uom, i.uom) as uom,
         src.supplier_id, src.unit_cost, coalesce(src.lead, i.lead_time_days, 7) as lead
    from comps c
   cross join p
   cross join lateral generate_series(0, p.nw - 1) as g(wk)
    join public.items i on i.id = c.item_id
    left join gross gr on gr.item_id = c.item_id and gr.wk = g.wk
    left join rcpt rc  on rc.item_id = c.item_id and rc.wk = g.wk
    left join oh       on oh.item_id = c.item_id
    left join src      on src.item_id = c.item_id
), cum as (
  select g.*,
         sum(g.gross) over w as cum_gross,
         g.on_hand + sum(g.rcpt) over w as cum_supply
    from grid g
  window w as (partition by g.item_id order by g.wk)
), net as (
  select c.*,
         greatest(0, c.cum_gross - c.cum_supply) as net_cum,
         max(ceil(greatest(0, c.cum_gross - c.cum_supply) / c.pack))
           over (partition by c.item_id order by c.wk rows unbounded preceding) as units_cum
    from cum c
), out as (
  select n.*,
         n.units_cum - coalesce(lag(n.units_cum) over w, 0) as units_w,
         greatest(0, n.net_cum - coalesce(lag(n.net_cum) over w, 0)) as net_w
    from net n
  window w as (partition by n.item_id order by n.wk)
)
select o.item_id, o.wk, o.week_start, o.gross, o.rcpt, o.on_hand,
       o.cum_supply + o.units_cum * o.pack - o.cum_gross,
       o.net_w,
       o.units_w * o.pack,
       o.units_w,
       o.uom, o.pack, o.need_date,
       case when o.units_w > 0 then o.need_date - o.lead end,
       o.lead, o.supplier_id, o.unit_cost
  from out o
 order by o.item_id, o.wk;
$$;

grant execute on function public._mrp_lead(int, int, numeric) to authenticated;
