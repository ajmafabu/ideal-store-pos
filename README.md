# Ideal Store POS

**Smart Store, Smart Business.** This is a point-of-sale and accounting app for Indian retail and wholesale shops, built with Flutter and Supabase. It runs the daily billing at IDEAL STORE, a wholesale general store in Tamil Nadu.

| Billing (Windows till) | Dashboard |
|---|---|
| ![Billing screen](docs/screenshots/billing.png) | ![Dashboard](docs/screenshots/dashboard.png) |

<sub>Dashboard figures are blurred.</sub>

## Features

**Billing**
- Fast desktop billing screen with keyboard shortcuts
- Barcode scanning and barcode label printing
- Bluetooth thermal printing and PDF invoices
- Offline billing: sales are saved locally and synced when the connection returns

**Accounts and GST**
- GST reports with CGST/SGST for local sales and IGST for inter-state sales
- Receivables aging, customer debts, expenses and supplier accounts
- Balance sheet, cash flow, profit details and daily reports

**Inventory**
- Purchases, purchase orders, returns and supplier returns
- Low-stock, slow-moving, damaged and hidden products
- Stock checks and a stock-health view
- Product names in English and Tamil

**Shop management**
- Admin and staff roles, plus a customer portal
- Analytics dashboard and AI insights
- Backups, server settings and a recovery guide ([if the server is down](docs/IF_SERVER_IS_DOWN.md))

## Tech stack

| Layer | Tools |
|---|---|
| App | Flutter / Dart (Windows desktop, Android) |
| State and routing | Riverpod, go_router |
| Backend | Supabase (PostgreSQL, row-level security, RPC functions) |
| Offline storage | Hive CE |
| Printing and reports | pdf, printing, flutter_bluetooth_printer, fl_chart |

## Project structure

```
lib/
  config/     Supabase and app settings
  models/     Sale, product, customer and other data models
  services/   Database and sync logic
  screens/    admin/, staff/, desktop/, shared/, customer/
  widgets/    Reusable UI parts
sql/          Database schema, functions and migrations
docs/         Operations guides
```

## Getting started

1. Install Flutter (Dart SDK 3.10 or later).
2. Create a Supabase project and run the SQL files in `sql/`. See [SETUP_GUIDE.md](SETUP_GUIDE.md).
3. Run the app with your own project values:
   ```bash
   flutter pub get
   flutter run --dart-define=SUPABASE_URL=https://YOUR-PROJECT.supabase.co \
               --dart-define=SUPABASE_ANON_KEY=YOUR_ANON_KEY
   ```

## Author

Built by [Mohamed Abuthahir](https://github.com/ajmafabu). I designed the product and directed an AI coding agent that wrote the code.

Privacy policy: [PRIVACY_POLICY.md](PRIVACY_POLICY.md)
