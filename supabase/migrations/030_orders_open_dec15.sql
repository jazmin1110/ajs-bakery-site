-- 030: pause public ordering until Dec 15, 2026 + launch with two flavors (Nov 30, 2026).
--
-- Why: the oven is full with a big Christmas order until mid-December. The owner starts taking
-- website orders again on Tuesday Dec 15, for the Sunday Dec 20 bake, with only Chimp Chips and
-- Coco Loco on the menu. Bueno Mucho comes back in 2027.
--
-- What this does:
-- 1. site_settings.orders_open_at = the first day website orders are accepted (a Manila date,
--    'YYYY-MM-DD'). Empty or missing = ordering is open as normal.
-- 2. orders_open_at() reads it as the exact moment (midnight, Asia/Manila).
-- 3. next_order_sunday() counts from that day while we're closed, so the storefront already shows
--    the first Sunday you CAN order for (Dec 20), not this week's.
-- 4. A trigger on orders refuses WEBSITE orders before that day. Orders the owner adds herself in
--    the admin (Instagram, Messenger, walk-in) are not blocked.
-- 5. Bueno Mucho: hidden from the storefront, and its text now says the half Kinder Bueno is a
--    topper (it used to be hidden inside). Same wording as flavor-content.json.
-- 6. The "Ask us" helper is told about the opening date.
--
-- To reopen early or move the date: update public.site_settings set value = '2026-12-10' where key = 'orders_open_at';
-- To switch the pause off completely: set value = '' (it also switches itself off once the date arrives).
-- Safe to run more than once.

-- 1. The opening date ----------------------------------------------------------------------------
insert into public.site_settings (key, value)
values ('orders_open_at', '2026-12-15')
on conflict (key) do update set value = excluded.value;

-- 2. When do website orders open? null = no pause set -----------------------------------------
create or replace function public.orders_open_at()
returns timestamptz
language sql
stable
set search_path to ''
as $$
  -- '2026-12-15' -> Dec 15, 00:00 Manila time. A blank value means "not paused".
  select (nullif(trim(s.value), '')::date)::timestamp at time zone 'Asia/Manila'
  from public.site_settings s
  where s.key = 'orders_open_at'
$$;

-- 3. The upcoming ordering Sunday, counted from the opening day while we're closed -------------
create or replace function public.next_order_sunday(ts timestamptz default now())
returns date
language plpgsql
stable
set search_path to ''
as $$
declare
  v_open   timestamptz := public.orders_open_at();
  local_ts timestamp;
  sunday   date;
begin
  -- Closed until a later day? Then the first Sunday on offer is the one that opening day orders for.
  if v_open is not null and ts < v_open then
    ts := v_open;
  end if;
  local_ts := ts at time zone 'Asia/Manila';

  sunday := local_ts::date + ((7 - extract(dow from local_ts)::int) % 7);
  if ((sunday - 4) + time '21:00') <= local_ts then
    sunday := sunday + 7;
  end if;
  return sunday;
end $$;

-- 4. Refuse website orders before the opening day -----------------------------------------------
create or replace function public.orders_block_before_open()
returns trigger
language plpgsql
set search_path to ''
as $$
declare
  v_open timestamptz := public.orders_open_at();
begin
  if new.source = 'website' and v_open is not null and now() < v_open then
    -- The message is shown to the customer as-is, so it's written for them.
    raise exception 'We''re not taking orders yet. Ordering opens on %.',
      to_char(v_open at time zone 'Asia/Manila', 'FMDay, FMMonth FMDD')
      using hint = 'orders_closed';
  end if;
  return new;
end $$;

drop trigger if exists orders_block_before_open on public.orders;
create trigger orders_block_before_open
  before insert on public.orders
  for each row execute function public.orders_block_before_open();

-- 5. Bueno Mucho: off the storefront for now, and the Bueno is a topper --------------------------
update public.flavors
  set hidden = true,
      short_description = $c$Topped with half a Kinder Bueno. Wafer crunch, hazelnut cream, all of it.$c$,
      long_description  = $c$The fun one. Brown butter dough loaded with chopped Kinder Maxi chocolate, topped with half a Kinder Bueno bar. Bite in and you hit wafer crunch and hazelnut cream. It's a big one at about 70g, and the wafer goes soft after a few days, so eat it within 2-3 days.$c$
  where slug in ('bueno-mucho', 'kinder-bueno');

-- 6. Tell the "Ask us" helper (it answers only from the menu + this text) ------------------------
update public.site_settings
  set value = $c$We are not taking orders until Tuesday, December 15, 2026. Ordering opens that day, and the first bake is Sunday, December 20, 2026. Until then nobody can order on the website.
The menu right now is two flavors: Chimp Chips and Coco Loco. More flavors are coming in 2027.
$c$ || value
  where key = 'ai_faq_extra'
    and value not like 'We are not taking orders until%';
