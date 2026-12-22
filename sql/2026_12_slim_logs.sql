-- =====================================================================
-- 2026_12_slim_logs.sql — keep only the logs that matter (Dec 2026)
--
-- Before: every new bill, purchase, expense, payment, cash-book line and
-- customer/supplier balance refresh was copied into audit_log, and every
-- bill edit was stored twice (audit_log + transaction_edits, old AND new).
-- On 22 Dec 2026 that was 46 MB + 14 MB of a 103 MB database.
--
-- After:
--   audit_log keeps   - deleted documents (full copy of what was deleted)
--                     - edits NOT made through the edit screens (old version)
--                     - manual cash-book entries changed or deleted
--                     - price changes (product, old price -> new price)
--                     - the app's own entries (bill / expense / product
--                       deleted or edited, PIN change)
--   transaction_edits - one row per bill / purchase edit: reason + old version
--                       (the new version is the bill itself, so it is not kept)
--   stock adjustments - already kept in stock_adjustments / stock_reconciliation
--   purge_old_logs()  - removes rows older than 90 days (deleted bills,
--                       purchases, expenses, payments and returns: 365 days), and the
--                       old copies this file stops making. pg_cron runs it monthly.
--
-- Bills, stock, cash, credit, offline billing and reports do not read these
-- tables, so nothing else changes.
--
-- Run in Supabase -> SQL Editor (back up first). Safe to run again.
-- If 2026_10_audit_fixes.sql is ever run again, run this file again after it.
-- The first clean-up and VACUUM FULL are separate steps (see the bottom).
-- =====================================================================
BEGIN;

-- 1. The shared audit trigger: no copies of new rows, old version only -----
CREATE OR REPLACE FUNCTION public.audit_trigger_func() RETURNS trigger
LANGUAGE plpgsql SECURITY DEFINER SET search_path = public AS $$
-- slim logs (2026_12_slim_logs.sql)
BEGIN
  IF public.app_bulk_mode() THEN RETURN NULL; END IF;
  -- a new document is its own record
  IF TG_OP = 'INSERT' THEN RETURN NULL; END IF;
  -- cash-book lines of documents are rebuilt from the documents
  IF TG_TABLE_NAME = 'account_transactions'
     AND coalesce(to_jsonb(OLD)->>'source', '') <> 'manual' THEN
    RETURN NULL;
  END IF;
  IF TG_OP = 'UPDATE' THEN
    -- balance refreshes after every credit bill / supplier bill
    IF TG_TABLE_NAME IN ('customers', 'suppliers') THEN RETURN NULL; END IF;
    -- edit screens (edit_sale_atomic / edit_purchase_atomic / returns) keep
    -- their own record in transaction_edits or product_returns
    IF TG_TABLE_NAME IN ('sales', 'purchases')
       AND coalesce(current_setting('app.doc_rpc', true), '') = 'on' THEN
      RETURN NULL;
    END IF;
    INSERT INTO audit_log (table_name, record_id, action, old_data, performed_by, entity_type, entity_id, user_id)
    VALUES (TG_TABLE_NAME, OLD.id, 'UPDATE', to_jsonb(OLD), auth.uid(), TG_TABLE_NAME, OLD.id::text, auth.uid());
  ELSE
    INSERT INTO audit_log (table_name, record_id, action, old_data, performed_by, entity_type, entity_id, user_id)
    VALUES (TG_TABLE_NAME, OLD.id, 'DELETE', to_jsonb(OLD), auth.uid(), TG_TABLE_NAME, OLD.id::text, auth.uid());
  END IF;
  RETURN NULL;
END $$;
REVOKE ALL ON FUNCTION public.audit_trigger_func() FROM PUBLIC, anon, authenticated;

-- 2. Price changes: one small row (they were not logged before) ------------
CREATE OR REPLACE FUNCTION public.log_price_change() RETURNS trigger
LANGUAGE plpgsql SECURITY DEFINER SET search_path = public AS $$
BEGIN
  IF public.app_bulk_mode() THEN RETURN NULL; END IF;
  INSERT INTO audit_log (table_name, record_id, action, old_data, new_data, performed_by,
                         entity_type, entity_id, user_id, description)
  VALUES ('products', NEW.id, 'PRICE',
          jsonb_build_object('purchase_price', OLD.purchase_price, 'selling_price', OLD.selling_price,
                             'selling_price_2', OLD.selling_price_2),
          jsonb_build_object('purchase_price', NEW.purchase_price, 'selling_price', NEW.selling_price,
                             'selling_price_2', NEW.selling_price_2),
          auth.uid(), 'products', NEW.id::text, auth.uid(), NEW.name);
  RETURN NULL;
END $$;
REVOKE ALL ON FUNCTION public.log_price_change() FROM PUBLIC, anon, authenticated;

DROP TRIGGER IF EXISTS z_audit_product_prices ON products;
CREATE TRIGGER z_audit_product_prices AFTER UPDATE ON products
  FOR EACH ROW
  WHEN (OLD.purchase_price IS DISTINCT FROM NEW.purchase_price
        OR OLD.selling_price IS DISTINCT FROM NEW.selling_price
        OR OLD.selling_price_2 IS DISTINCT FROM NEW.selling_price_2)
  EXECUTE FUNCTION public.log_price_change();

-- 3. transaction_edits: keep the reason and the old version only -----------
CREATE OR REPLACE FUNCTION public.slim_transaction_edit() RETURNS trigger
LANGUAGE plpgsql SECURITY DEFINER SET search_path = public AS $$
BEGIN
  NEW.new_data := '{}'::jsonb;     -- the new version is the bill itself
  RETURN NEW;
