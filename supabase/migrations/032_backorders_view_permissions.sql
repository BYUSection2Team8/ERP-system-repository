-- =============================================================================
-- 032_backorders_view_permissions.sql — fix "permission denied for function
-- _local_date" (Dashboard, Sales orders, Backorders, order pages)
--
-- 031 made v_backorders call public._local_date(). That helper is internal
-- (only the database's own functions may run it), and the view runs as the
-- signed-in user (security_invoker), so every screen reading backorders failed.
-- Same rule as 031, with the local date worked out inline from the time_zone
-- setting (setting_text / setting_num are open to signed-in users, like in the
-- other views). Safe to run again.
-- =============================================================================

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
     and coalesce(so.need_date, (so.order_date at time zone tz.zone)::date)
         <= (now() at time zone tz.zone)::date + coalesce(i.lead_time_days, 0)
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
