-- =============================================================================
-- 035_portal_shipping.sql — customers can choose shipping in the portal
--
-- _portal_order_payload (last changed in 027) always built a PICKUP order. Now
-- p.fulfillment_method may be 'pickup' (default, as before: a pickup location
-- is required) or 'ship': the order ships from the Fulfillment center to the
-- ship-to state (p.ship_state, else the customer's state on file), which
-- drives sales tax and the zone shipping charge exactly like staff orders.
-- portal_quote_order and portal_place_order use this function, so the price
-- shown is the price saved. Same as 027 otherwise. Safe to run again.
-- =============================================================================

create or replace function public._portal_order_payload(p jsonb)
returns jsonb
language plpgsql stable security definer
set search_path = public, pg_temp
as $$
declare
  v_cust  customers%rowtype;
  v_loc   locations%rowtype;
  v_item  items%rowtype;
  v_today date := public._local_date(now());
  v_lines jsonb := '[]'::jsonb;
  v_units numeric := 0;
  v_qty   numeric;
  v_need  date;
  v_dtype text := 'none';
  v_promo text;
  v_ppct  numeric;
  v_method text := lower(coalesce(nullif(trim(p->>'fulfillment_method'), ''), 'pickup'));
  v_state  text;
  r       jsonb;
begin
  if auth.uid() is null then
    raise exception 'Please sign in first.' using errcode = '42501';
  end if;
  select c.* into v_cust from customers c where c.id = public.my_customer_id() and c.is_active;
  if not found then
    raise exception 'Your login is not linked to a customer account yet. Please contact Poulson Prints.';
  end if;
  if jsonb_typeof(p->'lines') is distinct from 'array' or jsonb_array_length(p->'lines') = 0 then
    raise exception 'Add at least one item to your order.';
  end if;
  if jsonb_array_length(p->'lines') > 50 then
    raise exception 'Please keep an online order to 50 lines or fewer.';
  end if;

  if v_method not in ('pickup', 'ship') then raise exception 'Choose pickup or shipping.'; end if;
  if v_method = 'ship' then
    -- Shipped orders leave from the Fulfillment center; tax and postage follow the state.
    select l.* into v_loc from locations l where l.code = 'FULFILLMENT' and l.is_active;
    if not found then raise exception 'Shipping is not available right now. Please choose pickup.'; end if;
    v_state := upper(trim(coalesce(nullif(trim(p->>'ship_state'), ''), v_cust.state, '')));
    if v_state !~ '^[A-Z]{2}$' then raise exception 'Enter the ship-to state (needed for sales tax).'; end if;
  else
    select l.* into v_loc from locations l
     where l.id = case when coalesce(p->>'location_id', '') ~ '^[0-9a-fA-F-]{36}$' then (p->>'location_id')::uuid end
       and l.is_active and l.is_sellable and l.kind in ('retail','storage');
    if not found then raise exception 'Choose a pickup location.'; end if;
  end if;

  for r in select * from jsonb_array_elements(p->'lines') loop
    if coalesce(r->>'item_id', '') !~ '^[0-9a-fA-F-]{36}$' then
      raise exception 'One of the items is not available to order online.';
    end if;
    select i.* into v_item from items i where i.id = (r->>'item_id')::uuid;
    if not found or v_item.category <> 'product' or not v_item.is_active or v_item.price is null
       or v_item.stocking_policy = 'not_sold' or v_item.is_custom
       or not public._in_season(v_item.stocking_policy, v_item.season_start, v_item.season_end, v_today) then
      raise exception 'One of the items is not available to order online.';
    end if;
    if coalesce(r->>'qty', '') !~ '^\s*\d+\s*$' then
      raise exception 'Quantity of % must be a whole number.', v_item.name;
    end if;
    v_qty := (r->>'qty')::numeric;
    if v_qty < 1 then raise exception 'Quantity of % must be at least 1.', v_item.name; end if;
    if v_qty > 500 then
      raise exception 'For more than 500 of % please contact us for a bulk quote.', v_item.name;
    end if;
    v_units := v_units + v_qty;
    v_lines := v_lines || jsonb_build_object('item_id', v_item.id, 'qty', v_qty);
  end loop;

  if coalesce(p->>'need_date', '') <> '' then
    if p->>'need_date' !~ '^\d{4}-\d{2}-\d{2}$' then raise exception 'Enter a valid date you need the order by.'; end if;
    v_need := (p->>'need_date')::date;
    if v_need < v_today then raise exception 'The date you need it by cannot be in the past.'; end if;
  end if;

  if v_cust.segment = 'business' and v_units >= public.setting_num('business_discount_min_units') then
    v_dtype := 'business';
  end if;

  -- Promo code (BYU, PASSWORD, ...): one discount per order, the best one applies.
  if coalesce(trim(p->>'promo_code'), '') <> '' then
    v_ppct := public._promo_pct(p->>'promo_code');
    if v_ppct > (case v_dtype when 'business' then public.setting_num('business_discount_pct') else 0 end) then
      v_dtype := 'promo';
      v_promo := upper(trim(p->>'promo_code'));
    end if;
  end if;

  return jsonb_build_object(
    'customer_id', v_cust.id, 'channel', 'portal', 'fulfillment_method', v_method, 'ship_state', v_state,
    'location_id', v_loc.id, 'discount_type', v_dtype,
    'payment_method', case when v_cust.terms_days > 0 then 'account' else 'card' end,
    'promo_code', v_promo,
    'need_date', v_need, 'notes', left(nullif(trim(p->>'notes'), ''), 500),
    'lines', v_lines);
end;
$$;
