-- =====================================================================
-- verify_schema.sql — READ-ONLY health check of the live database (#1)
-- Run in the Supabase SQL editor before and after 2026_10_audit_fixes.sql.
-- Every row should say OK after the migration. Nothing is changed.
-- =====================================================================
WITH
req_cols(tbl, col) AS (VALUES
  ('sales','invoice_no'),('sales','paid_at_sale'),('sales','taxable_amount'),('sales','cgst_amount'),
  ('sales','sgst_amount'),('sales','igst_amount'),('sales','due_date'),('sales','extra_charges'),
  ('sales','round_off'),('sales','updated_at'),('sales','cash_amount'),('sales','digital_amount'),
  ('purchases','payment_method'),('purchases','round_off'),('purchases','paid_at_purchase'),
  ('purchases','taxable_amount'),('expenses','payment_method'),('customers','gstin'),
  ('customers','state_code'),('customers','credit_limit'),('customers','portal_token'),
  ('products','unit_type'),('products','pieces_per_unit'),('products','selling_price_2'),
  ('products','sfw'),('products','tamil_name'),('product_returns','original_sale_id'),
  ('product_returns','return_amount'),('product_returns','credit_adjusted'),('product_returns','refund_method'),
  ('product_returns','cost_amount'),('account_transactions','ref_type'),('account_transactions','ref_id'),
  ('account_transactions','source'),('audit_log','entity_type'),('purchase_orders','purchase_id'),
  ('shop_settings','state_code'),('legacy_postings','amount')),
req_funcs(sig) AS (VALUES
  ('delete_sale_atomic(uuid)'),('create_return_atomic(uuid,uuid,uuid,text,numeric,numeric,numeric,text,uuid,text)'),
  ('return_full_sale(uuid,text)'),('create_damaged_atomic(uuid,uuid,text,numeric,numeric,text,uuid)'),
  ('delete_purchase_atomic(uuid)'),('receive_purchase_order(uuid,boolean,numeric,text,jsonb)'),
  ('transfer_between_accounts(uuid,uuid,numeric,text,uuid)'),('get_account_summary(timestamp with time zone,timestamp with time zone,uuid)'),
  ('merge_duplicate_accounts()'),('get_balance_sheet()'),('get_cash_flow(timestamp with time zone,timestamp with time zone)'),
  ('get_gstr3b_summary(timestamp with time zone,timestamp with time zone)'),('get_reports_summary(timestamp with time zone,timestamp with time zone)'),
  ('get_inventory_health()'),('get_receivables_aging()'),('get_dashboard_summary()'),('restore_backup(jsonb,text)'),
  ('factory_reset(text,text)'),('admin_set_staff(uuid,text,text,boolean,text)'),('admin_delete_staff(uuid)'),
  ('get_customer_portal(uuid)'),('adjust_stock(uuid,numeric)'),('guard_product_stock()')),
checks AS (
  SELECT 1 AS ord, 'migration v100 recorded' AS check_name,
         CASE WHEN (SELECT count(*) FROM information_schema.columns WHERE table_schema='public' AND (table_name, column_name) IN (('schema_migrations','version'))) = 1
                   AND (xpath('//v/text()', query_to_xml('SELECT count(*) AS v FROM public.schema_migrations WHERE version = ''v100''', false, true, '')))[1]::text::int > 0
              THEN 'OK' ELSE 'MISSING' END AS status,
         '2026_10_audit_fixes.sql applied' AS detail
  UNION ALL
  SELECT 2, 'required columns',
         CASE WHEN count(*) = 0 THEN 'OK' ELSE 'MISSING' END,
         coalesce(string_agg(tbl || '.' || col, ', '), 'all present')
  FROM req_cols r
  WHERE NOT EXISTS (SELECT 1 FROM information_schema.columns c
                    WHERE c.table_schema = 'public' AND c.table_name = r.tbl AND c.column_name = r.col)
  UNION ALL
  SELECT 3, 'required functions',
         CASE WHEN count(*) = 0 THEN 'OK' ELSE 'MISSING' END,
         coalesce(string_agg(sig, ', '), 'all present')
  FROM req_funcs f
  WHERE NOT EXISTS (SELECT 1 FROM pg_proc p WHERE p.pronamespace = 'public'::regnamespace
                    AND replace(p.oid::regprocedure::text, 'public.', '') = f.sig)
  UNION ALL
  SELECT 4, 'no duplicate overloads of report functions',
         CASE WHEN count(*) = 0 THEN 'OK' ELSE 'PROBLEM' END,
         coalesce(string_agg(proname || ' x' || n, ', '), 'one definition each')
  FROM (SELECT proname, count(*) n FROM pg_proc WHERE pronamespace = 'public'::regnamespace
          AND proname IN ('get_monthly_profit','get_category_sales','get_daily_sales_trend','get_monthly_sales_summary',
                          'add_inventory_batch','edit_sale_atomic','create_return_atomic','get_receivables_aging')
        GROUP BY proname HAVING count(*) > 1) d
  UNION ALL
  SELECT 5, 'signup ignores client-supplied role',
         CASE WHEN to_regprocedure('public.handle_new_user()') IS NULL THEN 'MISSING'
              WHEN pg_get_functiondef(to_regprocedure('public.handle_new_user()')) ILIKE '%raw_user_meta_data->>''role''%'
              THEN 'PROBLEM' ELSE 'OK' END,
         'handle_new_user must not read raw_user_meta_data->>role'
  UNION ALL
  SELECT 6, 'RLS enabled on every public table',
         CASE WHEN count(*) = 0 THEN 'OK' ELSE 'PROBLEM' END,
         coalesce(string_agg(relname, ', '), 'all tables protected')
  FROM pg_class WHERE relnamespace = 'public'::regnamespace AND relkind = 'r' AND NOT relrowsecurity
  UNION ALL
  SELECT 7, 'no "allow everything" policies',
         CASE WHEN count(*) = 0 THEN 'OK' ELSE 'PROBLEM' END,
         coalesce(string_agg(tablename || ':' || policyname, ', '), 'none')
  FROM pg_policies
  WHERE schemaname = 'public' AND (qual = 'true' OR with_check = 'true')
    AND NOT (tablename = 'app_config' AND cmd = 'SELECT')
  UNION ALL
  SELECT 8, 'anon can execute only the allowed functions',
         CASE WHEN count(*) = 0 THEN 'OK' ELSE 'PROBLEM' END,
         coalesce(string_agg(proname, ', '), 'only is_admin, is_active_member, get_customer_portal')
  FROM pg_proc p
  WHERE p.pronamespace = 'public'::regnamespace AND has_function_privilege('anon', p.oid, 'EXECUTE')
    AND p.proname NOT IN ('is_admin','is_active_member','get_customer_portal')
  UNION ALL
  SELECT 9, 'staff cannot call money/stock mutators directly',
         CASE WHEN count(*) = 0 THEN 'OK' ELSE 'PROBLEM' END,
         coalesce(string_agg(proname, ', '), 'internal helpers are not exposed')
  FROM pg_proc p
  WHERE p.pronamespace = 'public'::regnamespace AND has_function_privilege('authenticated', p.oid, 'EXECUTE')
    AND p.proname IN ('increment_stock','decrement_stock','deduct_stock_fifo','restore_stock_fifo','add_inventory_batch',
                      'resolve_account','reconcile_postings','sale_apply_items','fifo_take','populate_daily_analytics')
  UNION ALL
  SELECT 10, 'document triggers installed',
         CASE WHEN count(*) >= 6 THEN 'OK' ELSE 'MISSING' END,
         count(*) || ' posting triggers'
  FROM pg_trigger WHERE NOT tgisinternal AND tgname LIKE 'b\_%postings'
  UNION ALL
  SELECT 11, 'stock matches batches',
         CASE WHEN NOT (SELECT count(*) FROM information_schema.columns WHERE table_schema='public' AND (table_name, column_name) IN (('products','stock'),('products','id'),('inventory_batches','remaining'),('inventory_batches','product_id'))) = 4 THEN 'MISSING'
              WHEN (xpath('//v/text()', query_to_xml('SELECT count(*) AS v FROM public.products p WHERE p.stock < coalesce((SELECT sum(remaining) FROM public.inventory_batches b WHERE b.product_id = p.id), 0) - 0.001', false, true, '')))[1]::text::int = 0 THEN 'OK' ELSE 'INFO' END,
         CASE WHEN NOT (SELECT count(*) FROM information_schema.columns WHERE table_schema='public' AND (table_name, column_name) IN (('products','stock'),('products','id'),('inventory_batches','remaining'),('inventory_batches','product_id'))) = 4 THEN 'products/inventory_batches not set up yet'
              ELSE (xpath('//v/text()', query_to_xml('SELECT count(*) AS v FROM public.products p WHERE p.stock < coalesce((SELECT sum(remaining) FROM public.inventory_batches b WHERE b.product_id = p.id), 0) - 0.001', false, true, '')))[1]::text || ' product(s) where stock < units in batches (use Stock Count to fix)' END
  UNION ALL
  SELECT 12, 'cash book: balance vs journal',
         CASE WHEN NOT (SELECT count(*) FROM information_schema.columns WHERE table_schema='public' AND (table_name, column_name) IN (('accounts','id'),('accounts','name'),('accounts','balance'),('account_transactions','account_id'),('account_transactions','type'),('account_transactions','amount'))) = 6 THEN 'MISSING'
              WHEN coalesce((xpath('//v/text()', query_to_xml('SELECT coalesce(string_agg(name || '' differs by '' || round(diff, 2), ''; ''), '''') AS v FROM (SELECT a.name, a.balance - coalesce(sum(CASE WHEN t.type=''in'' THEN t.amount ELSE -t.amount END), 0) AS diff FROM public.accounts a LEFT JOIN public.account_transactions t ON t.account_id = a.id GROUP BY a.id, a.name, a.balance) x WHERE abs(diff) >= 0.01', false, true, '')))[1]::text, '') = '' THEN 'OK' ELSE 'INFO' END,
         CASE WHEN NOT (SELECT count(*) FROM information_schema.columns WHERE table_schema='public' AND (table_name, column_name) IN (('accounts','id'),('accounts','name'),('accounts','balance'),('account_transactions','account_id'),('account_transactions','type'),('account_transactions','amount'))) = 6 THEN 'accounts/account_transactions not set up yet'
              WHEN coalesce((xpath('//v/text()', query_to_xml('SELECT coalesce(string_agg(name || '' differs by '' || round(diff, 2), ''; ''), '''') AS v FROM (SELECT a.name, a.balance - coalesce(sum(CASE WHEN t.type=''in'' THEN t.amount ELSE -t.amount END), 0) AS diff FROM public.accounts a LEFT JOIN public.account_transactions t ON t.account_id = a.id GROUP BY a.id, a.name, a.balance) x WHERE abs(diff) >= 0.01', false, true, '')))[1]::text, '') = '' THEN 'balances equal the journal'
              ELSE (xpath('//v/text()', query_to_xml('SELECT coalesce(string_agg(name || '' differs by '' || round(diff, 2), ''; ''), '''') AS v FROM (SELECT a.name, a.balance - coalesce(sum(CASE WHEN t.type=''in'' THEN t.amount ELSE -t.amount END), 0) AS diff FROM public.accounts a LEFT JOIN public.account_transactions t ON t.account_id = a.id GROUP BY a.id, a.name, a.balance) x WHERE abs(diff) >= 0.01', false, true, '')))[1]::text || ' (opening balance or past drift)' END
  UNION ALL
  SELECT 13, 'customer balances match sales',
         CASE WHEN NOT (SELECT count(*) FROM information_schema.columns WHERE table_schema='public' AND (table_name, column_name) IN (('customers','id'),('customers','total_credit'),('sales','customer_id'),('sales','due_amount'))) = 4 THEN 'MISSING'
              WHEN (xpath('//v/text()', query_to_xml('SELECT count(*) AS v FROM public.customers c WHERE abs(coalesce(c.total_credit, 0) - coalesce((SELECT sum(due_amount) FROM public.sales s WHERE s.customer_id = c.id AND s.due_amount > 0), 0)) > 0.01', false, true, '')))[1]::text::int = 0 THEN 'OK' ELSE 'PROBLEM' END,
         CASE WHEN NOT (SELECT count(*) FROM information_schema.columns WHERE table_schema='public' AND (table_name, column_name) IN (('customers','id'),('customers','total_credit'),('sales','customer_id'),('sales','due_amount'))) = 4 THEN 'customers/sales columns not set up yet'
              ELSE (xpath('//v/text()', query_to_xml('SELECT count(*) AS v FROM public.customers c WHERE abs(coalesce(c.total_credit, 0) - coalesce((SELECT sum(due_amount) FROM public.sales s WHERE s.customer_id = c.id AND s.due_amount > 0), 0)) > 0.01', false, true, '')))[1]::text || ' customer(s) out of step' END
  UNION ALL
  SELECT 14, 'active admins',
         CASE WHEN NOT (SELECT count(*) FROM information_schema.columns WHERE table_schema='public' AND (table_name, column_name) IN (('profiles','role'),('profiles','active'))) = 2 THEN 'MISSING'
              WHEN (xpath('//v/text()', query_to_xml('SELECT count(*) AS v FROM public.profiles WHERE role = ''admin'' AND coalesce(active, true)', false, true, '')))[1]::text::int >= 1 THEN 'OK' ELSE 'PROBLEM' END,
         CASE WHEN NOT (SELECT count(*) FROM information_schema.columns WHERE table_schema='public' AND (table_name, column_name) IN (('profiles','role'),('profiles','active'))) = 2 THEN 'profiles.role/active missing'
              ELSE (xpath('//v/text()', query_to_xml('SELECT count(*) AS v FROM public.profiles WHERE role = ''admin'' AND coalesce(active, true)', false, true, '')))[1]::text || ' active admin(s)' END
  UNION ALL
  SELECT 15, 'sale time guard',
         CASE WHEN count(*) = 1 THEN 'OK' ELSE 'MISSING' END,
         CASE WHEN count(*) = 1 THEN 'a wrong PC clock cannot misdate a bill'
              ELSE 'run sql/2026_10_sale_time_guard.sql' END
  FROM pg_trigger WHERE NOT tgisinternal AND tgname = 'a_sales_guard_time'
  UNION ALL
  SELECT 16, 'app can edit products',
         CASE WHEN to_regprocedure('public.app_bulk_mode()') IS NULL THEN 'MISSING'
              WHEN has_function_privilege('authenticated', 'public.app_bulk_mode()', 'EXECUTE') THEN 'OK' ELSE 'PROBLEM' END,
         CASE WHEN to_regprocedure('public.app_bulk_mode()') IS NOT NULL
                   AND has_function_privilege('authenticated', 'public.app_bulk_mode()', 'EXECUTE')
              THEN 'stock guard can run for the app user'
              ELSE 'product edits fail ("permission denied for function app_bulk_mode") — run sql/2026_10_stage1_fixes.sql' END
  UNION ALL
  SELECT 17, 'receivables aging',
         CASE WHEN to_regprocedure('public.get_receivables_aging()') IS NULL THEN 'MISSING'
              WHEN pg_get_functiondef(to_regprocedure('public.get_receivables_aging()')) ILIKE '%due_date::date%' THEN 'OK' ELSE 'PROBLEM' END,
         CASE WHEN to_regprocedure('public.get_receivables_aging()') IS NOT NULL
                   AND pg_get_functiondef(to_regprocedure('public.get_receivables_aging()')) ILIKE '%due_date::date%'
              THEN 'works with date or timestamp due dates'
              ELSE 'fails on timestamp due_date — run sql/2026_10_stage1_fixes.sql' END
  UNION ALL
  SELECT 18, 'damaged entries can be deleted',
         CASE WHEN to_regprocedure('public.delete_damaged_atomic(uuid)') IS NULL THEN 'MISSING'
              WHEN has_function_privilege('authenticated', 'public.delete_damaged_atomic(uuid)', 'EXECUTE')
                   AND NOT has_function_privilege('anon', 'public.delete_damaged_atomic(uuid)', 'EXECUTE') THEN 'OK'
              ELSE 'PROBLEM' END,
         CASE WHEN to_regprocedure('public.delete_damaged_atomic(uuid)') IS NULL
              THEN 'a wrong damaged entry cannot be deleted — run sql/2026_10_stage2_fixes.sql'
              ELSE 'delete puts the stock back' END
  UNION ALL
  SELECT 19, 'purchase cash / UPI split',
         CASE WHEN NOT EXISTS (SELECT 1 FROM information_schema.columns
                               WHERE table_schema = 'public' AND table_name = 'purchases' AND column_name = 'digital_amount')
                   OR to_regprocedure('public.edit_purchase_atomic(uuid, jsonb, numeric, uuid, text, boolean, numeric, numeric, text, text, numeric, numeric, numeric)') IS NULL
              THEN 'MISSING'
              WHEN pg_get_functiondef(to_regprocedure('public.purchase_postings(public.purchases)')) ILIKE '%p.digital_amount%'
                   AND NOT has_function_privilege('anon', 'public.edit_purchase_atomic(uuid, jsonb, numeric, uuid, text, boolean, numeric, numeric, text, text, numeric, numeric, numeric)', 'EXECUTE')
              THEN 'OK' ELSE 'PROBLEM' END,
         CASE WHEN EXISTS (SELECT 1 FROM information_schema.columns
                           WHERE table_schema = 'public' AND table_name = 'purchases' AND column_name = 'digital_amount')
              THEN 'a supplier bill can be paid part cash, part UPI'
              ELSE 'split purchases are refused — run sql/2026_10_purchase_split.sql' END
  UNION ALL
  SELECT 20, 'edit a purchase after a sale',
         CASE WHEN to_regprocedure('public.purchase_rebalance_items(public.purchases, public.purchases)') IS NULL THEN 'MISSING'
              WHEN pg_get_functiondef(to_regprocedure('public.edit_purchase_atomic(uuid, jsonb, numeric, uuid, text, boolean, numeric, numeric, text, text, numeric, numeric, numeric)'))
                   ILIKE '%purchase_rebalance_items%'
                   AND NOT has_function_privilege('anon', 'public.purchase_rebalance_items(public.purchases, public.purchases)', 'EXECUTE')
              THEN 'OK' ELSE 'PROBLEM' END,
         CASE WHEN to_regprocedure('public.purchase_rebalance_items(public.purchases, public.purchases)') IS NULL
              THEN 'a purchase cannot be edited once any of it is sold — run sql/2026_10_purchase_split.sql again'
              ELSE 'items can be added / changed after some stock was sold' END
  UNION ALL
  SELECT 21, 'sell before the purchase is entered (negative stock)',
         CASE WHEN to_regprocedure('public.settle_stock_deficit(uuid, numeric, numeric)') IS NULL THEN 'MISSING'
              WHEN NOT EXISTS (SELECT 1 FROM pg_constraint WHERE conname = 'products_stock_non_negative')
                   AND pg_get_functiondef(to_regprocedure('public.purchase_apply_items(public.purchases)')) ILIKE '%settle_stock_deficit%'
                   AND pg_get_functiondef(to_regprocedure('public.sale_apply_items(jsonb)')) NOT ILIKE '%v_new_stock := 0%'
                   AND NOT has_function_privilege('authenticated', 'public.settle_stock_deficit(uuid, numeric, numeric)', 'EXECUTE')
              THEN 'OK' ELSE 'PROBLEM' END,
         CASE WHEN to_regprocedure('public.settle_stock_deficit(uuid, numeric, numeric)') IS NULL
              THEN 'stock stops at 0 and later purchases over-count — run sql/2026_10_stock_negative.sql'
              ELSE 'sold 12 at 0 stock = -12; purchase 100 later = 88' END
  UNION ALL
  SELECT 22, 'owner summary for IdealCash',
         CASE WHEN to_regprocedure('public.get_owner_summary()') IS NULL OR to_regclass('public.owner_viewers') IS NULL THEN 'MISSING'
              WHEN has_function_privilege('authenticated', 'public.get_owner_summary()', 'EXECUTE')
                   AND NOT has_function_privilege('anon', 'public.get_owner_summary()', 'EXECUTE')
                   AND NOT has_function_privilege('authenticated', 'public.balance_sheet_figures()', 'EXECUTE')
                   AND pg_get_functiondef(to_regprocedure('public.get_balance_sheet()')) ILIKE '%balance_sheet_figures%'
                   AND (SELECT relrowsecurity FROM pg_class WHERE oid = to_regclass('public.owner_viewers'))
              THEN 'OK' ELSE 'PROBLEM' END,
         CASE WHEN to_regprocedure('public.get_owner_summary()') IS NULL OR to_regclass('public.owner_viewers') IS NULL
              THEN 'IdealCash cannot show Ideal Store — run sql/2026_10_owner_summary.sql'
              ELSE (xpath('//v/text()', query_to_xml('SELECT count(*) AS v FROM public.owner_viewers', false, true, '')))[1]::text
                   || ' viewer login(s). If 2026_10_audit_fixes.sql is run again, run 2026_10_owner_summary.sql again too' END
  UNION ALL
  SELECT 23, 'empty products hide after 30 days',
         CASE WHEN to_regprocedure('public.hide_idle_products(integer)') IS NULL
                   OR to_regprocedure('public.show_product(uuid)') IS NULL THEN 'MISSING'
              WHEN EXISTS (SELECT 1 FROM pg_trigger WHERE tgname = 'unhide_products_on_stock'
                             AND tgrelid = 'public.products'::regclass AND NOT tgisinternal)
                   AND has_function_privilege('authenticated', 'public.hide_idle_products(integer)', 'EXECUTE')
                   AND NOT has_function_privilege('anon', 'public.hide_idle_products(integer)', 'EXECUTE')
                   AND NOT has_function_privilege('anon', 'public.show_product(uuid)', 'EXECUTE')
              THEN 'OK' ELSE 'PROBLEM' END,
         CASE WHEN to_regprocedure('public.hide_idle_products(integer)') IS NULL
              THEN 'empty products stay on every list — run sql/2026_10_hide_idle_products.sql'
              ELSE (xpath('//v/text()', query_to_xml('SELECT count(*) AS v FROM public.products WHERE hidden_at IS NOT NULL', false, true, '')))[1]::text
                   || ' product(s) hidden now' END
  UNION ALL
  SELECT 24, 'stock tools: count, Stock In log, supplier returns, history',
         CASE WHEN to_regprocedure('public.get_stock_history(uuid, integer)') IS NULL
                   OR to_regclass('public.supplier_returns') IS NULL THEN 'MISSING'
              WHEN to_regprocedure('public.save_stock_count(uuid, numeric, numeric, text)') IS NOT NULL
                   AND to_regprocedure('public.create_supplier_return(uuid, uuid, text, jsonb, text, text)') IS NOT NULL
                   AND to_regprocedure('public.adjust_stock_logged(uuid, numeric, text)') IS NOT NULL
                   AND 'supplier_returns' = ANY (public.backup_table_list())
                   AND EXISTS (SELECT 1 FROM pg_trigger WHERE tgname = 'z_clear_inventory_logs' AND NOT tgisinternal)
                   AND NOT has_function_privilege('anon', 'public.get_stock_history(uuid, integer)', 'EXECUTE')
                   AND (SELECT relrowsecurity FROM pg_class WHERE oid = to_regclass('public.supplier_returns'))
              THEN 'OK' ELSE 'PROBLEM' END,
         CASE WHEN to_regclass('public.supplier_returns') IS NULL
              THEN 'no stock history or supplier returns — run sql/2026_10_inventory_tools.sql'
              WHEN NOT ('supplier_returns' = ANY (public.backup_table_list()))
              THEN 'backups miss the new tables — run sql/2026_10_inventory_tools.sql again'
              ELSE 'count while selling, Stock In/Out log, return to supplier, product history' END
  UNION ALL
  SELECT 25, 'slim logs + monthly clean-up',
         CASE WHEN to_regprocedure('public.purge_old_logs(integer)') IS NULL THEN 'MISSING'
              WHEN pg_get_functiondef(to_regprocedure('public.audit_trigger_func()')) ILIKE '%slim logs%'
                   AND EXISTS (SELECT 1 FROM pg_trigger WHERE tgname = 'a_slim_transaction_edits' AND NOT tgisinternal)
                   AND EXISTS (SELECT 1 FROM pg_trigger WHERE tgname = 'z_audit_product_prices' AND NOT tgisinternal)
                   AND NOT has_function_privilege('authenticated', 'public.purge_old_logs(integer)', 'EXECUTE')
                   AND NOT has_function_privilege('anon', 'public.purge_old_logs(integer)', 'EXECUTE')
              THEN CASE WHEN to_regclass('cron.job') IS NULL
                          OR (xpath('//v/text()', query_to_xml('SELECT count(*) AS v FROM cron.job WHERE jobname = ''ideal-purge-old-logs''', false, true, '')))[1]::text::int = 0
                        THEN 'INFO' ELSE 'OK' END
              ELSE 'PROBLEM' END,
         CASE WHEN to_regprocedure('public.purge_old_logs(integer)') IS NULL
              THEN 'every bill is copied into audit_log — run sql/2026_12_slim_logs.sql'
              WHEN pg_get_functiondef(to_regprocedure('public.audit_trigger_func()')) NOT ILIKE '%slim logs%'
              THEN 'full logging is back (2026_10_audit_fixes.sql was run again) — run sql/2026_12_slim_logs.sql again'
              WHEN to_regclass('cron.job') IS NULL
              THEN 'monthly clean-up NOT scheduled — enable pg_cron (Database -> Extensions), then run sql/2026_12_slim_logs.sql again'
              WHEN (xpath('//v/text()', query_to_xml('SELECT count(*) AS v FROM cron.job WHERE jobname = ''ideal-purge-old-logs''', false, true, '')))[1]::text::int = 0
              THEN 'monthly clean-up NOT scheduled — run sql/2026_12_slim_logs.sql again'
              ELSE 'logs: deletes, edits, price changes; older than 90 days removed monthly' END
)
SELECT check_name, status, detail FROM checks ORDER BY ord;
