-- =============================================================================
-- due_backorders_check.sql — only due orders count as backorders (031). ROLLED BACK.
-- Success = "DUE BACKORDER CHECKS PASSED".
--   * a short order needed in 30 days is NOT a backorder (it is just scheduled)
--   * the same short order needed today IS a backorder
--   * a far-future order does not take stock from orders that are due
--   * the backorder_window_days setting exists
-- =============================================================================
begin;

do $$
declare
  v_ff    uuid := (select id from locations where code = 'FULFILLMENT');
  v_today date := public._local_date(now());
  item    uuid;
  cust    uuid := (select id from customers where state is not null order by name limit 1);
  oh      numeric;
  before_bo numeric;
  far     uuid;
  soon    uuid;
begin
  -- The window is editable in Settings (default 3); any value works for the cases below.
  assert public.setting_num('backorder_window_days') >= 0, 'backorder window setting exists';
  assert cust is not null, 'a customer to order for';

  -- A made-to-order product: the fulfillment center keeps little or none of it.
  select i.id into item from items i
   where i.category = 'product' and i.stocking_policy = 'make_to_order' and i.is_active
   order by i.sku limit 1;
  assert item is not null, 'a made-to-order product';
  oh := coalesce((select sum(qty) from inventory_txn where item_id = item and location_id = v_ff), 0);
  before_bo := coalesce((select sum(qty_backordered) from v_backorders where item_id = item and location_id = v_ff), 0);

  -- Needed in 30 days and more than we have: scheduled, not backordered.
  far := create_sales_order(jsonb_build_object('customer_id', cust, 'need_date', v_today + 30,
           'lines', jsonb_build_array(jsonb_build_object('item_id', item, 'qty', oh + 2))));
  assert (select location_id from sales_orders where id = far) = v_ff, 'ships from fulfillment';
  assert not exists (select 1 from v_backorders where so_id = far), 'an order due in 30 days is not a backorder';
  assert coalesce((select sum(qty_backordered) from v_backorders where item_id = item and location_id = v_ff), 0) = before_bo,
    'a far-future order does not change the backorders that are due';

  -- Needed today and short: backordered.
  soon := create_sales_order(jsonb_build_object('customer_id', cust, 'need_date', v_today,
           'lines', jsonb_build_array(jsonb_build_object('item_id', item, 'qty', oh + 2))));
  assert exists (select 1 from v_backorders where so_id = soon and qty_backordered > 0), 'an order due today and short is a backorder';
  assert (select est_available_date from v_backorders where so_id = soon) is not null, 'it has an estimated date';

  -- The far order becomes a backorder once it comes due.
  update sales_orders set need_date = v_today + 1 where id = far;
  assert exists (select 1 from v_backorders where so_id = far), 'the far order is a backorder once it is due';
end $$;

-- 032: the screens read v_backorders as the signed-in user, so a staff login
-- must be able to query it (031 failed here with "permission denied for _local_date").
insert into auth.users (id, email) values ('00000000-0000-0000-0000-0000000000d1', 'due.staff@example.com');
update profiles set role = 'staff' where id = '00000000-0000-0000-0000-0000000000d1';
set local role authenticated;
select set_config('request.jwt.claims', '{"sub":"00000000-0000-0000-0000-0000000000d1","role":"authenticated"}', true);
do $$
declare n int;
begin
  select count(*) into n from v_backorders;
  assert n >= 0, 'staff can read v_backorders';
end $$;
reset role;

do $$ begin raise notice 'DUE BACKORDER CHECKS PASSED'; end $$;
rollback;
