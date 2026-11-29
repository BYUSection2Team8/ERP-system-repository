-- =============================================================================
-- 029_cancel_reason_required.sql — staff must give a reason to cancel a sales
-- order (DEMO.md bug #10). Same function as 004 plus the reason check; the
-- reason is trimmed before it is saved. The customer portal cancels through
-- portal_cancel_order (012), which already records its own reason.
-- =============================================================================

create or replace function public.cancel_sales_order(p_so_id uuid, p_reason text default null, p_at timestamptz default null)
returns void
language plpgsql security definer
set search_path = public, pg_temp
as $$
declare
  so       sales_orders%rowtype;
  v_at     timestamptz := coalesce(p_at, now());
  v_reason text := nullif(btrim(p_reason), '');
begin
  perform public._require_staff();
  if v_reason is null then
    raise exception 'Give a reason for cancelling the order.';
  end if;
  select * into so from sales_orders where id = p_so_id for update;
  if not found then raise exception 'Unknown sales order.'; end if;
  if so.status <> 'placed' then
    raise exception 'Order % is %; only placed orders can be cancelled (use a return instead).', so.order_no, so.status;
  end if;
  update sales_orders set status = 'cancelled', cancelled_at = v_at, cancel_reason = v_reason where id = so.id;
  update production_orders set status = 'cancelled', notes = coalesce(notes || ' ', '') || '(order cancelled)'
   where so_id = so.id and status = 'planned';
  perform public._log('sales_order.cancelled', 'sales_order', so.id,
    so.order_no || ' cancelled: ' || v_reason, '/sales/' || so.id, v_at);
end;
$$;
