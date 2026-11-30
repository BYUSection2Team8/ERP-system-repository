-- =============================================================================
-- 031_due_backorders.sql — only orders that are due count as backorders
--
-- Before: every open sales-order line that today's stock at its location could
-- not cover was a backorder, even if the customer needs it weeks from now. A
-- month of simulated demand (030) therefore showed almost everything as
-- backordered.
--
-- Now a line is a backorder only when it is short AND due: its need date (or the
-- order date when there is none) is on or before
--     today + the item's lead time + backorder_window_days (setting, default 3).
-- Orders due later are simply scheduled: MRP plans them, and they become
-- backorders only if they are still short when they come due. Stock is shared
-- first-come-first-served among the due lines only, so a far-future order does
-- not take stock away from one needed this week.
--
-- Same columns as before, so the Backorders page, Sales orders, the Dashboard,
-- order tracking and the customer portal all follow automatically.
-- Safe to run again.
-- =============================================================================

insert into public.settings (key, value, type, category, label, description) values
  ('backorder_window_days', '3', 'number', 'sales', 'Backorder window (days)',
   'An open order counts as backordered only when it is short and needed within its item''s lead time plus this many days.')
on conflict (key) do nothing;

create or replace view public.v_backorders with (security_invoker = true) as
with lines as (
  select l.id as so_line_id, so.id as so_id, so.order_no, so.customer_id, so.location_id,
         l.item_id, so.order_date, so.need_date, l.line_no,
         l.qty - l.qty_fulfilled as qty_open
    from public.sales_order_lines l
    join public.sales_orders so on so.id = l.so_id
    join public.items i on i.id = l.item_id
   where so.status = 'placed' and l.qty > l.qty_fulfilled
     and coalesce(so.need_date, public._local_date(so.order_date))
         <= public._local_date(now()) + coalesce(i.lead_time_days, 0)
            + coalesce(public.setting_num('backorder_window_days'), 3)::int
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
