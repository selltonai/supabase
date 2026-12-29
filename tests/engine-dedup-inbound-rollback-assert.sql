-- D1-10 (551) rollback check: after rollback/551, inbound_events is gone and nothing of 442 or 444 went with it.
-- Disposable database only.
DO $$
DECLARE n integer;
BEGIN
  IF to_regclass('public.inbound_events') IS NOT NULL THEN RAISE EXCEPTION 'rollback left public.inbound_events'; END IF;
  -- The dedup key's unique constraint is 442's: the rollback of 551 must not take it.
  SELECT count(*) INTO n FROM pg_index i
   WHERE i.indrelid = 'public.engine_actions'::regclass AND i.indisunique AND i.indnkeyatts = 1
     AND i.indkey[0] = (SELECT attnum FROM pg_attribute WHERE attrelid = 'public.engine_actions'::regclass AND attname = 'dedup_key');
  IF n <> 1 THEN RAISE EXCEPTION 'after rollback engine_actions has % unique indexes on dedup_key, expected 1 (442''s)', n; END IF;
  IF to_regprocedure('public.engine_set_updated_at()') IS NULL THEN
    RAISE EXCEPTION 'rollback took 444''s engine_set_updated_at()';
  END IF;
END $$;
\echo 'D1-10 rollback: inbound_events gone, 442 and 444 untouched'
