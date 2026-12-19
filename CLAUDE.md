# CLAUDE.md — AJ's Bakery ordering site

Read this first. It tells any Claude session what this repo is and the rules for working in it. Brand and business background lives one folder up in `../CLAUDE.md`; build planning lives in `website-roadmap.md` and `claude-code-build-guide.md`.

## 1. What this is

An ordering website for AJ's Bakery, a home-based cookie business in Metro Manila. Most customers arrive from Instagram on their phones, so **mobile first**.

Owner (Jazmin) is a beginner vibe coder (basic HTML/CSS/JS, Supabase, Vercel). So:
- Keep things simple. Comment non-obvious code. Explain each decision in one line.
- No clever abstractions; prefer boring, readable code.

### Stack rules
- Plain HTML, CSS, vanilla JavaScript. **No frameworks, no build step.**
- Supabase (JS client loaded from CDN) for database and auth.
- Deploy as a **static site on Vercel**.
- Timezone is always **Asia/Manila**.
- Mobile first.

## 2. Business config

Single source of truth for the numbers. The database is the enforcer and the storefront reads flavors, boxes, prices and the open Sunday from it; `js/config.js` holds only copy text (e.g. the cutoff wording).

| Thing | Value |
|---|---|
| Box of 3 | ₱300 (₱100 per cookie, migration 022) |
| Box of 6 | ₱590 (~₱98 per cookie) |
| Box of 12 | ₱1,140 (₱95 per cookie) |
| Box of 4 | **Retired** (kept in the `boxes` table, switched off: old orders point at it) |
| Specials surcharge | +₱25 per special cookie inside a box (migration 025, was +₱30). Matches the ₱25 gap between ₱135 specials and ₱110 classics, so every box saves ₱30 / ₱70 / ₱180 vs singles whatever the mix |
| **Single cookie: Chimp Chips** (brown butter choc chip) | **₱110** (classic tier, migration 020) |
| **Single cookie: Coco Loco** (double chocolate) | **₱110** (classic tier) |
| **Single cookie: Bueno Mucho** (Kinder Bueno) | **₱135** (special tier). All specials: ₱135 + ₱25 box surcharge |
| **Minimum order** | **No minimum for pickup or delivery: 1 cookie is enough** (migration 017 removed the old delivery rule of 2 cookies OR ₱200). Singles and box cookies both count. Delivery is customer-booked and the fare is the same for 1 cookie or 12, so checkout shows a friendly "add a few more" line for delivery orders of `deliveryNudgeMaxCookies` (2) cookies or fewer. It never blocks |
| **Cap** | **15 of each flavor per Sunday** (`flavors.weekly_cap`), not a total. Box cookies **and** singles both count toward their flavor's cap. When a flavor hits 15 it shows "Sold out"; the other flavors stay available. When ALL flavors are sold out, ordering moves to the next Sunday |
| Order limits | Up to 3 boxes per order, plus any single cookies. An order can't take more of a flavor than is left (the error names the flavor and how many remain) |
| Order cutoff | Wednesday 21:00 Asia/Manila |
| Fulfillment | Pickup, or customer-booked delivery, on Sundays 3–6pm |
| Payment | GCash, customer submits a reference number |
| Unpaid orders | Expire after 24 hours (slot is released) |
| **Ordering pause** | `site_settings.orders_open_at` = first day website orders are accepted (Manila date `YYYY-MM-DD`; blank = open). Set to **2026-12-15** on Nov 30 (migration 030): first bake Sunday Dec 20. While paused, `next_order_sunday()` counts from that day, a trigger on `orders` refuses `source = 'website'` inserts (admin-added orders still work), and the pages show "Orders open ..." and hide the Add / Build buttons and the cart (`ordersOpening` / `markOrdersClosed` in `js/ui.js`, `.orders-closed` in the CSS). It switches itself off when the day arrives |
| **Launch menu (Nov 30)** | Only Chimp Chips and Coco Loco are on sale. Bueno Mucho is `hidden` until 2027 (Menu page > Hidden), and its half Kinder Bueno is now a **topper**, not a center |

**Singles vs boxes:** an order can hold boxes, loose single cookies, or both. A box is cheaper per cookie than singles (that is the point of boxes), so the cart nudges people toward a box when singles would cost more. `flavors.single_price` is the single price (null = not sold as a single). The old `flavors.price` column is unused legacy; ignore it.

