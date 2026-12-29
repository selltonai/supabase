-- D1-13 (552) contract: tasks extended for the engine (E-T1). Runs after tests/fixtures/tasks-extended-bootstrap.sql
-- and 552 (applied, rolled back, applied twice), and after tests/tasks-extended-unchanged-assert.sql.
-- Disposable database only. Every check raises on failure; the rows it writes are rolled back at the end.
BEGIN;

-- 1. Shape: six new columns, every one nullable and without a default; two checks, NOT VALID; comments --------------
DO $$
DECLARE missing text; n integer;
BEGIN
  SELECT string_agg(want.col || ' ' || want.typ, ', ') INTO missing
  FROM (VALUES ('snoozed_until', 'timestamp with time zone'), ('source_kind', 'text'), ('source_id', 'text'),
               ('proposed', 'boolean'), ('prepared_kind', 'text'), ('prepared_id', 'text')) AS want(col, typ)
  WHERE NOT EXISTS (SELECT 1 FROM information_schema.columns c
                     WHERE c.table_schema = 'public' AND c.table_name = 'tasks' AND c.column_name = want.col
                       AND c.data_type = want.typ AND c.is_nullable = 'YES' AND c.column_default IS NULL);
  IF missing IS NOT NULL THEN RAISE EXCEPTION 'tasks columns missing, of another type, NOT NULL or with a default: %', missing; END IF;
  SELECT count(*) INTO n FROM information_schema.columns
   WHERE table_schema = 'public' AND table_name = 'tasks' AND column_name NOT IN (SELECT column_name FROM d1_13.columns);
  IF n <> 6 THEN RAISE EXCEPTION 'tasks has % new columns, expected 6', n; END IF;

  -- The card's due, priority and owner are the columns the old product already has: none is duplicated.
  SELECT count(*) INTO n FROM information_schema.columns
   WHERE table_schema = 'public' AND table_name = 'tasks'
     AND column_name IN ('due_at', 'owner_user_id', 'owner_id', 'priority_score', 'snoozed_at', 'snooze_until');
  IF n <> 0 THEN RAISE EXCEPTION 'a duplicate of due_date, assigned_to_user_id or priority was added'; END IF;

  SELECT count(*) INTO n FROM pg_constraint
   WHERE conrelid = 'public.tasks'::regclass AND conname IN ('tasks_source_check', 'tasks_prepared_check')
     AND contype = 'c' AND NOT convalidated;
  IF n <> 2 THEN RAISE EXCEPTION 'tasks_source_check and tasks_prepared_check: % found as NOT VALID checks, expected 2', n; END IF;

  SELECT string_agg(a.attname, ', ') INTO missing FROM pg_attribute a
   WHERE a.attrelid = 'public.tasks'::regclass
     AND a.attname IN ('snoozed_until', 'source_kind', 'source_id', 'proposed', 'prepared_kind', 'prepared_id')
     AND col_description(a.attrelid, a.attnum) IS NULL;
  IF missing IS NOT NULL THEN RAISE EXCEPTION 'tasks columns without a comment: %', missing; END IF;
END $$;

-- 2. The old product's writes, as they are today: work, and leave the new columns empty --------------------------
DO $$
DECLARE t public.tasks;
BEGIN
  INSERT INTO public.tasks (organization_id, created_by_user_id, title, task_type, campaign_id, contact_id, subject, body)
  VALUES ('org_a', 'rep', 'Review email draft', 'review_draft', '11111111-1111-1111-1111-111111111111',
          'aaaaaaaa-0000-0000-0000-000000000001', 'Hi', 'Body')
  RETURNING * INTO t;
  IF t.snoozed_until IS NOT NULL OR t.source_kind IS NOT NULL OR t.source_id IS NOT NULL OR t.proposed IS NOT NULL
     OR t.prepared_kind IS NOT NULL OR t.prepared_id IS NOT NULL THEN
    RAISE EXCEPTION 'an old-product insert got values in the new columns: %', row_to_json(t);
  END IF;
  IF t.assigned_to_user_id <> 'rep' OR t.priority_rank <> 3 THEN
    RAISE EXCEPTION 'the old triggers no longer run on insert: %', row_to_json(t);
  END IF;
  -- The web's update of an old row (status, completion) is untouched by the new checks.
  UPDATE public.tasks SET status = 'completed', completed_at = now(), completed_by_user_id = 'rep' WHERE id = t.id;
  -- The CRM call snooze (376) still writes due_date and metadata only.
  UPDATE public.tasks SET due_date = now() + interval '1 day',
         metadata = metadata || jsonb_build_object('snoozed_at', now()) WHERE title = 'Meet Ana';
