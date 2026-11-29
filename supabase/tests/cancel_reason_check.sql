-- =============================================================================
-- cancel_reason_check.sql — cancelling a sales order needs a reason (029). ROLLED BACK.
-- Success = "CANCEL REASON CHECKS PASSED".
--   * no reason / blank reason -> refused, order stays placed
--   * a reason with spaces -> cancelled, reason saved trimmed
-- =============================================================================
begin;

do $$
declare
  so uuid := (select id from sales_orders where status = 'placed' order by order_no limit 1);
  v_ok boolean;
begin
  assert so is not null, 'the history leaves placed orders to cancel';

  v_ok := false;
  begin perform cancel_sales_order(so); exception when others then v_ok := sqlerrm like '%reason%'; end;
  assert v_ok, 'no reason refused';
  v_ok := false;
  begin perform cancel_sales_order(so, '   '); exception when others then v_ok := sqlerrm like '%reason%'; end;
  assert v_ok, 'blank reason refused';
  assert (select status from sales_orders where id = so) = 'placed', 'still placed after the refusals';

  perform cancel_sales_order(so, '  customer changed plans ');
  assert (select status || '/' || cancel_reason from sales_orders where id = so) = 'cancelled/customer changed plans',
    'cancelled with the trimmed reason';
end $$;

do $$ begin raise notice 'CANCEL REASON CHECKS PASSED'; end $$;
rollback;