**All prices, the 1-cookie minimum and each flavor's weekly cap are computed in the database** (`place_order`). "Reserved" for a flavor on a Sunday = its cookies in paid orders plus pending orders that haven't expired; expired and cancelled orders free their slots. The browser shows prices for display only and never sends a price.

**Cutoff rule:** a Sunday `S` accepts orders until `S − 4 days at 21:00` Asia/Manila (that's Wednesday 9pm). Orders placed after that go to the next Sunday.

## Flavor details (the detail sheet)

Each flavor row holds its own content: `short_description`, `long_description`, `taste_notes`, `ingredients`, `contains`, `may_contain`, `weight_label`, `shelf_life`, `storage_tip`, `nutrition` (jsonb with exactly `serving`, `calories`, `total_carbohydrate_g`, `sugars_g`, `total_fat_g`, `protein_g`, nothing else) and the photo fields. Site-wide notes (`global_allergen_note`, `nutrition_note`) live in the `site_settings` table. **The wording and numbers come from `flavor-content.json` (repo root) and are never reworded or shortened**; `python3 supabase/build_seed_content.py` regenerates `supabase/seed_content.sql` from it. Keys starting with `_` in the JSON and the `verify` lists are not stored or shown. The nutrition values are calculated estimates, not lab tested. **Never invent ingredients, allergens or nutrition numbers: the owner writes them.** There is no nutrition label image. The words "diet", "healthy" and "guilt-free" are never used on the site.

## Saved cart (browser)

The cart lives in `localStorage` (falls back to `window.name`, then memory, if storage is blocked). It stores a `savedAt` time (updated on every change) and is thrown away silently after **24 hours**. It is also cleared right after an order is placed. Every page that loads the menu checks the saved cart against it: retired flavors are removed, prices refreshed, and a notice tells the customer. Checkout warns if the ordering Sunday changed since the cart was built. Prices in the cart are display only.

## 3. Security rules

- **Row Level Security (RLS) on every table.** No exceptions, including new tables.
- **Only the anon key** ever appears in browser code. Never the service_role key, never in git.
- **Admin pages sit behind Supabase Auth.** Everything under `admin/` checks for a logged-in session.
- **All price, cap, and cutoff logic is enforced in the database** (Postgres functions/constraints/policies). The browser may calculate totals for display, but never trusts itself: the server recomputes price, checks the cap, and assigns the Sunday.

## 4. Git workflow

**Commit after each finished step.** Small commits, clear messages. Don't batch several steps into one commit.

## Look and feel (design pass)

Hand-drawn die-cut sticker style, blue anchor. The nav is brand blue with cream text (hover/focus use `--blue-dark`). Tokens are at the top of `css/styles.css` (`--blue #2B4C93`, `--cream #F7EBD5`, `--paper #FDF6E8`, chocolate `--ink #5C3A22`; cookie dough `--accent #E2B074` is for fills only, never text). Fonts are **Baloo 2** (headings) and **Nunito Sans** (body), self-hosted in `assets/fonts/` and preloaded in every page's `<head>`. Radius scale: 8px / 16px / pill. Only one dashed border is left (the Bueno surcharge note).

- **Flavor images are sticker cutouts** (`assets/stickers/<name>-sticker-240.webp` and `-480.webp`; the die-cut outline is baked in, so never add a border or background). The name comes from the flavor's `photo_url` file name; `photo_version` still busts the cache. If a cutout fails to load it falls back to `assets/flavors/<name>.jpg`, then the emoji.
- `.sticker` is the reusable tag class (stock tags, cutoff banner). Everything else stays flat.
- **Flavor badges** (monkey stamps, top-right of the cookie sticker): `FLAVOR_BADGES` in `js/config.js` maps a flavor's name-slug to a badge type (`pick` = "AJ's Pick" on Coco Loco, `bestseller` = "Best seller" on Bueno Mucho); a flavor not listed (Chimp Chips) gets none, and `BADGE_TYPES` holds the labels and images. The "Best seller" label is the owner's choice. The cream die-cut outline is baked into the badge images. Display only, nothing in the database.
- Mascot (`mascot-badge`) shows on the empty cart, the confirmation page and the 404 page. The header/footer badge is `logo-badge-new-96.webp / -192.webp`.
- `design-lab.html` is an unlinked font-comparison page (noindex).

## Back office (migrations 014-016)

- `orders.prep_status` (new, baking, ready, out_for_delivery, completed) is separate from the payment `status`; only paid orders can move. Delivery is customer-booked, so only courier/ref/slot/note are stored, no fee.
- Stock is held in **lots** and deducted **earliest expiry first** (expired lots skipped). Perishable items need an expiry date. Stock and dough tables are read-only from the browser; they change only through the `admin_*` functions, which write `stock_log`.
- `ingredients.cost_per_unit` = `pack_price / pack_size` (generated). Receiving stock with the amount paid updates the price. `price_confirmed=false` means a guessed price (shown as "est.").
- Production plan: cookies ordered - frozen dough = to make; batches = ceil(to make / `recipes.yield`); shopping = batches x recipe + packaging per cookie - usable stock, rounded up to whole packs.
- Costing counts ingredients + packaging only. All 3 menu recipes are filled in (migration 019, from `../context/recipes-current.md`). **Never invent recipe quantities or prices.**
- **Launched (023, Oct 24):** all 4 drafts are now active on the menu as `nutella`, `biscoff`, `pb-reeses` (Specials, ₱135 + ₱25 in a box since 025) and `banana-bread` (Classic, ₱110). Owner asked for them orderable before testing. On the owner's request their full content (descriptions, ingredients, allergens, nutrition) is a ROUGH PLACEHOLDER calculated from the RD1 draft recipes in `flavor-content.json` (each has a 'verify' list); the owner replaces it with final values after test bakes. No photos yet (emoji shows). Peanuts are now in the kitchen, so every flavor's may_contain and the global allergen note mention peanuts. `COMING_SOON` in `js/config.js` is now empty, so that section is hidden.
- **Admin layout (Nov 6 clarity pass):** tabs are Today · Orders · Bake plan · Stock · Sales, with Menu and Recipes under **More** (a second row, not a pop-up, so it can't be clipped on a phone). Orders / Bake plan / Sales pick a Sunday with two buttons, the Sunday being baked and the next one (labelled "Taking orders" once Wednesday 9pm passes; `getOrderingSunday()` in `js/admin.js` asks the database), plus an "Other Sunday..." list. Orders opens on the ordering Sunday when the baking one has no orders. Stock is a list, one line per item (name, status such as "None at home" / "Running low" / "Use some by Nov 10", amount, "+ Bought"); tapping the name opens price, Used some / Recount / Edit and purchases; low, expiring and expired items are listed first under "Needs attention", then ingredients sort themselves from the recipes into Basics (in at least half the menu recipes), Flavor extras (fewer, each line says "For <flavor>") and Not in a recipe yet, then Packaging; the Edit form is laid out in rows (what it is / How you buy it / Other details); Recipes shows cost and profit per cookie with the full recipe behind "Edit recipe".
- **Hide / sold out (026):** the admin **Menu** page has one choice per flavor (On sale / Sold out this week / Hidden), saved by `admin_set_flavor_menu(slug, hidden, sold_out)`. `flavors.sold_out` = still shown, but "Sold out" and can't be ordered (e.g. no ingredients this week). `flavors.hidden` = off the storefront completely (RLS shows visitors `active and not hidden`; `flavor_availability()` skips it). Both work by making `flavor_reserved()` report 0 remaining, so `place_order` refuses them and they don't count as "cookies left" when picking the Sunday; the admin Add order form warns and can still go over. Different from `active = false` (drafts/retired): recipes, costs and sales stay put. Switches stay on until switched back.
- **Drafts (019):** untested flavors (Nutella, Biscoff, Peanut Butter Reese's; Banana Bread added in 021 at the ₱110 classic price, no surcharge) are `flavors` rows with `active = false` and a `draft-` slug, so their recipes and cost live on the Recipes page under "Drafts" without ever reaching the storefront (RLS shows customers active flavors only) or the Orders/Sales pages. To launch one: give it a real name, slug, single price and content, then set `active = true`.
- **Bulk / custom orders (031, Dec 19):** tick "Bulk / custom order" on Orders > Add order for big gift orders. `orders.bulk` orders hold up to 300 boxes (boxes are entered as "how many boxes like this"), don't use up the weekly 15-per-flavor cap (`flavor_reserved` skips them; the Bake plan still counts them), may sit on a past Sunday (to record after the fact), and can take a custom total (`p_custom_total`, `orders.custom_price`): every box and single price is scaled so the parts add up to it. The order card groups identical boxes ("13 × box of 6"). Website limits are unchanged (3 boxes). Tests: `supabase/tests_031.sql`.
- **Manual orders (015):** `admin_create_order` adds Instagram/Messenger/walk-in orders with the same prices and per-flavor cap as the website (the admin can deliberately go over the cap). `orders.source` (website/instagram/messenger/walk_in/other) and `orders.payment_method` (gcash/bank/cash/other). Phone is optional for manual orders only. "Pays on the day" holds the slot until that Sunday 6pm.
- **Packaging rules (028, Nov 7):** `packaging_rules` says when each packaging item is used: `cookie` (every cookie baked, taken at "I baked these"), `single` (each loose cookie), `box` (each box, or only boxes of `box_size`), `order` (once per order, e.g. thank-you card), `gift_note` (each box with a gift note). One item can have several rules (the sticker: 1 per single + 1 per box). Non-cookie rules come out of stock the first time an order reaches Ready / Out for delivery / Done (`orders.packed_at`, cost kept in `orders.packaging_cost`, stock_log reason `packed`); the Bake plan shopping list adds them for the Sunday's orders not packed yet; `admin_money_report` returns `packing_cost` and takes it off profit. Owner's setup: box cookies are not bagged; bag + sticker per single, sticker per box; box of 3 and 6 share a box, box of 12 has its own; a thank-you card per order (box/card items to be added on Stock once priced). Set on Stock > Edit > "When is one used?". `ingredients.per_cookie` is retired (always 0). Recipes shows profit per single / per box with that packaging included. Tests: `supabase/tests_028.sql` (one block, ends by raising "ALL 028 TESTS PASSED", which rolls back).
- **Packaging (015, replaced by 028):** baking dough balls (`admin_use_dough`) also takes `per_cookie` packaging out of stock. The shopping list tops items up to their `reorder_level` and lists low items even if the week doesn't need them.
- **Best sellers (015):** `admin_sales_report(from, to)` on the Sales page: paid orders only, cookies per flavor, box vs single picks, estimated money, sold-out Sundays.
- **Real costs (016):** two prices on purpose. `ingredients.pack_price` = the LATEST price paid (menu pricing, shopping list). `ingredient_lots.unit_cost` / `paid_total` = what THAT purchase cost (real cost, profit, waste, stock value). Purchases can be fixed or removed (`admin_fix_lot`, only if unused) and bought in a different pack size (`pack_size_bought`). Dough remembers its real cost (`dough_lots.cost_per_ball`); "I baked these" and thrown dough write `bake_log` against a Sunday (the Bake plan sends the Sunday). `admin_money_report(from, to)` = money in (paid orders) - cookies baked - waste + recount = profit, per Sunday (labor/gas/delivery not included). `admin_receive_many` = "I went shopping" from the shopping list, all or nothing.
- **Admin fixes (018):** the Bake plan subtracts cookies already baked for that Sunday (`bake_log`), so it never asks for them twice. `admin_delete_ingredient` deletes only never-used items (anything with purchases is hidden instead). `admin_change_unit(id, unit, factor)` converts every amount (stock, purchases, log, recipes, pack size, reorder level); money stays the same. `admin_update_order` edits details, moves the Sunday and replaces cookies (re-priced, cap checked without counting the order itself); cookies unchanged = sent as null and not re-priced. `admin_set_order_status` takes `p_allow_over_cap`.
- Test locally: `supabase/tests_ops.sql`, `tests_015.sql`, `tests_016.sql` and `tests_018.sql` (run after tests.sql on a scratch Postgres). Don't write to the live DB without the owner's OK.

## AI helper (Nov 23)

- **Edge Functions** in `supabase/functions/` (deployed with the Supabase MCP, not Vercel). Model `claude-haiku-5-5`; the key is the Supabase secret `ANTHROPIC_API_KEY`, never in browser code.
  - `ai-admin` (admins only, checks `is_admin()`): `draft_order` (DM text/screenshot to a draft for `admin_create_order`, nothing saved), `check_payment` (reads a GCash screenshot and flags mismatches; never marks paid), `ask` (answers from `admin_sales_report` / `admin_money_report` / `admin_orders` / `admin_production_plan` only, read-only).
  - `ai-faq` (public): answers only from the menu, boxes, availability and `site_settings.ai_faq_extra`. Switched by `site_settings.ai_faq_enabled` (`'true'` = shown); **on for customers since Nov 23** (owner's choice). Always gives the allergen note.
- **Browser:** `admin/ai.html` ("AI helper", under **More** so the main tab row still fits a phone) uses `js/ai-tools.js`; `index.html` lazy-loads `js/faq-widget.js`. Both call the functions with their own fetch (60s / 30s) because the shared client times out at 10s.
- The AI never does prices or caps: the database still computes and enforces them.

## 5. Layout

**Photo rules.** Every flavor photo is shown in a fixed shape with `object-fit: cover`: 4:3 on menu cards and the detail sheet, 1:1 for builder thumbnails (with explicit `width`/`height` attributes so nothing jumps). `flavors.focus_x` / `focus_y` (0-100, default 50) say which point of the photo stays in the middle of the crop. Photos in `public/assets/flavors/` are at most 1200px wide and about 150KB each (JPEG); keep the untouched originals in `public/assets/originals/` (git-ignored). Cards sit straight: `--card-tilt` in `styles.css` is `0deg` (set it to e.g. `0.6deg` for a deliberate tilt).

**Publishing a new photo (cache busting).** `vercel.json` makes everything under `/assets/` revalidate on every visit, and the site adds `?v=<number>` to each photo URL so a replaced file can never show stale. Flavor photos use `flavors.photo_version`, nutrition labels use `flavors.nutrition_version`; the logo and GCash QR use `assetVersions` in `js/config.js`. To publish: replace the file, deploy, then run `update public.flavors set photo_version = photo_version + 1 where slug = '<slug>';`.

Only `public/` is deployed (`vercel.json` sets `outputDirectory: public`). Docs, SQL and original photos stay out of the live site.

```
public/                      <- what Vercel serves
  index.html                 storefront / menu (split into Classics and Specials: a flavor with a box surcharge is a Special; fetchMenu sorts Classics first, so the box builder lists them in that order too)
  box.html                   box builder
  checkout.html              customer details + submit
  confirmed.html             order confirmation + GCash instructions
  404.html                   not-found page
  admin/                     index ("Today": home after login, read-only to-do list + cookies left + this Sunday's numbers, links to the page that does each job), login, orders (+ add order, ?add=1 opens the form), production ("Bake plan"), menu (hide / sold out), inventory ("Stock"), recipes, totals ("Sales": best sellers) (auth required, noindex)
  css/styles.css             all styles
  js/config.js               Supabase URL + anon key, display copy (flavor text, pickup area, Instagram)
  js/supabase.js             Supabase client (anon key only) + database calls, 10s timeout
  js/cart.js                 cart in localStorage (window.name fallback), display-only prices
  js/cart-ui.js              sticky cart bar + slide-in drawer
  js/ui.js                   shared UI helpers, banner, "ordering is closed" card
  js/flavor-sheet.js         flavor detail bottom sheet (data-driven from the flavors columns; deep link #chimp-chips)
  js/admin.js                shared admin helpers (login guard, Sunday picker, totals math)
  assets/                    flavors/*.jpg (compressed), gcash-qr.png, og-image.jpg
  assets/originals/          full-size flavor photos before compression, git-ignored (NOT deployed)
  robots.txt, sitemap.xml
supabase/                    migrations 001-031, seed.sql, seed_ops.sql, tests.sql, tests_ops.sql, tests_015.sql, tests_016.sql, tests_018.sql  (NOT deployed)
docs/                        planning docs                            (NOT deployed)
source-images/               full-size original photos, git-ignored   (NOT deployed)
vercel.json                  output folder + security headers
```

Preview locally: `python3 -m http.server 8000 --directory public`, then open http://localhost:8000
