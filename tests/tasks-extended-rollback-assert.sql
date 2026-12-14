-- D1-13 (552) rollback check: after rollback/552 the six columns and the two checks are gone. Disposable database only.
DO $$
DECLARE n integer;
BEGIN
  SELECT count(*) INTO n FROM information_schema.columns
   WHERE table_schema = 'public' AND table_name = 'tasks'
     AND column_name IN ('snoozed_until', 'source_kind', 'source_id', 'proposed', 'prepared_kind', 'prepared_id');
  IF n <> 0 THEN RAISE EXCEPTION 'rollback left % of 552''s tasks columns', n; END IF;
  SELECT count(*) INTO n FROM pg_constraint
   WHERE conrelid = 'public.tasks'::regclass AND conname IN ('tasks_source_check', 'tasks_prepared_check');
  IF n <> 0 THEN RAISE EXCEPTION 'rollback left % of 552''s tasks checks', n; END IF;
  SELECT count(*) INTO n FROM information_schema.columns WHERE table_schema = 'public' AND table_name = 'tasks';
  IF n <> (SELECT count(*) FROM d1_13.columns) THEN RAISE EXCEPTION 'after rollback tasks has % columns, expected %', n, (SELECT count(*) FROM d1_13.columns); END IF;
END $$;
\echo 'D1-13 rollback: the six columns and two checks are gone'
