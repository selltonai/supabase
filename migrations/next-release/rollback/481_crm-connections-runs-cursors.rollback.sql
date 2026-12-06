-- Reverses 481. Roll back 483 and 482 first (they reference crm_sync_runs and crm_connections).
-- Loses the connections (the csv rows are made again on the next import), the runs and the cursors.
SET LOCAL lock_timeout = '10s';

DROP FUNCTION IF EXISTS public.crm_ensure_csv_connection(text);
DROP TABLE IF EXISTS public.crm_sync_cursors;
DROP TABLE IF EXISTS public.crm_sync_runs;
DROP TABLE IF EXISTS public.crm_connections;
