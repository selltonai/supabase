-- D1-13 (537): what the old product reads and writes on public.tasks is unchanged. Run after 537, after its rollback
-- and after 537 again, against the snapshot tests/fixtures/tasks-extended-bootstrap.sql keeps in schema d1_13.
-- Disposable database only. Every check raises on failure.
DO $$
DECLARE
  diff text;
  n integer;
BEGIN
  -- No rewrite: the table's storage is the same file (new nullable columns without a default are catalogue-only).
  IF (SELECT relfilenode FROM pg_class WHERE oid = 'public.tasks'::regclass) <> (SELECT relfilenode FROM d1_13.storage) THEN
    RAISE EXCEPTION 'public.tasks was rewritten';
  END IF;

  -- Every existing column: same position, type, default and nullability.
  SELECT string_agg(s.column_name, ', ') INTO diff
    FROM d1_13.columns s
    LEFT JOIN information_schema.columns c
      ON c.table_schema = 'public' AND c.table_name = 'tasks' AND c.column_name = s.column_name
   WHERE c.column_name IS NULL OR c.ordinal_position <> s.ordinal_position OR c.data_type <> s.data_type
      OR c.column_default IS DISTINCT FROM s.column_default OR c.is_nullable <> s.is_nullable;
  IF diff IS NOT NULL THEN RAISE EXCEPTION 'existing tasks columns changed: %', diff; END IF;
  -- New columns come after every existing one, so a positional reader of the old columns reads the same.
  SELECT count(*) INTO n FROM information_schema.columns c
   WHERE c.table_schema = 'public' AND c.table_name = 'tasks'
     AND c.column_name NOT IN (SELECT column_name FROM d1_13.columns)
     AND c.ordinal_position <= (SELECT max(ordinal_position) FROM d1_13.columns);
  IF n <> 0 THEN RAISE EXCEPTION '% new tasks columns sit between the existing ones', n; END IF;

  -- Every existing constraint: same definition, same validation; the only new ones are 537's two checks.
  SELECT string_agg(s.conname, ', ') INTO diff
    FROM d1_13.constraints s
    LEFT JOIN pg_constraint c ON c.conrelid = 'public.tasks'::regclass AND c.conname = s.conname
   WHERE c.oid IS NULL OR pg_get_constraintdef(c.oid) <> s.def OR c.convalidated <> s.convalidated;
  IF diff IS NOT NULL THEN RAISE EXCEPTION 'existing tasks constraints changed: %', diff; END IF;
  SELECT string_agg(conname, ', ') INTO diff FROM pg_constraint
   WHERE conrelid = 'public.tasks'::regclass AND conname NOT IN (SELECT conname FROM d1_13.constraints)
     AND conname NOT IN ('tasks_source_check', 'tasks_prepared_check');
  IF diff IS NOT NULL THEN RAISE EXCEPTION 'unexpected new tasks constraints: %', diff; END IF;

  -- Triggers, indexes and grants: exactly as before (537 adds none, so no write and no lock it brings later).
  SELECT count(*) INTO n FROM (
    (SELECT tgname::text, pg_get_triggerdef(oid), tgenabled FROM pg_trigger WHERE tgrelid = 'public.tasks'::regclass AND NOT tgisinternal
     EXCEPT SELECT tgname, def, tgenabled FROM d1_13.triggers)
    UNION ALL
    (SELECT tgname, def, tgenabled FROM d1_13.triggers
     EXCEPT SELECT tgname::text, pg_get_triggerdef(oid), tgenabled FROM pg_trigger WHERE tgrelid = 'public.tasks'::regclass AND NOT tgisinternal)
  ) d;
  IF n <> 0 THEN RAISE EXCEPTION 'tasks triggers changed (% differences)', n; END IF;
  SELECT count(*) INTO n FROM (
    (SELECT indexname::text, indexdef FROM pg_indexes WHERE schemaname = 'public' AND tablename = 'tasks'
     EXCEPT SELECT indexname, indexdef FROM d1_13.indexes)
    UNION ALL
    (SELECT indexname, indexdef FROM d1_13.indexes
     EXCEPT SELECT indexname::text, indexdef FROM pg_indexes WHERE schemaname = 'public' AND tablename = 'tasks')
  ) d;
  IF n <> 0 THEN RAISE EXCEPTION 'tasks indexes changed (% differences)', n; END IF;
  SELECT count(*) INTO n FROM (
    (SELECT grantee::text, privilege_type::text FROM information_schema.role_table_grants WHERE table_schema = 'public' AND table_name = 'tasks'
     EXCEPT SELECT grantee, privilege_type FROM d1_13.grants)
    UNION ALL
    (SELECT grantee, privilege_type FROM d1_13.grants
     EXCEPT SELECT grantee::text, privilege_type::text FROM information_schema.role_table_grants WHERE table_schema = 'public' AND table_name = 'tasks')
  ) d;
  IF n <> 0 THEN RAISE EXCEPTION 'tasks grants changed (% differences)', n; END IF;

  -- The old rows: every existing column's value as it was.
  SELECT count(*) INTO n FROM d1_13.rows r
   WHERE NOT EXISTS (
     SELECT 1 FROM public.tasks t
      WHERE t.id = r.id
        AND (SELECT jsonb_object_agg(k, v) FROM jsonb_each(to_jsonb(t)) AS e(k, v) WHERE k IN (SELECT column_name FROM d1_13.columns))
            = to_jsonb(r));
  IF n <> 0 THEN RAISE EXCEPTION '% old tasks rows changed', n; END IF;
END $$;
\echo 'D1-13: the old tasks columns, constraints, triggers, indexes, grants and rows are unchanged'
