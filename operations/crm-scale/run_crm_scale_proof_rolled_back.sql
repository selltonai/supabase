-- The CRM scale proof in one transaction that is rolled back (DB-13): seed, check, ROLLBACK. Nothing stays, nothing
-- is ever visible to another session (Modal's dispatcher, the app). Run from this folder:
--   psql -v ON_ERROR_STOP=1 -f run_crm_scale_proof_rolled_back.sql
-- On an error psql stops and the open transaction is rolled back when the session ends.
BEGIN;
\i seed_crm_scale.sql
\i check_crm_scale.sql
ROLLBACK;
