-- =============================================================================
-- 037_promised_orders_are_due.sql — orders with a promised date count as due
--
-- 031 / 033 count an open order line (Backorders, Reorder planning, the bell,
-- Auto-reorder) only when its need date is within the item's lead time + a
-- window. Since 036 the database promises the need date: today + waiting on
-- parts / the printer queue + printing. With a busy printer queue (the demo
-- database) that is past the window, so a new order for something out of
-- stock was not shown as backordered at all, although the promise assumes the
-- work starts now. Paste 2 (smoke_core) caught it.
--   * sales_orders.need_date_promised: true when 036 set the need date
--     (create_sales_order without a need date, every portal order)
--   * v_backorders and v_reorder_plan: a promised order is always due; orders
--     with a need date someone chose keep the 031 / 033 rule.
-- Orders placed before this migration are not marked. Safe to run again.
-- =============================================================================

alter table public.sales_orders add column if not exists need_date_promised boolean not null default false;

create or replace function public.create_sales_order(p jsonb)
returns uuid
language plpgsql security definer
set search_path = public, pg_temp
as $$
declare
  x    jsonb;
  v_id uuid;
begin
  perform public._require_staff();
  x := public._with_promise(p);
  v_id := public._insert_sales_order(x);
  if x ? 'promise' then update sales_orders set need_date_promised = true where id = v_id; end if;
  return v_id;
end;
$$;

create or replace function public.portal_place_order(p jsonb)
returns uuid
language plpgsql security definer
set search_path = public, pg_temp
as $$
declare
  x    jsonb;
  v_id uuid;
begin
  x := public._with_promise(public._portal_order_payload(p - 'need_date'), true);
  v_id := public._insert_sales_order(x);
  if x ? 'promise' then update sales_orders set need_date_promised = true where id = v_id; end if;
  return v_id;
end;
$$;

-- Same as 032, plus: a promised order is always due.
create or replace view public.v_backorders with (security_invoker = true) as
with tz as (
  select public.setting_text('time_zone') as zone
), lines as (
  select l.id as so_line_id, so.id as so_id, so.order_no, so.customer_id, so.location_id,
         l.item_id, so.order_date, so.need_date, l.line_no,
         l.qty - l.qty_fulfilled as qty_open
    from public.sales_order_lines l
    join public.sales_orders so on so.id = l.so_id
    join public.items i on i.id = l.item_id
   cross join tz
   where so.status = 'placed' and l.qty > l.qty_fulfilled
     and (so.need_date_promised or coalesce(so.need_date, (so.order_date at time zone tz.zone)::date)
         <= (now() at time zone tz.zone)::date + coalesce(i.lead_time_days, 0)
            + coalesce(public.setting_num('backorder_window_days'), 3)::int)
), due as (
  select d.*,
         sum(d.qty_open) over (
           partition by d.item_id, d.location_id
           order by d.order_date, d.order_no, d.line_no) as cum_demand
    from lines d
), oh as (
  select item_id, location_id, sum(qty) as q
    from public.inventory_txn group by item_id, location_id
)
select due.so_line_id, due.so_id, due.order_no, due.customer_id, due.location_id,
       due.item_id, due.order_date, due.need_date, due.qty_open,
       coalesce(oh.q, 0) as qty_on_hand,
       least(due.qty_open, due.cum_demand - coalesce(oh.q, 0)) as qty_backordered,
       public.estimate_available_date(due.item_id) as est_available_date
  from due
  left join oh on oh.item_id = due.item_id and oh.location_id = due.location_id
 where due.cum_demand - coalesce(oh.q, 0) > 0;

