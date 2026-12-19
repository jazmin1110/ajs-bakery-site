-- ===========================================================================
-- tests_031.sql: proves migration 031 works (bulk / custom orders in the admin).
-- One block; it ends by raising "ALL 031 TESTS PASSED", which rolls everything back.
-- Run on a dev/empty project after the migrations, seed.sql and seed_ops.sql.
-- ===========================================================================
do $$
declare
  admin_id uuid := gen_random_uuid();
  today date := (now() at time zone 'Asia/Manila')::date;
  wk    date := today + (7 - extract(dow from today)::int) % 7 + 7;     -- a Sunday 1-2 weeks out
  past  date := today - extract(dow from today)::int - 7;             -- a Sunday that has passed
  cap   int  := (select weekly_cap from public.flavors where slug = 'choc-chip');
  p3    numeric := (select price from public.boxes where size = 3 and active);
  p6    numeric := (select price from public.boxes where size = 6 and active);
  boxes jsonb := '[]'; ref text; ref2 text; r record; o public.orders; h text; v int;
begin
  insert into auth.users (id) values (admin_id);
  insert into public.admins (user_id) values (admin_id);
  set local role authenticated;
  perform set_config('request.jwt.claims', json_build_object('sub', admin_id)::text, true);

  -- 40 boxes (13 of 6 + 27 of 3), like Jia's Christmas order
  for v in 1..13 loop
    boxes := boxes || '[{"size":6,"items":[{"flavor_slug":"choc-chip","qty":3},{"flavor_slug":"double-choc","qty":3}]}]';
  end loop;
  for v in 1..27 loop
    boxes := boxes || '[{"size":3,"items":[{"flavor_slug":"choc-chip","qty":2},{"flavor_slug":"double-choc","qty":1}]}]';
  end loop;

  -- (a) A normal admin order still can't hold 40 boxes, sit on a past Sunday, or take a custom price
  begin perform public.admin_create_order(wk, 'X', null, null, 'other', 'pickup', null, boxes, '[]', 'paid', 'cash');
    raise exception 'FAIL (a): 40 boxes without bulk';
  exception when others then get stacked diagnostics h = pg_exception_hint; if h <> 'invalid_boxes' then raise; end if; end;
  begin perform public.admin_create_order(past, 'X', null, null, 'other', 'pickup', null, '[]', '[{"flavor_slug":"choc-chip","qty":1}]', 'paid', 'cash');
    raise exception 'FAIL (a): past Sunday without bulk';
  exception when others then get stacked diagnostics h = pg_exception_hint; if h <> 'invalid_sunday' then raise; end if; end;
  begin perform public.admin_create_order(wk, 'X', null, null, 'other', 'pickup', null, '[]', '[{"flavor_slug":"choc-chip","qty":1}]', 'paid', 'cash',
      p_custom_total => 50);
    raise exception 'FAIL (a): custom price without bulk';
  exception when others then get stacked diagnostics h = pg_exception_hint; if h <> 'invalid_price' then raise; end if; end;
  raise notice 'PASS (a): normal admin orders keep their limits';

  -- (b) Bulk: 40 boxes in ONE order, website prices, and it doesn't touch the weekly cap
  select x.ref_code into ref from public.admin_create_order(wk, 'Jia', null, null, 'other', 'pickup', null, boxes, '[]', 'paid', 'gcash',
    p_bulk => true) x;
  select * into o from public.orders where ref_code = ref;
  if not o.bulk or o.custom_price or o.total <> 13 * p6 + 27 * p3
     or (select count(*) from public.order_boxes where order_id = o.id) <> 40
     or (select sum(qty) from public.order_items where order_id = o.id) <> 159 then
    raise exception 'FAIL (b): bulk order %', row_to_json(o);
  end if;
  reset role;                                     -- flavor_reserved is internal (no grant to the browser)
  if (select remaining from public.flavor_reserved(wk) where slug = 'choc-chip') <> cap then
    raise exception 'FAIL (b): bulk order used up the weekly cap';
  end if;
  set local role authenticated;
  -- ...but the Bake plan still counts its cookies
  if ((public.admin_production_plan(wk) -> 'totals' ->> 'cookies')::int) < 159 then
    raise exception 'FAIL (b): bake plan left the bulk order out';
  end if;
  -- ...and a website-sized order for that Sunday still fits the full cap
  perform public.admin_create_order(wk, 'Normal', null, null, 'instagram', 'pickup', null, '[]',
    jsonb_build_array(jsonb_build_object('flavor_slug', 'choc-chip', 'qty', cap)), 'paid', 'cash');
  raise notice 'PASS (b): 40 boxes in one bulk order, cap untouched, bake plan counts it';

  -- (c) Custom total on a past Sunday (e.g. a family price): parts scaled, total exact
  select x.ref_code into ref2 from public.admin_create_order(past, 'Mom', null, null, 'other', 'pickup', null,
    '[{"size":6,"items":[{"flavor_slug":"choc-chip","qty":6}]},{"size":6,"items":[{"flavor_slug":"double-choc","qty":6}]}]',
    '[{"flavor_slug":"choc-chip","qty":3}]', 'paid', 'cash', p_bulk => true, p_custom_total => 1200) x;
  select * into o from public.orders where ref_code = ref2;
  if o.total <> 1200 or not o.custom_price or o.sunday_date <> past
     or abs((select sum(price) from public.order_boxes where order_id = o.id)
            + (select sum(qty * unit_price) from public.order_items where order_id = o.id and order_box_id is null) - 1200) > 0.1 then
    raise exception 'FAIL (c): custom price %', row_to_json(o);
  end if;
  raise notice 'PASS (c): custom total on a past Sunday, parts add up to it';

  -- (d) Edit: change cookies on the bulk order (still no cap), keep / drop the custom price
  select * into r from public.admin_update_order(ref2, 'Mom', null, null, 'pickup', null, null,
    '[{"size":12,"items":[{"flavor_slug":"choc-chip","qty":12}]}]', '[]', false, 1000);
  select * into o from public.orders where ref_code = ref2;
  if r.total <> 1000 or o.total <> 1000 or not o.custom_price or (select price from public.order_boxes where order_id = o.id) <> 1000 then
    raise exception 'FAIL (d): edit with custom price %', row_to_json(o);
  end if;
  select * into r from public.admin_update_order(ref2, 'Mom', null, null, 'pickup', null, null,
    '[{"size":12,"items":[{"flavor_slug":"choc-chip","qty":12}]}]', '[]');
  select * into o from public.orders where ref_code = ref2;
  if o.custom_price or o.total = 1000 then raise exception 'FAIL (d): custom price not dropped %', row_to_json(o); end if;
  -- Details only: prices untouched
  perform public.admin_update_order(ref, 'Jia Kawachi', null, null, 'pickup', null);
  if (select total from public.orders where ref_code = ref) <> 13 * p6 + 27 * p3 then raise exception 'FAIL (d): details edit changed price'; end if;
  -- Bulk edit on a full Sunday: no cap error
  perform public.admin_update_order(ref, 'Jia Kawachi', null, null, 'pickup', null, null, boxes, '[{"flavor_slug":"choc-chip","qty":5}]');
  raise notice 'PASS (d): editing a bulk order';

  -- (e) Cancel + reopen a bulk order on a full Sunday: no cap error
  perform public.admin_set_order_status(ref, 'cancelled');
  perform public.admin_set_order_status(ref, 'paid');
  raise notice 'PASS (e): reopen a bulk order';

  -- (f) Orders list says which are bulk / custom
  if not exists (select 1 from jsonb_array_elements(public.admin_orders(past)) e
                 where e ->> 'ref_code' = ref2 and (e ->> 'bulk')::boolean and e ? 'custom_price') then
    raise exception 'FAIL (f): admin_orders has no bulk flag';
  end if;
  raise notice 'PASS (f): admin_orders shows bulk';

  reset role;
  raise exception 'ALL 031 TESTS PASSED';
end $$;
