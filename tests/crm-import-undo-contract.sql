\set ON_ERROR_STOP on

-- 518: the undo in parts, an undo under way, and the closed deals of a file that comes again. Run with
-- tests/run-crm-import-undo-contract.sh. Everything rolls back. A disposable database only.
BEGIN;
SET LOCAL TIME ZONE 'UTC';

INSERT INTO public.organization (id, name) VALUES ('org_und_a', 'Undo A');
INSERT INTO public."user" (id) VALUES ('user_und_a');
INSERT INTO public.user_organizations (user_id, organization_id) VALUES ('user_und_a', 'org_und_a');

-- 1. The keys a delete follows that had no index (the list of nine is 518's; this fixture has some of the tables) -----------------------------------------------------
DO $$
DECLARE missing TEXT;
BEGIN
  SELECT string_agg(c.conrelid::regclass || '.' || a.attname, ', ') INTO missing
    FROM pg_constraint c JOIN pg_attribute a ON a.attrelid = c.conrelid AND a.attnum = c.conkey[1]
   WHERE c.contype = 'f' AND c.confrelid IN ('public.companies'::regclass, 'public.contacts'::regclass, 'public.deals'::regclass)
     AND (c.conrelid::regclass::text, a.attname) IN (('deals', 'close_contact_id'), ('deal_people', 'contact_id'), ('company_offers', 'company_id'),
                                                     ('crm_mailbox_messages', 'contact_id'), ('crm_mailbox_outbox', 'deal_id'))
     AND NOT EXISTS (SELECT 1 FROM pg_index i WHERE i.indrelid = c.conrelid AND i.indkey[0] = c.conkey[1]
                        AND (i.indpred IS NULL OR pg_get_expr(i.indpred, i.indrelid) = '(' || a.attname || ' IS NOT NULL)'));
  IF missing IS NOT NULL THEN RAISE EXCEPTION 'a delete reads the whole table of: %', missing; END IF;
END;
$$;

-- 2. The undo in parts ---------------------------------------------------------------------------------------------------------
DO $$
DECLARE
  a TEXT := 'org_und_a'; conn UUID; run UUID; imp UUID; r public.crm_imports; v JSONB; n INTEGER; hint TEXT; calls INTEGER := 0;
  pipe UUID; held UUID; pl UUID; t0 TIMESTAMPTZ := now() - interval '1 hour';
BEGIN
  SELECT id INTO conn FROM public.crm_ensure_csv_connection(a);
  pipe := public.ensure_crm_default_pipeline(a);
  INSERT INTO public.crm_sync_runs (organization_id, connection_id, mode, objects) VALUES (a, conn, 'first_import', ARRAY['deal']) RETURNING id INTO run;
  INSERT INTO public.crm_imports (organization_id, kind, object, status, run_id, file_path, finished_at, undo_until)
  VALUES (a, 'import', 'deal', 'done', run, 'f.csv', now() - interval '30 minutes', now() + interval '1 day') RETURNING id INTO imp;
  INSERT INTO public.companies (organization_id, name, updated_at) SELECT a, 'U ' || g, t0 FROM generate_series(1, 300) g;
  INSERT INTO public.contacts (organization_id, name, updated_at) SELECT a, 'P ' || g, t0 FROM generate_series(1, 300) g;
  INSERT INTO public.company_contacts (organization_id, company_id, contact_id)
  SELECT a, c.id, p.id FROM public.companies c JOIN public.contacts p ON p.organization_id = a AND substr(p.name, 3) = substr(c.name, 3) WHERE c.organization_id = a;
  INSERT INTO public.deals (organization_id, company_id, primary_contact_id, name, stage, creation_source, source_kind, pipeline_id)
  SELECT a, c.id, p.id, 'D ' || c.name, 'LEAD', 'manual', 'import', pipe
    FROM public.companies c JOIN public.contacts p ON p.organization_id = a AND substr(p.name, 3) = substr(c.name, 3) WHERE c.organization_id = a;
  PERFORM set_config('session_replication_role', 'replica', true);   -- the clocks are set by hand, no trigger moves them
  UPDATE public.deals SET updated_at = t0 WHERE organization_id = a;
  UPDATE public.companies SET updated_at = t0 WHERE organization_id = a;
  UPDATE public.contacts SET updated_at = t0 WHERE organization_id = a;
  INSERT INTO public.crm_external_ids (organization_id, connection_id, object, sellton_id, remote_id, created_run_id)
  SELECT a, conn, 'company', id, 'n:' || name, run FROM public.companies WHERE organization_id = a
  UNION ALL SELECT a, conn, 'person', id, 'n:' || name, run FROM public.contacts WHERE organization_id = a
  UNION ALL SELECT a, conn, 'deal', id, imp || ':' || name, run FROM public.deals WHERE organization_id = a;
  -- one deal was touched since, so it, its person and its company are kept
  UPDATE public.deals SET updated_at = now() WHERE organization_id = a AND name = 'D U 7';
  PERFORM set_config('session_replication_role', 'origin', true);
  -- one company is gone already
  DELETE FROM public.companies WHERE organization_id = a AND name = 'U 9';

  LOOP
    calls := calls + 1;
    v := public.crm_undo_import(a, imp, 250);
    SELECT * INTO r FROM public.crm_imports WHERE id = imp;
    SELECT count(*) INTO n FROM public.crm_external_ids WHERE created_run_id = run;
    IF NOT (v->>'done')::boolean AND (r.status <> 'undoing' OR r.undone_at IS NOT NULL OR (v->>'left')::int <> n OR n = 0
                                      OR (r.counts->'undo'->>'left')::int <> n) THEN
      RAISE EXCEPTION 'an undo under way: % % %', v, r.status, n;
    END IF;
    IF calls = 1 THEN
      -- under way: not started again, not read as done; ended also when the window has closed
      BEGIN
        PERFORM public.crm_restart_import(a, imp);
        RAISE EXCEPTION 'a restart of an import that is being undone must be refused';
      EXCEPTION WHEN SQLSTATE '22023' THEN
        GET STACKED DIAGNOSTICS hint = PG_EXCEPTION_DETAIL;
        IF hint <> 'import_not_failed' THEN RAISE EXCEPTION 'wrong refusal %', hint; END IF;
      END;
      UPDATE public.crm_imports SET undo_until = now() - interval '1 hour' WHERE id = imp;
    END IF;
    EXIT WHEN (v->>'done')::boolean OR calls > 20;
  END LOOP;
  IF calls <> 4 OR r.status <> 'undone' OR r.undone_at IS NULL OR r.counts->'undo' ? 'left'
     OR (r.counts->'undo'->>'deals')::int <> 298 OR (r.counts->'undo'->>'contacts')::int <> 299
     OR (r.counts->'undo'->>'companies')::int <> 298 OR (r.counts->'undo'->>'kept')::int <> 3 THEN
    RAISE EXCEPTION 'the undo in parts: % % %', calls, r.status, r.counts;
  END IF;
  SELECT count(*) INTO n FROM public.crm_external_ids WHERE organization_id = a AND connection_id = conn;
  IF n <> 3 OR EXISTS (SELECT 1 FROM public.crm_external_ids WHERE created_run_id = run) THEN RAISE EXCEPTION 'the kept links: %', n; END IF;
END;
$$;

-- 3. A person a key holds is kept, the others of its part go; an undo nobody goes on with is ended --------------------------------------
CREATE TABLE public.zz_holds (contact_id uuid REFERENCES public.contacts(id) ON DELETE RESTRICT);
DO $$
DECLARE
  a TEXT := 'org_und_a'; conn UUID; run UUID; imp UUID; v JSONB; r public.crm_imports; n INTEGER := 0; t0 TIMESTAMPTZ := now() - interval '1 hour';
BEGIN
  SELECT id INTO conn FROM public.crm_ensure_csv_connection(a);
  INSERT INTO public.crm_sync_runs (organization_id, connection_id, mode, objects) VALUES (a, conn, 'first_import', ARRAY['person']) RETURNING id INTO run;
  INSERT INTO public.crm_imports (organization_id, kind, object, status, run_id, file_path, finished_at, undo_until)
  VALUES (a, 'import', 'person', 'done', run, 'f.csv', now() - interval '30 minutes', now() + interval '1 day') RETURNING id INTO imp;
  INSERT INTO public.contacts (organization_id, name, updated_at) SELECT a, 'H ' || g, t0 FROM generate_series(1, 250) g;
  PERFORM set_config('session_replication_role', 'replica', true);   -- the clocks are set by hand, no trigger moves them
  UPDATE public.contacts SET updated_at = t0 WHERE organization_id = a AND name LIKE 'H %';
  PERFORM set_config('session_replication_role', 'origin', true);
  INSERT INTO public.crm_external_ids (organization_id, connection_id, object, sellton_id, remote_id, created_run_id)
  SELECT a, conn, 'person', id, 'n:' || name, run FROM public.contacts WHERE organization_id = a AND name LIKE 'H %';
  INSERT INTO public.zz_holds SELECT id FROM public.contacts WHERE organization_id = a AND name = 'H 5';
  v := public.crm_undo_import(a, imp, 120);
  IF (v->>'done')::boolean THEN RAISE EXCEPTION 'it must not be through: %', v; END IF;
  IF public.crm_continue_undos() <> 0 THEN RAISE EXCEPTION 'an undo somebody goes on with is left alone'; END IF;
  LOOP
    UPDATE public.crm_imports SET updated_at = now() - interval '2 minutes' WHERE id = imp;
    n := n + 1;
    EXIT WHEN public.crm_continue_undos() = 0 OR n > 10;
  END LOOP;
  SELECT * INTO r FROM public.crm_imports WHERE id = imp;
  IF r.status <> 'undone' OR (r.counts->'undo'->>'contacts')::int <> 249 OR (r.counts->'undo'->>'kept')::int <> 1
     OR (SELECT count(*) FROM public.contacts WHERE organization_id = a AND name LIKE 'H %') <> 1 THEN
    RAISE EXCEPTION 'held: % % %', n, r.status, r.counts;
  END IF;
END;
$$;

-- 4. The closed deals of a file that comes again --------------------------------------------------------------------------------------
CREATE FUNCTION pg_temp.go(p_sha TEXT, p_rows JSONB, OUT made INTEGER, OUT reasons TEXT[], OUT imp UUID) LANGUAGE plpgsql AS $$
DECLARE conn UUID; run UUID;
BEGIN
  SELECT id INTO conn FROM public.crm_ensure_csv_connection('org_und_a');
  INSERT INTO public.crm_sync_runs (organization_id, connection_id, mode, objects) VALUES ('org_und_a', conn, 'first_import', ARRAY['deal']) RETURNING id INTO run;
  INSERT INTO public.crm_imports (organization_id, kind, object, status, run_id, file_path, file_sha256, created_by)
  VALUES ('org_und_a', 'import', 'deal', 'running', run, 'f.csv', p_sha, 'user_und_a') RETURNING id INTO imp;
  SELECT count(*) FILTER (WHERE created), array_agg(skip_reason ORDER BY x.key) INTO made, reasons
    FROM public.crm_import_deals('org_und_a', imp,
      (SELECT jsonb_agg(CASE WHEN e.v ? 'key' THEN e.v ELSE e.v || jsonb_build_object('key', imp || ':' || (e.v->>'row')) END) FROM jsonb_array_elements(p_rows) AS e(v))) AS x;
END;
$$;
CREATE FUNCTION pg_temp.is(p_ok BOOLEAN, p_what TEXT) RETURNS VOID LANGUAGE plpgsql AS $$
BEGIN IF p_ok IS NOT TRUE THEN RAISE EXCEPTION 'not so: %', p_what; END IF; END $$;

DO $$
DECLARE
  co UUID; other UUID; ann UUID; ben UUID; s1 TEXT := repeat('a', 64); s2 TEXT := repeat('b', 64); s3 TEXT := repeat('c', 64);
  x RECORD; y RECORD; jan JSONB; feb JSONB; undated JSONB; d UUID; up UUID;
BEGIN
  INSERT INTO public.companies (organization_id, name) VALUES ('org_und_a', 'Customer GmbH') RETURNING id INTO co;
  INSERT INTO public.companies (organization_id, name) VALUES ('org_und_a', 'Other GmbH') RETURNING id INTO other;
  INSERT INTO public.contacts (organization_id, name) VALUES ('org_und_a', 'Ann') RETURNING id INTO ann;
  INSERT INTO public.contacts (organization_id, name) VALUES ('org_und_a', 'Ben') RETURNING id INTO ben;
  INSERT INTO public.company_contacts (organization_id, company_id, contact_id) VALUES ('org_und_a', co, ann), ('org_und_a', co, ben);
  jan := jsonb_build_object('row', 2, 'company_id', co, 'contact_ids', jsonb_build_array(ann), 'status', 'won', 'name', 'Licence', 'amount', '100', 'closed_at', '2026-01-15');
  feb := jan || '{"row": 3, "closed_at": "2026-02-15"}';
  undated := jsonb_build_object('row', 4, 'company_id', co, 'contact_ids', jsonb_build_array(ann), 'status', 'lost', 'name', 'Pilot');

  x := pg_temp.go(s1, jsonb_build_array(jan, feb, undated));
  PERFORM pg_temp.is(x.made = 3, 'two sales of one customer in two months, and a lost one without a date');
  y := pg_temp.go(s1, jsonb_build_array(jan, feb, undated));
  PERFORM pg_temp.is(y.made = 0 AND y.reasons = ARRAY['deal_already_there', 'deal_already_there', 'deal_already_there'], 'the same file: ' || y::text);

  -- another file with the same sales: the dated ones are known, the undated one cannot be told apart and is made
  y := pg_temp.go(s2, jsonb_build_array(feb || '{"row": 9, "amount": "120"}', undated || '{"row": 10}', jan || '{"row": 11, "closed_at": "2026-03-15"}'));
  PERFORM pg_temp.is(y.made = 2 AND 'closed_deal_exists' = ANY (y.reasons), 'a second file: ' || y::text);
  -- what is another sale: another day, person, name, company, pipeline, or won and not lost
  up := (SELECT id FROM public.create_crm_pipeline('org_und_a', 'user_und_a', 'Upsell', 'new_business', '[{"name": "Lead", "meaning": "lead", "probability": 10}]'::jsonb));
  y := pg_temp.go(s3, jsonb_build_array(jan || '{"row": 20, "closed_at": "2026-01-16"}', jan || jsonb_build_object('row', 21, 'contact_ids', jsonb_build_array(ben)),
         jan || '{"row": 22, "name": "Licence B"}', jan || jsonb_build_object('row', 23, 'company_id', other, 'contact_ids', '[]'::jsonb),
         jan || '{"row": 24, "status": "lost"}', jan || jsonb_build_object('row', 25, 'pipeline_id', up)));
  PERFORM pg_temp.is(y.made = 6, 'six other sales: ' || y::text);
  -- letters, spaces and the hour do not make another sale
  y := pg_temp.go(NULL, jsonb_build_array(jan || '{"row": 30, "name": "  LICENCE ", "closed_at": "2026-01-15T18:00:00Z"}'));
  PERFORM pg_temp.is(y.made = 0 AND y.reasons[1] = 'closed_deal_exists', 'the same sale written another way: ' || y::text);

  -- two equal rows in one file are two sales, once
  y := pg_temp.go(repeat('d', 64), jsonb_build_array(jan || '{"row": 40, "name": "Twin", "occurrence": 1}', jan || '{"row": 41, "name": "Twin", "occurrence": 2}'));
  PERFORM pg_temp.is(y.made = 2, 'two equal rows: ' || y::text);
  y := pg_temp.go(repeat('e', 64), jsonb_build_array(jan || '{"row": 50, "name": "Twin", "occurrence": 1}', jan || '{"row": 51, "name": "Twin", "occurrence": 2}',
                                                     jan || '{"row": 52, "name": "Twin", "occurrence": 3}'));
  PERFORM pg_temp.is(y.made = 1, 'a third one is new: ' || y::text);

  -- a row with its own id, and one that names its Sellton deal
  y := pg_temp.go(NULL, jsonb_build_array(undated || '{"row": 60, "key": "x:OPP-1"}'));
  PERFORM pg_temp.is(y.made = 1, 'its own id');
  y := pg_temp.go(NULL, jsonb_build_array(undated || '{"row": 61, "key": "x:OPP-1", "name": "renamed"}', undated || '{"row": 62, "key": "x:OPP-2"}'));
  PERFORM pg_temp.is(y.made = 1 AND 'deal_already_there' = ANY (y.reasons), 'the same id again, and another: ' || y::text);
  SELECT id INTO d FROM public.deals WHERE organization_id = 'org_und_a' AND name = 'Twin' LIMIT 1;
  y := pg_temp.go(NULL, jsonb_build_array(jan || jsonb_build_object('row', 70, 'name', 'Anything', 'sellton_id', d)));
  PERFORM pg_temp.is(y.made = 0 AND y.reasons[1] = 'deal_already_there', 'an export comes back: ' || y::text);
  y := pg_temp.go(NULL, jsonb_build_array(jan || jsonb_build_object('row', 71, 'name', 'Anything', 'sellton_id', gen_random_uuid())));
  PERFORM pg_temp.is(y.made = 1, 'an id that is nobody''s');

  -- an open deal of the file was won since: the same file does not open it again
  y := pg_temp.go(repeat('f', 64), jsonb_build_array(jsonb_build_object('row', 80, 'company_id', other, 'name', 'Open one')));
  PERFORM pg_temp.is(y.made = 1, 'open');
  UPDATE public.deals SET stage = 'WON' WHERE organization_id = 'org_und_a' AND name = 'Open one';
  y := pg_temp.go(repeat('f', 64), jsonb_build_array(jsonb_build_object('row', 80, 'company_id', other, 'name', 'Open one')));
  PERFORM pg_temp.is(y.made = 0, 'the same row again: ' || y::text);
  -- a deal deleted in Sellton comes again with the file (515)
  DELETE FROM public.deals WHERE organization_id = 'org_und_a' AND name = 'Open one';
  y := pg_temp.go(repeat('f', 64), jsonb_build_array(jsonb_build_object('row', 80, 'company_id', other, 'name', 'Open one')));
  PERFORM pg_temp.is(y.made = 1, 'deleted, then the file again: ' || y::text);

  -- the same page twice in one import answers the same deals
  INSERT INTO public.crm_sync_runs (organization_id, connection_id, mode, objects)
  SELECT 'org_und_a', id, 'first_import', ARRAY['deal'] FROM public.crm_ensure_csv_connection('org_und_a') RETURNING id INTO d;
  INSERT INTO public.crm_imports (organization_id, kind, object, status, run_id) VALUES ('org_und_a', 'import', 'deal', 'running', d) RETURNING id INTO up;
  SELECT deal_id INTO x FROM public.crm_import_deals('org_und_a', up, jsonb_build_array(jan || '{"key": "k1", "name": "Again"}')) WHERE created;
  SELECT deal_id INTO y FROM public.crm_import_deals('org_und_a', up, jsonb_build_array(jan || '{"key": "k1", "name": "Again"}')) WHERE created;
  PERFORM pg_temp.is(x.deal_id IS NOT NULL AND x.deal_id = y.deal_id, 'a page whose answer was lost');
END;
$$;

DO $$
BEGIN
  IF has_function_privilege('authenticated', 'public.crm_continue_undos()', 'EXECUTE')
     OR has_function_privilege('anon', 'public.crm_undo_import(text, uuid, integer)', 'EXECUTE')
     OR NOT has_function_privilege('service_role', 'public.crm_undo_import(text, uuid, integer)', 'EXECUTE') THEN
    RAISE EXCEPTION 'service role only';
  END IF;
END;
$$;
ROLLBACK;