END $$;
REVOKE ALL ON FUNCTION public.slim_transaction_edit() FROM PUBLIC, anon, authenticated;

DROP TRIGGER IF EXISTS a_slim_transaction_edits ON transaction_edits;
CREATE TRIGGER a_slim_transaction_edits BEFORE INSERT ON transaction_edits
  FOR EACH ROW EXECUTE FUNCTION public.slim_transaction_edit();

CREATE INDEX IF NOT EXISTS idx_transaction_edits_created ON transaction_edits(created_at);
CREATE INDEX IF NOT EXISTS idx_transaction_edits_tx ON transaction_edits(transaction_id);

-- 4. Clean-up: rows older than p_days (deleted documents: 365 days), and the
--    copies we no longer make ----------------------------------------------
-- Not callable from the app (no GRANT to authenticated on purpose): only the
-- SQL Editor and pg_cron (both run as postgres) use it.
CREATE OR REPLACE FUNCTION public.purge_old_logs(p_days integer DEFAULT 90)
RETURNS TABLE (audit_rows_deleted bigint, audit_rows_slimmed bigint,
               edit_rows_deleted bigint, edit_rows_slimmed bigint)
LANGUAGE plpgsql SECURITY DEFINER SET search_path = public AS $$
DECLARE
  v_cut timestamptz;
  v_cut_deleted timestamptz;   -- deleted bills / purchases / expenses / payments / returns
  a_del bigint; a_slim bigint; e_del bigint; e_slim bigint;
BEGIN
  IF p_days IS NULL OR p_days < 30 THEN
    RAISE EXCEPTION 'Keep at least 30 days of logs (asked for %)', p_days USING ERRCODE = 'P0001';
  END IF;
  v_cut := now() - make_interval(days => p_days);
  v_cut_deleted := now() - make_interval(days => greatest(p_days, 365));

  DELETE FROM audit_log a
  WHERE (a.created_at < v_cut
         AND NOT (a.action = 'DELETE'
                  AND a.table_name IN ('sales', 'purchases', 'expenses', 'payments', 'supplier_payments', 'product_returns')))
     -- deleted bills, purchases, expenses, payments and returns are kept for a year
     OR (a.created_at < v_cut_deleted AND a.action = 'DELETE'
         AND a.table_name IN ('sales', 'purchases', 'expenses', 'payments', 'supplier_payments', 'product_returns'))
     -- copies of new documents
     OR (a.table_name IS NOT NULL AND a.action = 'INSERT')
     -- cash-book lines of documents
     OR (a.table_name = 'account_transactions'
         AND coalesce(a.old_data->>'source', a.new_data->>'source', '') <> 'manual')
     -- balance refreshes
     OR (a.table_name IN ('customers', 'suppliers') AND a.action = 'UPDATE')
     -- the same edit is already in transaction_edits (same transaction = same time)
     OR (a.table_name IN ('sales', 'purchases') AND a.action = 'UPDATE'
         AND EXISTS (SELECT 1 FROM transaction_edits te
                     WHERE te.transaction_id = a.record_id AND te.created_at = a.created_at))
     -- app entries no longer written
     OR (a.table_name IS NULL AND a.action IN ('sign_in', 'sign_out', 'create'));
  GET DIAGNOSTICS a_del = ROW_COUNT;

  -- edits kept: the old version is enough
  UPDATE audit_log SET new_data = NULL
  WHERE table_name IN ('sales', 'purchases', 'expenses', 'payments', 'supplier_payments',
                       'product_returns', 'account_transactions')
    AND action = 'UPDATE' AND new_data IS NOT NULL;
  GET DIAGNOSTICS a_slim = ROW_COUNT;

  DELETE FROM transaction_edits WHERE created_at < v_cut;
  GET DIAGNOSTICS e_del = ROW_COUNT;

  UPDATE transaction_edits SET new_data = '{}'::jsonb WHERE new_data <> '{}'::jsonb;
  GET DIAGNOSTICS e_slim = ROW_COUNT;

  RETURN QUERY SELECT a_del, a_slim, e_del, e_slim;
END $$;
REVOKE ALL ON FUNCTION public.purge_old_logs(integer) FROM PUBLIC, anon, authenticated;

-- 5. Monthly job: 2nd of every month, 3:00 AM India time (21:30 UTC on the 1st)
DO $$
BEGIN
  IF EXISTS (SELECT 1 FROM pg_extension WHERE extname = 'pg_cron') THEN
    PERFORM cron.schedule('ideal-purge-old-logs', '30 21 1 * *',
                          'SELECT public.purge_old_logs(90)');
    RAISE NOTICE 'Monthly log clean-up scheduled (2nd of each month, 3 AM IST).';
  ELSE
    RAISE NOTICE 'pg_cron is not enabled: Database -> Extensions -> pg_cron -> Enable, then run this file again.';
  END IF;
END $$;

COMMIT;

-- =====================================================================
-- AFTER this file (separate steps, owner runs them by hand):
--
--   First clean-up (any time; it only deletes log rows):
--     SELECT * FROM public.purge_old_logs(90);
--
--   Give the space back (ONLY at night, shop closed; locks the two log
--   tables for a few seconds, so a bill edit or delete would wait):
--     VACUUM FULL audit_log, transaction_edits;
--
--   New size:
--     SELECT pg_size_pretty(pg_database_size(current_database())) AS database,
--            pg_size_pretty(pg_total_relation_size('audit_log')) AS audit_log,
--            pg_size_pretty(pg_total_relation_size('transaction_edits')) AS transaction_edits;
-- =====================================================================
