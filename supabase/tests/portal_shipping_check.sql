-- =============================================================================
-- portal_shipping_check.sql — customers can choose shipping in the portal (035). ROLLED BACK.
-- Success = "PORTAL SHIPPING CHECKS PASSED".
--   * ship: from the Fulfillment center, to the customer's state on file, with a
--     shipping charge; a ship-to state given at checkout wins
--   * pickup still works as before (no shipping charge)
--   * placing a shipped order saves it as shipped
--   * a bad ship-to state is refused
-- =============================================================================
begin;

insert into customers (name, state, email) values ('Portal Ship Test', 'AZ', 'portal.ship@example.com');
insert into auth.users (id, email) values ('00000000-0000-0000-0000-0000000000e7', 'portal.ship@example.com');

set local role authenticated;
select set_config('request.jwt.claims', '{"sub":"00000000-0000-0000-0000-0000000000e7","role":"authenticated"}', true);

do $$
declare
  v_ff   uuid := (select id from locations where code = 'FULFILLMENT');
  v_cp   uuid := (select id from locations where code = 'CAMPUS');
  item   uuid := (select id from items where sku = 'DRG-RED');
  lines  jsonb;
  q      jsonb;
  so     uuid;
  v_ok   boolean;
begin
  assert public.my_customer_id() is not null, 'the test login is linked to its customer';
  lines := jsonb_build_array(jsonb_build_object('item_id', item, 'qty', 1));

  q := portal_quote_order(jsonb_build_object('fulfillment_method', 'ship', 'lines', lines));
  assert q->>'fulfillment_method' = 'ship' and (q->>'location_id')::uuid = v_ff and q->>'ship_state' = 'AZ',
    format('ship: from fulfillment to the state on file: %s', q - 'lines');
  assert (q->>'shipping_amount')::numeric > 0, format('ship: a shipping charge: %s', q->>'shipping_amount');

  q := portal_quote_order(jsonb_build_object('fulfillment_method', 'ship', 'ship_state', 'ut', 'lines', lines));
  assert q->>'ship_state' = 'UT', format('ship-to state given at checkout wins: %s', q->>'ship_state');

  q := portal_quote_order(jsonb_build_object('location_id', v_cp, 'lines', lines));
  assert q->>'fulfillment_method' = 'pickup' and (q->>'location_id')::uuid = v_cp and coalesce((q->>'shipping_amount')::numeric, 0) = 0,
    format('pickup unchanged: %s', q - 'lines');

  so := portal_place_order(jsonb_build_object('fulfillment_method', 'ship', 'lines', lines));
  assert (select fulfillment_method || '/' || ship_state from sales_orders where id = so) = 'ship/AZ', 'saved as shipped to AZ';

  v_ok := false;
  begin perform portal_quote_order(jsonb_build_object('fulfillment_method', 'ship', 'ship_state', 'Arizona', 'lines', lines));
  exception when others then v_ok := sqlerrm like '%ship-to state%'; end;
  assert v_ok, 'a bad ship-to state is refused';
end $$;
reset role;

do $$ begin raise notice 'PORTAL SHIPPING CHECKS PASSED'; end $$;
rollback;
