# Project notes: Ideal Store POS

Hand-over notes for the next developer or AI coding tool. Written 31 Dec 2026, at version **1.3.1 (build 138)**.

**Read this file first, then [CLAUDE.md](CLAUDE.md)** (detailed code rules). Where the two disagree,
this file is newer; the known differences are listed under "Older documents that are out of date".

This repository is **public**. Never write keys, passwords, sales or profit figures, or customer
names in any file here.

---

## 1. What the app does

A billing, stock and accounts app for a wholesale/retail grocery shop in Tamil Nadu, India.
One real shop (IDEAL STORE) uses it every day, so **the live database holds real business data**.

- The Windows app is the main till. The Android app is used on phones.
- The owner is **not a full-time developer**. Explain in plain words, give copy-paste steps, and ask
  before anything that changes or deletes shop data.

**Main features**

- **Billing:** keyboard-driven Windows till with several bill tabs, held bills, barcode scan, voice
  billing, discounts, cash / UPI / bank / credit / split payment, returns, editing a saved bill.
- **Offline billing:** bills are saved on the device and sent when the server is back.
- **Printing:** Bluetooth thermal printers and PDF, in English or Tamil. Barcode labels.
- **Stock:** purchases, purchase orders, supplier returns, damaged goods, stock counts, Stock In/Out,
  batches used oldest-first (FIFO), stock history, low / slow / hidden products.
- **Money:** customer credit, supplier dues, expenses, cash and bank accounts, profit, cash flow,
  balance sheet, GST reports.
- **Shop management:** admin and staff roles, PIN sign-in, customer portal, analytics,
  backup / restore, factory reset, automatic updates on Windows.

## 2. Tech stack

| Part | Used |
|---|---|
| App | Flutter **3.38.3** (stable), Dart SDK 3.10+; Windows and Android |
| State / routing | Riverpod, go_router |
| Backend | Supabase: Postgres, Auth, row-level security, SQL functions (RPC), Realtime, Storage |
| Data on the device | Hive CE (encrypted), SharedPreferences for settings |
| Printing / charts | pdf, printing, flutter_bluetooth_printer, fl_chart |
| CI and releases | GitHub Actions, GitHub Releases |

## 3. Folder structure

```
lib/
  main.dart               start-up, Hive, sync timer, update check
  config/                 Supabase config, theme, Hive, till state (desktop_billing_provider.dart)
  config/providers/       Riverpod providers by area
  models/                 Sale, CartItem, Purchase, Product, Customer ...
  services/               ALL access to Supabase, plus offline queue, backup and updater
  screens/admin|staff|desktop|shared|customer|auth|splash
  screens/desktop/desktop_billing_screen.dart    the main till
  utils/                  validators, payment methods, network errors, printing helpers
test/                     Flutter tests
sql/
  2026_*.sql              database changes, applied in file-name order
  verify_schema.sql       read-only health check
  tests/                  database tests
  legacy/                 47 old files, for reference only: NEVER run them
  other files             one-time reports and repairs that were run by hand
docs/IF_SERVER_IS_DOWN.md what to do when Supabase fails; moving to a new server
.github/workflows/        test.yml (tests), build-windows.yml (release)
tool/                     old one-off helper scripts, not part of the app
```

## 4. Settings and secrets (names only)

**Build settings** (passed with `--dart-define`; the app has built-in defaults):

- `SUPABASE_URL`
- `SUPABASE_ANON_KEY`

**GitHub Actions secrets:** `SUPABASE_URL`, `SUPABASE_ANON_KEY`

**Android signing**, kept in `android/local.properties` (ignored by git):

- `KEYSTORE_PASSWORD`
- `KEY_ALIAS`
- `KEY_PASSWORD`

