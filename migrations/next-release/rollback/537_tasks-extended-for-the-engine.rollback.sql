-- Reverses 537: the two checks and the six columns 537 added to public.tasks. Nothing the old product has is touched.
-- Lossy once the engine writes them (after E-T1): its tasks lose their snooze, source, proposal flag and prepared
-- link, and become plain tasks the engine can no longer close by their source. Check first:
--   SELECT count(*) FILTER (WHERE source_kind IS NOT NULL) AS sourced, count(*) FILTER (WHERE proposed) AS proposals,
--          count(*) FILTER (WHERE snoozed_until > now()) AS snoozed FROM public.tasks;
-- Do not roll back while the engine reads them. DROP COLUMN is catalogue-only (no rewrite); it takes the same short
-- ACCESS EXCLUSIVE lock as the apply.
SET LOCAL lock_timeout = '10s';
ALTER TABLE public.tasks
  DROP CONSTRAINT IF EXISTS tasks_source_check,
  DROP CONSTRAINT IF EXISTS tasks_prepared_check,
  DROP COLUMN IF EXISTS snoozed_until,
  DROP COLUMN IF EXISTS source_kind,
  DROP COLUMN IF EXISTS source_id,
  DROP COLUMN IF EXISTS proposed,
  DROP COLUMN IF EXISTS prepared_kind,
  DROP COLUMN IF EXISTS prepared_id;
