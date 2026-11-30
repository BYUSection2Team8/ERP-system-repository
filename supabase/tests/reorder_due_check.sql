-- =============================================================================
-- reorder_due_check.sql — reorder planning counts only orders due soon (033). ROLLED BACK.
-- Success = "REORDER DUE CHECKS PASSED".
--   * an order needed in 30 days does not lower a stocked item's position
--   * an order needed tomorrow does (committed goes up by its quantity)
--   * a staff login can read v_reorder_plan (the bell and Reorder planning)
-- =============================================================================
begin;

do $$
declare
  v_today date := (now() at time zone public.setting_text('time_zone'))::date;
  item  uuid := (select id from items where sku = 'DRG-RED');
  cust  uuid := (select id from customers where state is not null order by name limit 1);
  c0 numeric; c1 numeric; c2 numeric;
begin
  assert item is not null and cust is not null, 'DRG-RED and a customer exist';
  c0 := (select committed from v_reorder_plan where item_id = item);

  perform create_sales_order(jsonb_build_object('customer_id', cust, 'need_date', v_today + 30,
            'lines', jsonb_build_array(jsonb_build_object('item_id', item, 'qty', 5))));
  c1 := (select committed from v_reorder_plan where item_id = item);
  assert c1 = c0, format('an order due in 30 days is left to MRP: committed %s -> %s', c0, c1);

  perform create_sales_order(jsonb_build_object('customer_id', cust, 'need_date', v_today + 1,
            'lines', jsonb_build_array(jsonb_build_object('item_id', item, 'qty', 5))));
  c2 := (select committed from v_reorder_plan where item_id = item);
  assert c2 = c0 + 5, format('an order due tomorrow is committed: %s -> %s', c0, c2);
end $$;

insert into auth.users (id, email) values ('00000000-0000-0000-0000-0000000000d2', 'reorder.staff@example.com');
update profiles set role = 'staff' where id = '00000000-0000-0000-0000-0000000000d2';
set local role authenticated;
select set_config('request.jwt.claims', '{"sub":"00000000-0000-0000-0000-0000000000d2","role":"authenticated"}', true);
do $$
declare n int;
begin
  select count(*) into n from v_reorder_plan;
  assert n > 0, 'staff can read v_reorder_plan';
end $$;
reset role;

do $$ begin raise notice 'REORDER DUE CHECKS PASSED'; end $$;
rollback;
