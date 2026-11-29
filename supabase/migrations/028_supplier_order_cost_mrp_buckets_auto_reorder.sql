-- =============================================================================
-- 028_supplier_order_cost_mrp_buckets_auto_reorder.sql
--
-- 1) Ordering cost per supplier: suppliers.ordering_cost (blank = the
--    "Ordering cost per PO" setting). EOQ uses the item's preferred supplier's
--    cost; v_reorder_plan adds order_cost_source (supplier / default / setup).
-- 2) MRP in weekly or daily periods with an optional forecast
--    (mrp_parent_buckets / mrp_component_buckets); mrp_parent_plan and
--    mrp_component_plan stay as they were (weekly, confirmed orders only).
-- 3) Auto-reorder (setting auto_reorder, off by default): draft purchase
--    orders for items at their reorder point, waiting for approval.
-- Needs 001-027. Safe to run more than once.
-- =============================================================================

-- ---------------------------------------------------------------------------
-- 1) Ordering cost per supplier
-- ---------------------------------------------------------------------------
alter table public.suppliers add column if not exists ordering_cost numeric(10,2) check (ordering_cost >= 0);
comment on column public.suppliers.ordering_cost is 'Cost to place and receive one PO with this supplier (S in EOQ). Null = the ordering_cost setting.';

-- Same as 010 except the ordering cost (and a new last column, order_cost_source).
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
  select l.item_id, sum(l.qty - l.qty_fulfilled) as qty
    from public.sales_order_lines l join public.sales_orders so on so.id = l.so_id
   where so.status = 'placed'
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

-- ---------------------------------------------------------------------------
-- 2) MRP in weekly OR daily buckets, with an optional forecast.
--    p_period_days = 7: weeks starting Monday of this week (as before);
--    p_period_days = 1: days starting today. Overdue demand lands in period 0.
--    p_forecast: each period's gross demand = the larger of the confirmed
--    orders and the forecast (average daily sales over demand_history_days x
--    days in the period; period 0 counts from today).
--    Otherwise the same netting as 008: demand - finished stock - open
--    production orders, whole plates, cumulative running max.
-- ---------------------------------------------------------------------------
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
         coalesce(i.lead_time_days, 0) as lead, p.today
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
       n.need_date - n.lead,
       n.lead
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
         greatest(coalesce(mo.due_date - coalesce(i.lead_time_days, 0), p.today), p.today),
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

-- The 008 functions keep their names and columns (weekly, confirmed orders only).
create or replace function public.mrp_parent_plan(p_weeks int default 4)
returns table (
  item_id uuid, week_no int, week_start date,
  gross_demand numeric, on_hand numeric, scheduled_output numeric,
  projected_balance numeric, net_requirement numeric,
  planned_plates int, planned_qty numeric,
  need_date date, start_by date, lead_days int)
language sql stable
set search_path = public, pg_temp
as $$
  select b.item_id, b.period_no, b.period_start, b.gross_demand, b.on_hand, b.scheduled_output,
         b.projected_balance, b.net_requirement, b.planned_plates, b.planned_qty,
         b.need_date, b.start_by, b.lead_days
    from public.mrp_parent_buckets(p_weeks, 7, false) b;
$$;

create or replace function public.mrp_component_plan(p_weeks int default 4)
returns table (
  item_id uuid, week_no int, week_start date,
  gross_requirement numeric, scheduled_receipts numeric, on_hand numeric,
  projected_balance numeric, net_requirement numeric,
  planned_order_qty numeric, planned_order_units numeric,
  purchase_uom text, stock_per_purchase_unit numeric,
  need_date date, order_by_date date, lead_days int,
  supplier_id uuid, unit_cost numeric)
language sql stable
set search_path = public, pg_temp
as $$
  select * from public.mrp_component_buckets(p_weeks, 7, false);
$$;

-- ---------------------------------------------------------------------------
-- 3) Auto-reorder: when the setting is on, every purchased item at or below
--    its reorder point gets a DRAFT purchase order (suggested quantity, its
--    preferred supplier), one draft per supplier. A person approves and sends
--    it. Items already on a draft or open order are skipped (open orders lift
--    the position above the reorder point; drafts are checked here).
--    Returns how many drafts it created. Staff screens call it when they see
--    an item at its reorder point.
-- ---------------------------------------------------------------------------
insert into public.settings (key, value, type, category, label, description) values
  ('auto_reorder', 'false', 'boolean', 'ordering', 'Auto-reorder (creates draft POs)',
   'When true, items that reach their reorder point get a draft purchase order for their preferred supplier. Drafts wait for a person to approve and send them.')
on conflict (key) do nothing;

create or replace function public.auto_reorder()
returns int
language plpgsql security definer
set search_path = public, pg_temp
as $$
declare
  s       record;
  v_n     int := 0;
begin
  perform public._require_staff();
  if coalesce(public.setting_text('auto_reorder'), 'false') <> 'true' then return 0; end if;
  perform pg_advisory_xact_lock(hashtext('auto_reorder'));

  for s in
    select r.supplier_id,
           jsonb_agg(jsonb_build_object('item_id', r.item_id, 'qty', r.suggested_units, 'need_date', r.order_by_date + r.lead_days)
                     order by r.name) as lines
      from v_reorder_plan r
     where r.below_reorder_point and r.replenish_by = 'purchase' and r.supplier_id is not null
       and exists (select 1 from suppliers su where su.id = r.supplier_id and su.is_active)
       and coalesce(r.suggested_units, 0) > 0
       and not exists (select 1 from purchase_order_lines l join purchase_orders po on po.id = l.po_id
                        where l.item_id = r.item_id and po.status = 'draft')
     group by r.supplier_id
  loop
    perform public.create_purchase_order(jsonb_build_object(
      'supplier_id', s.supplier_id, 'source', 'reorder', 'send', false,
      'notes', 'Auto-reorder draft: check the quantities, then send', 'lines', s.lines));
    v_n := v_n + 1;
  end loop;
  return v_n;
end;
$$;

revoke execute on function public.mrp_parent_buckets(int, int, boolean), public.mrp_component_buckets(int, int, boolean),
  public.auto_reorder() from public, anon;
grant execute on function public.mrp_parent_buckets(int, int, boolean), public.mrp_component_buckets(int, int, boolean),
  public.auto_reorder() to authenticated;
