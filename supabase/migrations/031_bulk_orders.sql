-- 031: bulk / custom orders in the admin (Dec 19, 2026).
--
-- Why: big gift orders (e.g. Jia's 40 boxes for Christmas) had to be split into 14 orders,
-- because one order could hold only 3 boxes. The owner wants them as ONE order.
--
-- What this does:
-- 1. orders.bulk: a bulk / custom order, added by the owner in the admin. It
--    * can hold up to 300 boxes (normal orders: 10 in the admin, 3 on the website),
--    * does NOT use up the weekly 15-per-flavor cap, so the website keeps selling that Sunday
--      (the Bake plan still counts its cookies, because they still need baking),
--    * can be put on a Sunday that has passed, to record an order after the fact.
-- 2. orders.custom_price: the owner typed the total herself (e.g. a family price). Every box and
--    single in the order is scaled by the same amount, so the Sales page still splits the money
--    per flavor and the order total is exactly what was typed. Bulk orders only.
-- 3. order_boxes.position may now go up to 300 (was 3). The website's own limit is unchanged:
--    place_order still refuses more than max_boxes_per_order() (3).
-- 4. admin_create_order / admin_update_order take p_bulk / p_custom_total; flavor_reserved,
--    admin_set_order_status and admin_orders know about bulk.
-- Safe to run more than once (drops and recreates the two order functions with the new arguments).

-- 1-2. New columns ---------------------------------------------------------------------------
alter table public.orders add column if not exists bulk boolean not null default false;
alter table public.orders add column if not exists custom_price boolean not null default false;

-- 3. More boxes per order (admin bulk orders) --------------------------------------------------
alter table public.order_boxes drop constraint if exists order_boxes_position_check;
alter table public.order_boxes add constraint order_boxes_position_check check (position between 1 and 300);

-- 4a. Weekly cap: bulk orders don't count ------------------------------------------------------
create or replace function public.flavor_reserved(p_sunday date)
returns table (flavor_id bigint, slug text, name text, weekly_cap int, reserved int, remaining int)
language sql stable set search_path = ''
as $$
  select f.id, f.slug, f.name, f.weekly_cap,
         coalesce(r.qty, 0)::int,
         case when f.hidden or f.sold_out then 0
              else greatest(f.weekly_cap - coalesce(r.qty, 0), 0) end::int
  from public.flavors f
  left join (
    select i.flavor_id, sum(i.qty) as qty
    from public.order_items i
    join public.orders o on o.id = i.order_id
    where o.sunday_date = p_sunday
      and not o.bulk                     -- bulk / custom orders don't use up the weekly cap (031)
      and (o.status = 'paid' or (o.status = 'pending' and o.expires_at > now()))
    group by i.flavor_id
  ) r on r.flavor_id = f.id
  where f.active
  order by f.id
$$;

-- 4b. Add an order (adds p_bulk, p_custom_total) ---------------------------------------------
drop function if exists public.admin_create_order(date, text, text, text, text, text, text, jsonb, jsonb, text, text, text, text, boolean);
create or replace function public.admin_create_order(
  p_sunday date, p_name text, p_phone text, p_ig_handle text, p_source text,
  p_fulfillment text, p_address text, p_boxes jsonb, p_singles jsonb,
  p_payment text, p_payment_method text default null, p_gcash_ref text default null,
  p_note text default null, p_allow_over_cap boolean default false,
  p_bulk boolean default false, p_custom_total numeric default null)
returns table (ref_code text, total numeric, sunday_date date)
language plpgsql security definer set search_path = ''
as $$
#variable_conflict use_column
declare
  v_name     text := btrim(coalesce(p_name, ''));
  v_phone    text := nullif(btrim(coalesce(p_phone, '')), '');
  v_ig       text := nullif(btrim(coalesce(p_ig_handle, '')), '');
  v_address  text := nullif(btrim(coalesce(p_address, '')), '');
  v_ref_in   text := nullif(regexp_replace(coalesce(p_gcash_ref, ''), '\D', '', 'g'), '');
  v_boxes    jsonb := coalesce(p_boxes, '[]'::jsonb);
  v_singles  jsonb := coalesce(p_singles, '[]'::jsonb);
  v_today    date := (now() at time zone 'Asia/Manila')::date;
  v_box      jsonb;
  v_pos      bigint;
  v_prices   numeric[] := '{}';
  v_price    numeric;
  v_total    numeric := 0;
  v_cookies  bigint := 0;
  v_bulk     boolean := coalesce(p_bulk, false);
  v_factor   numeric := 1;                -- custom price / website price (1 = website prices)
  v_s_total  numeric := 0;
  v_s_count  bigint := 0;
  v_need     record;
  v_over     text := '';
  v_left     int;
  v_fname    text;
  v_ref      text;
  v_order_id bigint;
  v_box_id   bigint;
  v_alphabet text := 'ABCDEFGHJKLMNPQRSTUVWXYZ23456789';
  v_bytes    bytea;
  i          int;
begin
  if not public.is_admin() then
    raise exception 'Not authorized' using errcode = '42501';
  end if;

  -- ---- Checks ------------------------------------------------------------------
  if p_sunday is null or extract(dow from p_sunday) <> 0 then
    raise exception 'Pick a Sunday.' using hint = 'invalid_sunday';
  end if;
  if p_sunday < v_today and not v_bulk then        -- bulk orders can be recorded after the fact
    raise exception 'That Sunday has already passed.' using hint = 'invalid_sunday';
  end if;
  if v_name = '' or char_length(v_name) > 100 then
    raise exception 'Enter the customer''s name.' using hint = 'invalid_name';
  end if;
  if v_phone is not null and char_length(v_phone) not between 7 and 20 then
    raise exception 'That phone number doesn''t look right (or leave it blank).' using hint = 'invalid_phone';
  end if;
  if p_source is null or p_source not in ('instagram', 'messenger', 'walk_in', 'other') then
    raise exception 'Where did this order come from?' using hint = 'invalid_source';
  end if;
  if p_fulfillment is null or p_fulfillment not in ('pickup', 'delivery') then
    raise exception 'Choose pickup or delivery.' using hint = 'invalid_fulfillment';
  end if;
  if p_fulfillment = 'delivery' and v_address is null then
    raise exception 'Enter the delivery address.' using hint = 'address_required';
  end if;
  if p_fulfillment = 'pickup' then v_address := null; end if;
  if p_payment is null or p_payment not in ('paid', 'unpaid', 'pay_on_day') then
    raise exception 'Say whether it''s paid.' using hint = 'invalid_payment';
  end if;
  if p_payment = 'paid' and (p_payment_method is null or p_payment_method not in ('gcash', 'bank', 'cash', 'other')) then
    raise exception 'How was it paid? GCash, bank, cash or other.' using hint = 'invalid_payment';
  end if;
  if v_ref_in is not null and v_ref_in !~ '^[0-9]{10,15}$' then
    raise exception 'A GCash reference is 10 to 15 digits (or leave it blank).' using hint = 'invalid_gcash_ref';
  end if;
  if v_ref_in is not null and exists (select 1 from public.orders o where o.gcash_ref = v_ref_in) then
    raise exception 'That GCash reference is already on another order.' using hint = 'duplicate_gcash_ref';
  end if;
  if char_length(coalesce(p_note, '')) > 500 then
    raise exception 'Note must be 500 characters or fewer.' using hint = 'too_long';
  end if;
  if jsonb_typeof(v_boxes) is distinct from 'array'
     or jsonb_array_length(v_boxes) > (case when v_bulk then 300 else 10 end) then
    raise exception 'Up to % boxes per order.', case when v_bulk then 300 else 10 end using hint = 'invalid_boxes';
  end if;
  if p_custom_total is not null and not v_bulk then
    raise exception 'A custom price is only for bulk orders.' using hint = 'invalid_price';
  end if;
  if p_custom_total is not null and (p_custom_total < 0 or p_custom_total > 1000000) then
    raise exception 'That custom total doesn''t look right.' using hint = 'invalid_price';
  end if;

  -- ---- Price it the same way the website does --------------------------------------
  for v_box, v_pos in
    select b.value, b.ordinality from jsonb_array_elements(v_boxes) with ordinality as b(value, ordinality)
  loop
    if jsonb_typeof(v_box -> 'size') is distinct from 'number' then
      raise exception 'Box % is missing its size.', v_pos using hint = 'invalid_boxes';
    end if;
    if char_length(coalesce(v_box ->> 'gift_note', '')) > 500 then
      raise exception 'The gift note on box % is too long.', v_pos using hint = 'note_too_long';
    end if;
    v_price   := public.quote_box((v_box ->> 'size')::int, v_box -> 'items');   -- raises on any problem
    v_prices  := v_prices || v_price;
    v_total   := v_total + v_price;
    v_cookies := v_cookies + (v_box ->> 'size')::int;
  end loop;

  select s.total, s.cookies into v_s_total, v_s_count from public.quote_singles(v_singles) s;
  v_total   := v_total + v_s_total;
  v_cookies := v_cookies + v_s_count;
  if v_cookies < 1 then
    raise exception 'Add at least one cookie.' using hint = 'empty_order';
  end if;
  -- Custom price: every box and single is scaled by the same amount, so the Sales page
  -- still splits the money per flavor, and the order total is exactly what was typed.
  if p_custom_total is not null and v_total > 0 then
    v_factor := p_custom_total / v_total;
    v_total  := p_custom_total;
  end if;

  -- ---- Weekly cap: same lock + count as the website (bulk orders skip it) -----------
  perform public.expire_stale_orders();
  if not v_bulk then
  perform pg_advisory_xact_lock(hashtext('ajs-cap-' || p_sunday::text));
  for v_need in
    select x.flavor_slug, sum(x.qty)::int as qty
    from (
      select e ->> 'flavor_slug' as flavor_slug, (e ->> 'qty')::int as qty
      from jsonb_array_elements(v_boxes) as bx, jsonb_array_elements(bx -> 'items') as e
      union all
      select e ->> 'flavor_slug', (e ->> 'qty')::int from jsonb_array_elements(v_singles) as e
    ) x
    group by x.flavor_slug
  loop
    select r.remaining, r.name into v_left, v_fname
    from public.flavor_reserved(p_sunday) r where r.slug = v_need.flavor_slug;
    if v_left < v_need.qty then
      v_over := v_over || case when v_over = '' then '' else ', ' end
                || format('%s (%s left, this order has %s)', v_fname, v_left, v_need.qty);
    end if;
  end loop;
  if v_over <> '' and not p_allow_over_cap then
    raise exception 'Over the weekly cap for %: %.', to_char(p_sunday, 'Mon DD'), v_over
      using hint = 'flavor_cap';
  end if;
  end if;

  -- ---- Save it ---------------------------------------------------------------------
  for attempt in 1..10 loop
    v_bytes := decode(replace(gen_random_uuid()::text, '-', ''), 'hex');
    v_ref := 'AJ-';
    for i in 0..5 loop
      v_ref := v_ref || substr(v_alphabet, 1 + (get_byte(v_bytes, i) % 32), 1);
    end loop;
    begin
      insert into public.orders
        (ref_code, sunday_date, name, ig_handle, phone, fulfillment, address, total,
         status, gcash_ref, expires_at, source, payment_method, admin_note, bulk, custom_price)
      values
        (v_ref, p_sunday, v_name, v_ig, v_phone, p_fulfillment, v_address, v_total,
         case when p_payment = 'paid' then 'paid' else 'pending' end,
         v_ref_in,
         case p_payment
           when 'unpaid' then now() + interval '24 hours'
           -- pays on the day: hold the slot until that Sunday, 6pm Manila
           when 'pay_on_day' then (p_sunday + time '18:00') at time zone 'Asia/Manila'
           else now() + interval '24 hours' end,
         p_source,
         case when p_payment = 'paid' then p_payment_method
              when p_payment = 'pay_on_day' then coalesce(p_payment_method, 'cash') else p_payment_method end,
         nullif(btrim(coalesce(p_note, '')), ''),
         v_bulk, p_custom_total is not null)
      returning id into v_order_id;
      exit;
    exception when unique_violation then
      v_order_id := null;
    end;
  end loop;
  if v_order_id is null then
    raise exception 'Something went wrong, please try again.' using hint = 'ref_code_failed';
  end if;

  for v_box, v_pos in
    select b.value, b.ordinality from jsonb_array_elements(v_boxes) with ordinality as b(value, ordinality)
  loop
    insert into public.order_boxes (order_id, position, size, price, gift_note)
    values (v_order_id, v_pos, (v_box ->> 'size')::int, round(v_prices[v_pos] * v_factor, 2),
            nullif(btrim(coalesce(v_box ->> 'gift_note', '')), ''))
    returning id into v_box_id;

    insert into public.order_items (order_id, order_box_id, flavor_id, qty)
    select v_order_id, v_box_id, f.id, a.qty
    from (select x.flavor_slug, sum(x.qty) as qty
          from jsonb_to_recordset(v_box -> 'items') as x(flavor_slug text, qty int) group by x.flavor_slug) a
    join public.flavors f on f.slug = a.flavor_slug;
  end loop;

  if v_s_count > 0 then
    insert into public.order_items (order_id, order_box_id, flavor_id, qty, unit_price)
    select v_order_id, null, f.id, a.qty, round(f.single_price * v_factor, 2)
    from (select x.flavor_slug, sum(x.qty) as qty
          from jsonb_to_recordset(v_singles) as x(flavor_slug text, qty int) group by x.flavor_slug) a
    join public.flavors f on f.slug = a.flavor_slug;
  end if;

  return query select v_ref, v_total, p_sunday;
end $$;

-- 4c. Edit an order (adds p_custom_total; bulk orders skip the cap and may sit on a past Sunday) --
drop function if exists public.admin_update_order(text, text, text, text, text, text, date, jsonb, jsonb, boolean);
create or replace function public.admin_update_order(
  p_ref_code text, p_name text, p_phone text, p_ig_handle text, p_fulfillment text, p_address text,
  p_sunday date default null, p_boxes jsonb default null, p_singles jsonb default null,
  p_allow_over_cap boolean default false, p_custom_total numeric default null)
returns table (ref_code text, total numeric, old_total numeric, sunday_date date)
language plpgsql security definer set search_path = ''
as $$
#variable_conflict use_column
declare
  v_order    public.orders;
  v_name     text := btrim(coalesce(p_name, ''));
  v_phone    text := nullif(btrim(coalesce(p_phone, '')), '');
  v_ig       text := nullif(btrim(coalesce(p_ig_handle, '')), '');
  v_address  text := nullif(btrim(coalesce(p_address, '')), '');
  v_sunday   date;
  v_today    date := (now() at time zone 'Asia/Manila')::date;
  v_items    boolean := p_boxes is not null or p_singles is not null;
  v_boxes    jsonb := coalesce(p_boxes, '[]'::jsonb);
  v_singles  jsonb := coalesce(p_singles, '[]'::jsonb);
  v_live     boolean;
  v_box      jsonb;
  v_pos      bigint;
  v_prices   numeric[] := '{}';
  v_price    numeric;
  v_total    numeric;
  v_cookies  bigint := 0;
  v_s_total  numeric := 0;
  v_s_count  bigint := 0;
  v_need     record;
  v_over     text := '';
  v_box_id   bigint;
  v_factor   numeric := 1;
begin
  if not public.is_admin() then
    raise exception 'Not authorized' using errcode = '42501';
  end if;
  select * into v_order from public.orders
  where ref_code = upper(btrim(coalesce(p_ref_code, ''))) for update;
  if not found then
    raise exception 'Order not found.' using hint = 'order_not_found';
  end if;
  v_sunday := coalesce(p_sunday, v_order.sunday_date);
  v_total  := v_order.total;

  -- ---- Checks ------------------------------------------------------------------
  if v_name = '' or char_length(v_name) > 100 then
    raise exception 'Enter the customer''s name.' using hint = 'invalid_name';
  end if;
  if v_phone is not null and char_length(v_phone) not between 7 and 20 then
    raise exception 'That phone number doesn''t look right.' using hint = 'invalid_phone';
  end if;
  if v_phone is null and v_order.source = 'website' then
    raise exception 'Website orders need a phone number.' using hint = 'invalid_phone';
  end if;
  if char_length(coalesce(v_ig, '')) > 60 then
    raise exception 'Instagram handle is too long.' using hint = 'too_long';
  end if;
  if p_fulfillment is null or p_fulfillment not in ('pickup', 'delivery') then
    raise exception 'Choose pickup or delivery.' using hint = 'invalid_fulfillment';
  end if;
  if p_fulfillment = 'delivery' and v_address is null then
    raise exception 'Enter the delivery address.' using hint = 'address_required';
  end if;
  if char_length(coalesce(v_address, '')) > 300 then
    raise exception 'Address must be 300 characters or fewer.' using hint = 'too_long';
  end if;
  if p_fulfillment = 'pickup' then v_address := null; end if;
  if extract(dow from v_sunday) <> 0 then
    raise exception 'Pick a Sunday.' using hint = 'invalid_sunday';
  end if;
  if v_sunday <> v_order.sunday_date and v_sunday < v_today and not v_order.bulk then
    raise exception 'That Sunday has already passed.' using hint = 'invalid_sunday';
  end if;
  -- A pickup order that's already out for delivery would be stuck: put it back to Ready
  if p_fulfillment = 'pickup' and v_order.prep_status = 'out_for_delivery' then
    update public.orders set prep_status = 'ready' where id = v_order.id;
  end if;

  -- ---- New cookies: price them exactly like a new order ---------------------------
  if v_items then
    if jsonb_typeof(v_boxes) is distinct from 'array'
       or jsonb_array_length(v_boxes) > (case when v_order.bulk then 300 else 10 end) then
      raise exception 'Up to % boxes per order.', case when v_order.bulk then 300 else 10 end using hint = 'invalid_boxes';
    end if;
    v_total := 0;
    for v_box, v_pos in
      select b.value, b.ordinality from jsonb_array_elements(v_boxes) with ordinality as b(value, ordinality)
    loop
      if jsonb_typeof(v_box -> 'size') is distinct from 'number' then
        raise exception 'Box % is missing its size.', v_pos using hint = 'invalid_boxes';
      end if;
      if char_length(coalesce(v_box ->> 'gift_note', '')) > 500 then
        raise exception 'The gift note on box % is too long.', v_pos using hint = 'note_too_long';
      end if;
      v_price   := public.quote_box((v_box ->> 'size')::int, v_box -> 'items');
      v_prices  := v_prices || v_price;
      v_total   := v_total + v_price;
      v_cookies := v_cookies + (v_box ->> 'size')::int;
    end loop;
    select s.total, s.cookies into v_s_total, v_s_count from public.quote_singles(v_singles) s;
    v_total   := v_total + v_s_total;
    v_cookies := v_cookies + v_s_count;
    if v_cookies < 1 then
      raise exception 'An order needs at least one cookie. To drop it, cancel it instead.' using hint = 'empty_order';
    end if;
    -- Custom price (bulk orders only): scale every part so the total is what was typed
    if p_custom_total is not null then
      if not v_order.bulk then
        raise exception 'A custom price is only for bulk orders.' using hint = 'invalid_price';
      end if;
      if p_custom_total < 0 or p_custom_total > 1000000 then
        raise exception 'That custom total doesn''t look right.' using hint = 'invalid_price';
      end if;
      if v_total > 0 then v_factor := p_custom_total / v_total; v_total := p_custom_total; end if;
    end if;
  end if;

  -- ---- Cap: only when it holds cookies and what it holds (or where) changes -------
  v_live := v_order.status = 'paid' or (v_order.status = 'pending' and v_order.expires_at > now());
  if v_live and not v_order.bulk and (v_items or v_sunday <> v_order.sunday_date) then
    perform pg_advisory_xact_lock(hashtext('ajs-cap-' || v_sunday::text));
    for v_need in
      with want as (
        select e ->> 'flavor_slug' as slug, (e ->> 'qty')::int as qty
        from jsonb_array_elements(v_boxes) as bx, jsonb_array_elements(bx -> 'items') as e where v_items
        union all
        select e ->> 'flavor_slug', (e ->> 'qty')::int from jsonb_array_elements(v_singles) as e where v_items
        union all                                                   -- cookies unchanged: what it has now
        select f.slug, i.qty from public.order_items i join public.flavors f on f.id = i.flavor_id
        where i.order_id = v_order.id and not v_items
      )
      select f.name, f.weekly_cap, sum(w.qty)::int as qty,
             coalesce((select sum(i.qty) from public.order_items i join public.orders o on o.id = i.order_id
                       where i.flavor_id = f.id and o.sunday_date = v_sunday and o.id <> v_order.id and not o.bulk
                         and (o.status = 'paid' or (o.status = 'pending' and o.expires_at > now()))), 0)::int as others
      from want w join public.flavors f on f.slug = w.slug
      group by f.id, f.name, f.weekly_cap
    loop
      if v_need.others + v_need.qty > v_need.weekly_cap then
        v_over := v_over || case when v_over = '' then '' else ', ' end
                  || format('%s (%s left, this order has %s)', v_need.name,
                            greatest(v_need.weekly_cap - v_need.others, 0), v_need.qty);
      end if;
    end loop;
    if v_over <> '' and not p_allow_over_cap then
      raise exception 'Over the weekly cap for %: %.', to_char(v_sunday, 'Mon DD'), v_over using hint = 'flavor_cap';
    end if;
  end if;

  -- ---- Save --------------------------------------------------------------------------
  update public.orders
     set name = v_name, phone = v_phone, ig_handle = v_ig, fulfillment = p_fulfillment,
         address = v_address, sunday_date = v_sunday, total = v_total,
         custom_price = case when v_items then p_custom_total is not null else custom_price end,
         -- "pays on the day" holds the slot until that Sunday 6pm: follow the move
         expires_at = case when status = 'pending' and v_sunday <> v_order.sunday_date
                             and expires_at = (v_order.sunday_date + time '18:00') at time zone 'Asia/Manila'
                           then (v_sunday + time '18:00') at time zone 'Asia/Manila' else expires_at end
   where id = v_order.id;

  if v_items then
    delete from public.order_items where order_id = v_order.id;      -- singles + box cookies
    delete from public.order_boxes where order_id = v_order.id;
    for v_box, v_pos in
      select b.value, b.ordinality from jsonb_array_elements(v_boxes) with ordinality as b(value, ordinality)
    loop
      insert into public.order_boxes (order_id, position, size, price, gift_note)
      values (v_order.id, v_pos, (v_box ->> 'size')::int, round(v_prices[v_pos] * v_factor, 2),
              nullif(btrim(coalesce(v_box ->> 'gift_note', '')), ''))
      returning id into v_box_id;
      insert into public.order_items (order_id, order_box_id, flavor_id, qty)
      select v_order.id, v_box_id, f.id, a.qty
      from (select x.flavor_slug, sum(x.qty) as qty
            from jsonb_to_recordset(v_box -> 'items') as x(flavor_slug text, qty int) group by x.flavor_slug) a
      join public.flavors f on f.slug = a.flavor_slug;
    end loop;
    if v_s_count > 0 then
      insert into public.order_items (order_id, order_box_id, flavor_id, qty, unit_price)
      select v_order.id, null, f.id, a.qty, round(f.single_price * v_factor, 2)
      from (select x.flavor_slug, sum(x.qty) as qty
            from jsonb_to_recordset(v_singles) as x(flavor_slug text, qty int) group by x.flavor_slug) a
      join public.flavors f on f.slug = a.flavor_slug;
    end if;
  end if;

  return query select v_order.ref_code, v_total, v_order.total, v_sunday;
end $$;

-- 4d. Reopen / mark paid: bulk orders skip the cap check ---------------------------------------
create or replace function public.admin_set_order_status(p_ref_code text, p_status text, p_allow_over_cap boolean default false)
returns void
language plpgsql security definer set search_path = ''
as $$
declare
  v_order public.orders;
  v_need  record;
begin
  if not public.is_admin() then
    raise exception 'Not authorized' using errcode = '42501';
  end if;
  if p_status is null or p_status not in ('pending', 'paid', 'cancelled') then
    raise exception 'Status must be pending, paid or cancelled.' using hint = 'invalid_status';
  end if;

  select * into v_order from public.orders
  where ref_code = upper(btrim(coalesce(p_ref_code, ''))) for update;
  if not found then
    raise exception 'Order not found.' using hint = 'order_not_found';
  end if;
  if v_order.status = p_status then
    return;  -- already there, nothing to do
  end if;

  if p_status in ('paid', 'pending') and not p_allow_over_cap and not v_order.bulk   -- bulk: no cap (031)
     and (v_order.status in ('cancelled', 'expired')
          or (v_order.status = 'pending' and v_order.expires_at <= now())) then
    perform pg_advisory_xact_lock(hashtext('ajs-cap-' || v_order.sunday_date::text));
    for v_need in
      select r.name, r.remaining, sum(i.qty)::int as qty
      from public.order_items i
      join public.flavor_reserved(v_order.sunday_date) r on r.flavor_id = i.flavor_id
      where i.order_id = v_order.id
      group by r.name, r.remaining
    loop
      if v_need.qty > v_need.remaining then
        raise exception 'There''s no room left on % for % (% left, this order has %).',
          to_char(v_order.sunday_date, 'Mon DD'), v_need.name, v_need.remaining, v_need.qty
          using hint = 'flavor_cap';
      end if;
    end loop;
  end if;

  update public.orders
     set status = p_status,
         expires_at = case when p_status = 'pending' then now() + interval '24 hours' else expires_at end
   where id = v_order.id;
end $$;

-- 4e. Orders list: says which orders are bulk / custom priced ---------------------------------
create or replace function public.admin_orders(p_sunday date)
returns jsonb
language plpgsql stable security definer set search_path = ''
as $$
begin
  if not public.is_admin() then
    raise exception 'Not authorized' using errcode = '42501';
  end if;

  return coalesce((
    select jsonb_agg(
      jsonb_build_object(
        'ref_code',    o.ref_code,
        'sunday_date', o.sunday_date,
        'name',        o.name,
        'ig_handle',   o.ig_handle,
        'phone',       o.phone,
        'fulfillment', o.fulfillment,
        'address',     o.address,
        'total',       o.total,
        'status',      o.status,
        'gcash_ref',   o.gcash_ref,
        'created_at',  o.created_at,
        'expires_at',  o.expires_at,
        'overdue',      (o.status = 'pending' and o.expires_at <= now()),
        'seconds_left', greatest(extract(epoch from (o.expires_at - now()))::int, 0),
        'prep_status',    o.prep_status,
        'courier',        o.courier,
        'delivery_ref',   o.delivery_ref,
        'delivery_slot',  o.delivery_slot,
        'admin_note',     o.admin_note,
        'completed_at',   o.completed_at,
        'source',         o.source,          -- new in 015
        'payment_method', o.payment_method,  -- new in 015
        'bulk',           o.bulk,            -- new in 031
        'custom_price',   o.custom_price,    -- new in 031
        'boxes', coalesce((
          select jsonb_agg(
            jsonb_build_object(
              'position',  b.position,
              'size',      b.size,
              'price',     b.price,
              'gift_note', b.gift_note,
              'items', coalesce((
                select jsonb_agg(
                  jsonb_build_object('slug', f.slug, 'name', f.name, 'qty', i.qty)
                  order by f.id)
                from public.order_items i
                join public.flavors f on f.id = i.flavor_id
                where i.order_box_id = b.id
              ), '[]'::jsonb))
            order by b.position)
          from public.order_boxes b
          where b.order_id = o.id
        ), '[]'::jsonb),
        'singles', coalesce((
          select jsonb_agg(
            jsonb_build_object('slug', f.slug, 'name', f.name, 'qty', i.qty, 'unit_price', i.unit_price)
            order by f.id)
          from public.order_items i
          join public.flavors f on f.id = i.flavor_id
          where i.order_id = o.id and i.order_box_id is null
        ), '[]'::jsonb))
      order by o.created_at)
    from public.orders o
    where o.sunday_date = p_sunday
  ), '[]'::jsonb);
end $$;

-- Who can call what (each function also checks is_admin()) ------------------------------------
revoke all on function
  public.admin_create_order(date, text, text, text, text, text, text, jsonb, jsonb, text, text, text, text, boolean, boolean, numeric),
  public.admin_update_order(text, text, text, text, text, text, date, jsonb, jsonb, boolean, numeric)
  from public, anon;
grant execute on function
  public.admin_create_order(date, text, text, text, text, text, text, jsonb, jsonb, text, text, text, text, boolean, boolean, numeric),
  public.admin_update_order(text, text, text, text, text, text, date, jsonb, jsonb, boolean, numeric)
  to authenticated;