-- Same as 033, plus: a promised order is always due.
create or replace view public.v_reorder_plan with (security_invoker = true) as
with p as (
  select (now() at time zone public.setting_text('time_zone'))::date as today,
         public.setting_text('time_zone') as tz,
         greatest(public.setting_num('demand_history_days'), 7)::int as n,
         public.setting_num('service_level_z') as z,
         public.setting_num('ordering_cost') as s_po,
         public.setting_num('production_setup_cost') as s_mo,
         public.setting_num('carrying_rate_annual') as h_std,
         public.setting_num('carrying_rate_seasonal') as h_seas,
         public.setting_num('review_interval_days')::int as r_days
), its as (
  select i.*
    from public.items i
   where i.is_active
     and (i.item_type = 'purchased' or i.stocking_policy in ('stock', 'seasonal'))
), days as (
  select its.id as item_id, g::date as day
    from its
   cross join p
   cross join lateral generate_series((p.today - p.n)::timestamp, (p.today - 1)::timestamp, interval '1 day') as g
   where its.stocking_policy <> 'seasonal'
      or to_char(g, 'MM-DD') between coalesce(its.season_start, '01-01') and coalesce(its.season_end, '12-31')
), usage as (
  select t.item_id, (t.txn_at at time zone p.tz)::date as day, -sum(t.qty) as q
    from public.inventory_txn t
   cross join p
   where t.source_type in ('sale', 'production_issue')
     and t.txn_at >= ((p.today - p.n)::timestamp at time zone p.tz)
     and t.txn_at <  (p.today::timestamp at time zone p.tz)
   group by t.item_id, 2
), stats as (
  select d.item_id, count(*) as n_days, coalesce(sum(u.q), 0) as total_usage,
         avg(coalesce(u.q, 0)) as d_avg, coalesce(stddev_samp(coalesce(u.q, 0)), 0) as d_sd
    from days d
    left join usage u on u.item_id = d.item_id and u.day = d.day
   group by d.item_id
), src as (
  select its.id as item_id, s.supplier_id, sup.name as supplier_name, sup.ordering_cost as supplier_order_cost, s.purchase_uom,
         coalesce(s.stock_per_purchase_unit, 1) as pack, s.unit_cost as purchase_unit_cost,
         case when its.item_type = 'purchased'
              then coalesce(its.lead_time_days, s.lead_time_days, sup.quoted_lead_days, 7)
              else coalesce(its.lead_time_days, 1) end as lead_days
    from its
    left join lateral (
      select x.* from public.item_suppliers x
       where x.item_id = its.id order by x.is_preferred desc, x.unit_cost limit 1) s on its.item_type = 'purchased'
    left join public.suppliers sup on sup.id = s.supplier_id
), oh as (
  select t.item_id, sum(t.qty) as qty
    from public.inventory_txn t join public.locations l on l.id = t.location_id
   where l.is_sellable
   group by t.item_id
), po_open as (
  select l.item_id, sum((l.qty_ordered - l.qty_received) * l.stock_per_purchase_unit) as qty
    from public.purchase_order_lines l join public.purchase_orders po on po.id = l.po_id
   where po.status in ('sent', 'partial') and l.qty_received < l.qty_ordered
   group by l.item_id
), mo_open as (
  select mo.item_id, sum(case when mo.status = 'in_progress' then mo.qty_started else mo.plates * i.units_per_plate end) as qty
    from public.production_orders mo join public.items i on i.id = mo.item_id
   where mo.status in ('planned', 'in_progress')
   group by mo.item_id
), so_open as (
  -- 033: only lines needed within the item's lead time + the review interval.
  select l.item_id, sum(l.qty - l.qty_fulfilled) as qty
    from public.sales_order_lines l
    join public.sales_orders so on so.id = l.so_id
    join public.items i on i.id = l.item_id
   cross join p
   where so.status = 'placed' and l.qty > l.qty_fulfilled
     and (so.need_date_promised or coalesce(so.need_date, (so.order_date at time zone p.tz)::date)
         <= p.today + coalesce(i.lead_time_days, 1) + coalesce(p.r_days, 7))
   group by l.item_id
), mo_alloc as (
  select c.item_id, sum(c.qty_required - c.qty_issued) as qty
    from public.production_order_components c join public.production_orders mo on mo.id = c.mo_id
   where mo.status = 'planned'
   group by c.item_id
), base as (
  select its.id as item_id, its.sku, its.name, its.category, its.item_type, its.uom, its.stocking_policy,
         its.reorder_point_manual,
         case when its.item_type = 'purchased' then 'purchase' else 'production' end as replenish_by,
         src.supplier_id, src.supplier_name, coalesce(src.purchase_uom, its.uom) as purchase_uom,
         coalesce(src.pack, 1) as pack, src.purchase_unit_cost, src.lead_days,
         coalesce(st.n_days, 0) as days_observed, coalesce(st.total_usage, 0) as total_usage,
         coalesce(st.d_avg, 0) as avg_daily, coalesce(st.d_sd, 0) as sd_daily,
         public.item_unit_cost(its.id) as unit_cost,
         case when its.stocking_policy = 'seasonal' then p.h_seas else p.h_std end as carrying_rate,
         case when its.item_type = 'purchased' then coalesce(src.supplier_order_cost, p.s_po) else p.s_mo end as order_cost,
         case when its.item_type <> 'purchased' then 'setup' when src.supplier_order_cost is not null then 'supplier' else 'default' end as order_cost_source,
         p.z, p.r_days, p.today,
         coalesce(oh.qty, 0) as on_hand,
         coalesce(case when its.item_type = 'purchased' then po_open.qty else mo_open.qty end, 0) as on_order,
         coalesce(case when its.item_type = 'purchased' then mo_alloc.qty else so_open.qty end, 0) as committed
    from its
   cross join p
    left join stats st   on st.item_id = its.id
    left join src        on src.item_id = its.id
    left join oh         on oh.item_id = its.id
    left join po_open    on po_open.item_id = its.id
    left join mo_open    on mo_open.item_id = its.id
    left join so_open    on so_open.item_id = its.id
    left join mo_alloc   on mo_alloc.item_id = its.id
), calc as (
  select b.*,
         round(b.avg_daily * 365, 2) as annual_demand,
         round(b.unit_cost * b.carrying_rate, 6) as holding_cost_unit,
         round(b.avg_daily * b.lead_days, 2) as lead_time_demand,
         round(b.z * b.sd_daily * sqrt(b.lead_days::numeric), 2) as safety_stock,
         round(b.avg_daily * b.lead_days + b.z * b.sd_daily * sqrt(b.lead_days::numeric), 2) as rop_calc,
         case when b.avg_daily > 0 and b.unit_cost * b.carrying_rate > 0
              then round(sqrt(2 * b.avg_daily * 365 * b.order_cost / (b.unit_cost * b.carrying_rate)), 2) end as eoq,
         round(b.avg_daily * (b.r_days + b.lead_days) + b.z * b.sd_daily * sqrt((b.r_days + b.lead_days)::numeric), 2) as order_up_to,
         b.on_hand + b.on_order - b.committed as position
    from base b
), fin as (
  select c.*,
         coalesce(c.reorder_point_manual, c.rop_calc) as reorder_point,
         c.position <= coalesce(c.reorder_point_manual, c.rop_calc) and c.avg_daily > 0 as below_reorder_point
    from calc c
)
select f.item_id, f.sku, f.name, f.category, f.item_type, f.uom, f.stocking_policy, f.replenish_by,
       f.supplier_id, f.supplier_name, f.purchase_uom, f.pack, f.purchase_unit_cost, f.lead_days,
       f.days_observed, f.total_usage, round(f.avg_daily, 4) as avg_daily, round(f.sd_daily, 4) as sd_daily,
       f.annual_demand, f.unit_cost, f.carrying_rate, f.holding_cost_unit, f.order_cost, f.z,
       f.lead_time_demand, f.safety_stock, f.rop_calc, f.reorder_point_manual, f.reorder_point,
       f.eoq, case when f.eoq is not null then greatest(1, ceil(f.eoq / f.pack)) end as eoq_units,
       f.on_hand, f.on_order, f.committed, f.position, f.below_reorder_point,
       case when f.avg_daily > 0 then round(f.position / f.avg_daily, 1) end as days_of_supply,
       -- Continuous review: when position reaches the reorder point, order EOQ
       -- (or enough to get back above the reorder point, if that is more).
       case when f.below_reorder_point
            then greatest(1, ceil(greatest(coalesce(f.eoq, 0), f.reorder_point - f.position + f.avg_daily) / f.pack)) * f.pack end as suggested_qty,
       case when f.below_reorder_point
            then greatest(1, ceil(greatest(coalesce(f.eoq, 0), f.reorder_point - f.position + f.avg_daily) / f.pack)) end as suggested_units,
       -- Date the position is expected to reach the reorder point.
       case when f.avg_daily > 0
            then f.today + greatest(0, floor((f.position - f.reorder_point) / f.avg_daily))::int end as order_by_date,
       -- Periodic review: order up to the target level every R days.
       f.r_days as review_interval_days, f.order_up_to,
       case when f.avg_daily > 0 and f.order_up_to > f.position
            then ceil((f.order_up_to - f.position) / f.pack) end as review_units,
       case when f.avg_daily > 0 and f.order_up_to > f.position
            then ceil((f.order_up_to - f.position) / f.pack) * f.pack end as review_qty,
       f.order_cost_source
  from fin f;

grant select on public.v_reorder_plan to authenticated;