The keystore itself is `android/app/release-key.jks` (ignored by git; exists only on the owner's PC).

**For the database tests:** `PGHOST`, `PGPORT`, `PGUSER`, `PGPASSWORD`

Notes:

- The Supabase **anon** key is public by design and is in the code. Data is protected by row-level
  security. The **service-role / secret key must never** be in the app, this repo or a chat.
- There is no `.env` file.
- **Never use `signing_cert.pfx`.** This old self-signed Windows certificate was committed for a short
  time on 4 Sep 2026, so its private key is in the public git history. Treat it as leaked. Nothing
  uses it. Get a new certificate if the Windows app is ever signed.

## 5. Run, build and test

```bash
flutter pub get
flutter run -d windows
flutter analyze --no-fatal-infos lib test     # must say "No issues found"
flutter test                                  # all must pass
flutter build windows --release               # build\windows\x64\runner\Release
flutter build appbundle --release             # Play Store file (.aab)
```

Running the app without your own `SUPABASE_URL` connects to the **live shop database**.
For experiments, pass the URL and anon key of a separate test project.

Database tests need PostgreSQL 16 and bash. They create and drop their own databases, so **never
point them at Supabase**:

```bash
bash sql/tests/run_local.sh       # ALL SCENARIO TESTS PASSED
bash sql/tests/run_upgrade.sh     # ALL UPGRADE TESTS PASSED
```

Both scripts run every file named `sql/20NN_*.sql` as a migration. Do not give reports or one-time
repairs that kind of name.

On the owner's PC an Android build can fail with "Unable to establish loopback connection". Use a
short temp folder first (PowerShell):

```powershell
$env:TEMP="C:\jtmp"; $env:TMP="C:\jtmp"; $env:JAVA_TOOL_OPTIONS="-Djava.io.tmpdir=C:\jtmp -Djdk.net.unixdomain.tmpdir=C:\jtmp"
```

## 6. Release

Only when the owner asks.

**Windows (automatic update)**

1. Run all the tests above.
2. Raise the version in `pubspec.yaml` (`x.y.z+build`, both parts go up) and commit it as
   `chore: release vX.Y.Z`.
3. Create the tag `vX.Y.Z`, then push `master` and the tag.
4. GitHub Actions builds the zip and its SHA-256 file and publishes the release.
5. The shop PC offers the update about 35 seconds after the app starts.

The local `release.ps1` (not in git) does steps 2-3, but its push has failed with error 403. This works:

```bash
git -c credential.helper= -c "credential.helper=!gh auth git-credential" push origin master vX.Y.Z
```

**Android (Play Store only)**

1. Build the `.aab`.
2. The owner uploads it: Play Console → Testing → Closed testing (Alpha).

**Never uninstall the app on a phone**: bills that are not sent yet would be lost. Installing by cable
(`adb install -r`) fails, because Google signs the Play version with a different key.

**Database**

The owner runs each SQL file by hand in Supabase → SQL Editor: back up, run the file, then run
`sql/verify_schema.sql`. Every row should say OK (INFO rows are explained in the result).

## 7. Database

| Area | Tables |
|---|---|
| Shop and users | `shops`, `shop_settings`, `profiles`, `app_config`, `owner_viewers` |
| Products and stock | `products`, `product_variants`, `inventory_batches`, `stock_reconciliation`, `stock_adjustments`, `damaged_products` |
| Selling | `sales`, `customers`, `payments`, `product_returns`, `payment_reminders` |
| Buying | `purchases`, `purchase_orders`, `suppliers`, `supplier_payments`, `supplier_returns` |
| Money | `accounts`, `account_transactions`, `legacy_postings`, `expenses` |
| Logs and system | `audit_log`, `transaction_edits`, `daily_analytics_summary`, `backups`, `schema_migrations` |

- Bill lines are stored as JSON in `sales.items` and `purchases.items`, not in a separate table.
- `legacy_postings` holds what the old app (before Oct 2026) had already posted to cash and bank.
- `2026_10_audit_fixes.sql` creates most of the schema; the later dated files build on it. If it is
  ever run again, run all the later dated files again, in order.

## 8. Outside services

| Service | Used for |
|---|---|
| Supabase | database, login, live updates, backup copies (Storage bucket `backups`) |
| GitHub Actions and Releases | tests, Windows builds, automatic update downloads |
| Google Play Console | Android app `com.idealstore.pos` (closed testing) |
| Google Drive folder on the shop PC | second copy of the daily backup |
| Open Food Facts, UPCitemdb, Barcode Lookup | product name lookup by barcode |
| Codecov | test coverage upload from CI |

A separate app, IdealCash, reads a few totals through `get_owner_summary()`.

## 9. Status

**Finished**

- Oct 2026 audit fixes: the database posts all money and stock changes itself.
- Offline billing with a Sync Issues screen. Billing goes on when Supabase is down (1.2.7).
- Daily automatic backup on the shop PC; the server address can be changed in the app (1.2.7).
- Bill-edit safety fix: one bill can no longer be saved over another (1.2.8).
- Wholesale / Bulk price tiers hidden on the till (1.2.9). Shop name removed from bills (1.3.0).
- Smaller logs with a monthly clean-up (1.3.1, `2026_12_slim_logs.sql`). The owner has applied it.
- Trusted CA certificates and the VC++ runtime files are bundled with the Windows app.

**Known bugs and data problems**

1. **The cash book total is too high.** The old app wrote cash lines without a link to their bill
   (about 2 Sep to 4 Oct 2026). The upgrade counted those bills again. The bills themselves are right.
   No fix is written yet; it needs the owner's OK.
2. **Some products have a wrong cost** because a box price was entered as the price of one piece. Old
   bills then show a false loss. A repair script was written and previewed on the live data. **It is not
   confirmed that it was applied: ask the owner.** Pack sizes for two more products are missing.
3. **The purchase screen gives no warning** when the buying price is above the selling price. This is
   how problem 2 happens. Suggested fix: ask "is this the price of a box?".
4. **UPI payments are mostly saved as cash** by the staff, so only cash + bank together is useful.
5. Some products have stock below zero because their purchase bill is not entered yet.
6. Accounts need opening balances from the accountant. HSN and GST % are empty on products.
7. The Windows app is not signed, so Windows Defender sometimes blocks it (see CLAUDE.md).
8. Bill repair `sql/fix_bill_3610_merge.sql` and step 1 of the #3603 repair: ask the owner whether
   they were run.

**Pending / planned**

- Upload 1.3.1 to the Play Store: ask the owner whether it is done.
- Real-device tests: offline sync, Bluetooth printing, barcode scan, staff login, voice billing.
- Make the daily backup incremental before other shops join (a full download every day uses too much
  Supabase traffic).
- Ideas offered to the owner, not approved: partner drawings screen, daily cash close.
- **Multi-shop version** (planned, nothing started): see below.

**Multi-shop: what must be solved first**

The database is **single-shop**. The goal is to sell the app to many shops with a 30-day trial, a
monthly subscription, and Tamil, Hindi and English screens. Before a second shop may use it:

- Every business table needs a `shop_id`, and every security rule must check it. Today the rules check
  only "admin" or "active staff". `shop_id` exists on 5 tables (`profiles`, `products`, `sales`,
  `purchases`, `expenses`) and is not used.
- `SECURITY DEFINER` functions skip row-level security, so each must check the shop itself. This is the
  biggest risk. Add automatic tests with two shops.
- These exist once for the whole database and must become per shop: `shop_settings` (row 1), bill
  numbers, unique barcodes, Cash/Bank accounts, daily summary, backup folder.
- `factory_reset` and `restore_backup` replace **all** data. The first person to sign up becomes the
  admin and everyone after that joins the same shop.
- App screens are English only, with no translation system. Tamil is used for product names and bills.
- Suggested order: shop separation and tests → move IDEAL STORE in as shop 1 (rehearse on a copy) →
  sign-up and Excel import → subscription → languages → pilot with a few shops.

## 10. Rules and decisions to follow

**Safety**

- Never change or delete shop data without the owner's clear OK. Give a read-only report first, ask
  for a backup, then make the fix safe to run twice.
- Never delete or merge products without the owner's OK.
- Commit, push and release only when the owner asks.
- Never run anything in `sql/legacy/`.

**Money and stock**

- The database posts cash and bank entries through triggers. The app must never insert
  `account_transactions` for sales, purchases, payments, expenses or returns.
- Stock changes only through documents, `adjust_stock` / `adjust_stock_logged`, or a stock count. A
  plain product update cannot change stock.
- Change saved bills only with `edit_sale_atomic`, and purchases with `edit_purchase_atomic`.
- Selling below zero stock is allowed on purpose; the later purchase settles it.
- `CartItem.stockFactor` = stock units used by one sold unit (a box of 12 = 12). Never lose it.

**Saving and offline**

- New sales and purchases get their id on the device (`newDocumentId()`), so a retry cannot make a
  second bill.
- Queue offline only when `isNetworkError(e)` is true. A refusal by the database goes to Sync Issues.
- A bill edit belongs to its own bill tab. Keep `test/edit_bill_safety_test.dart` passing.

**Code style**

- Use `PaymentMethods.normalize`, `ErrorMessages.parse(e)` and `Logger` (never `print`).
- Use `SupabaseConfig.url`, not a fixed address.
- Fix analyzer warnings; do not hide them.
- New database change: new file `sql/YYYY_MM_name.sql`, safe to run twice, with grants, a check in
  `verify_schema.sql` and a test in `sql/tests/scenario_test.sql`.

**Owner decisions (keep)**

- Bills print "QUOTATION" at the top and no shop name.
- On the Windows till, three Enters (quantity, price, total) add a line.
- No PIN locks in the Windows app. PIN sign-in stays.
- The Wholesale / Bulk price tiers stay hidden (`_showPriceTiers = false`).

## 11. Older documents that are out of date

- **CLAUDE.md:** its Android `adb install -r` instruction no longer works (use the Play Store), and it
  still lists the CA certificates and VC++ files as open, although both are done.
- **SETUP_GUIDE.md:** describes the first version and a `setup.sql` that is not the current schema.
- **docs/PLAN.md:** an old plan for accounting fixes.

Some working files exist only on the owner's PC and are not in git: the box-cost repair, the cash-book
report, the below-cost report, the log-size report, product clean-up scripts, QA folders and the
multi-shop idea document (`dream project.md`). Ask the owner for them when needed.
