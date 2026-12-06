-- Rollback of 517_crm-imported-companies-back. The companies stay 'imported' (what the import stored); a cron without the
-- Modal change marks them again by itself.
SET LOCAL lock_timeout = '10s';

DROP FUNCTION IF EXISTS public.crm_restore_imported_companies(bigint, integer);
