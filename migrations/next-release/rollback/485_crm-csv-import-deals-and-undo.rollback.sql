-- Reverses 485: the two CSV import functions are dropped. Deals, people and companies an import made stay; their
-- links in crm_external_ids keep created_run_id, so a later 485 undoes them again within the window. The Modal
-- csv_import job (I-12) and the app's /api/deals/import/[id]/undo must be rolled back first, or they fail with
-- "function does not exist".
SET LOCAL lock_timeout = '10s';

DROP FUNCTION IF EXISTS public.crm_undo_import(TEXT, UUID, INTEGER);
DROP FUNCTION IF EXISTS public.crm_import_deals(TEXT, UUID, JSONB);