END $$;

-- 3. The engine's task (E-T1): due, snooze, source, priority, owner, proposed, prepared ---------------------------
DO $$
DECLARE t public.tasks; v_id uuid; n integer;
BEGIN
  INSERT INTO public.tasks (organization_id, created_by_user_id, assigned_to_user_id, title, task_type, contact_id,
                            due_date, priority, source_kind, source_id, prepared_kind, prepared_id)
  VALUES ('org_a', NULL, 'owner', 'Answer Ana', 'review_reply', 'aaaaaaaa-0000-0000-0000-000000000001',
          now() + interval '2 hours', 'high', 'inbound_event', 'f0000000-0000-0000-0000-000000000001', 'draft', 'draft_42')
  RETURNING * INTO t;
  v_id := t.id;
  IF t.priority_rank <> 2 OR t.assigned_to_user_id <> 'owner' OR t.proposed IS NOT NULL THEN
    RAISE EXCEPTION 'the engine''s task did not keep its priority, owner or proposed: %', row_to_json(t);
  END IF;

  -- A proposal (a hygiene fix in one tap), then accepted.
  INSERT INTO public.tasks (organization_id, title, proposed, source_kind, source_id, prepared_kind, prepared_id)
  VALUES ('org_a', 'Merge the two Ana records', true, 'contact', 'aaaaaaaa-0000-0000-0000-000000000001', 'brief', 'merge_1')
  RETURNING * INTO t;
  UPDATE public.tasks SET proposed = false WHERE id = t.id;

  -- Snoozed: hidden from Next until then; due stays as it was.
  UPDATE public.tasks SET snoozed_until = now() + interval '1 day' WHERE id = v_id;
  SELECT count(*) INTO n FROM public.tasks
   WHERE organization_id = 'org_a' AND status IN ('pending', 'in_progress')
     AND (snoozed_until IS NULL OR snoozed_until <= now()) AND proposed IS NOT TRUE AND assigned_to_user_id = 'owner'
     AND source_kind IS NOT NULL;
  IF n <> 0 THEN RAISE EXCEPTION 'a snoozed task was still on the owner''s Next (% rows)', n; END IF;

  -- Self-closing: the source satisfied, its open tasks found by the source and closed.
  UPDATE public.tasks SET status = 'completed', completed_at = now()
   WHERE organization_id = 'org_a' AND source_kind = 'inbound_event' AND source_id = 'f0000000-0000-0000-0000-000000000001'
     AND status IN ('pending', 'in_progress');
  GET DIAGNOSTICS n = ROW_COUNT;
  IF n <> 1 THEN RAISE EXCEPTION 'self-closing by source closed % tasks, expected 1', n; END IF;
END $$;

-- 4. The checks: a source and a prepared thing are a pair, the kind a short key ---------------------------------
DO $$
DECLARE bad text[];
BEGIN
  FOREACH bad SLICE 1 IN ARRAY ARRAY[
    ARRAY['inbound_event', NULL, NULL, NULL],          -- a source kind without its id
    ARRAY[NULL, 'f0000000', NULL, NULL],               -- a source id without its kind
    ARRAY['inbound_event', '', NULL, NULL],            -- an empty source id
    ARRAY['Inbound Event', 'f0000000', NULL, NULL],    -- a kind that is not a short key
    ARRAY[NULL, NULL, 'draft', NULL],                  -- a prepared kind without its id
    ARRAY[NULL, NULL, NULL, 'draft_42'],               -- a prepared id without its kind
    ARRAY[NULL, NULL, 'draft', ''],                    -- an empty prepared id
    ARRAY[NULL, NULL, 'draft!', 'draft_42']            -- a prepared kind that is not a short key
  ] LOOP
    BEGIN
      INSERT INTO public.tasks (organization_id, title, source_kind, source_id, prepared_kind, prepared_id)
      VALUES ('org_a', 'bad', bad[1], bad[2], bad[3], bad[4]);
      RAISE EXCEPTION 'accepted source (%, %) prepared (%, %)', bad[1], bad[2], bad[3], bad[4];
    EXCEPTION WHEN check_violation THEN NULL;
    END;
  END LOOP;
  -- A prepared kind the door does not know yet is allowed (the contract renders it as "open").
  INSERT INTO public.tasks (organization_id, title, prepared_kind, prepared_id) VALUES ('org_a', 'ok', 'call_script', 'cs_1');
END $$;

ROLLBACK;
\echo 'D1-13 tasks extended contract: all checks passed'
