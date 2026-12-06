-- Reverses 458: drops the read-only function. No data is touched. Modal (M-2) and the app (W-2) callers must be rolled
-- back first or they fail with "function does not exist".
SET LOCAL lock_timeout = '10s';

DROP FUNCTION IF EXISTS public.crm_company_history(TEXT, UUID, UUID, INTEGER, INTEGER);
