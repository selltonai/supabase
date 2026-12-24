-- Reverses 551. Lossy once rows exist: inbound_events holds every received event and the dropped rows with their
-- reasons. Check first, and copy the table if it holds rows:
--   SELECT status, count(*) FROM public.inbound_events GROUP BY status;
-- Do not roll back while the engine's receivers write it (after E-R1).
-- engine_actions.dedup_key keeps its unique constraint: it is 442's (551 only adds it where it was missing). The
-- column's comment is reset to none, as 442 left it.
SET LOCAL lock_timeout = '10s';
DROP TABLE IF EXISTS public.inbound_events;
DO $$
BEGIN
  IF to_regclass('public.engine_actions') IS NOT NULL THEN
    COMMENT ON COLUMN public.engine_actions.dedup_key IS NULL;
  END IF;
END $$;
