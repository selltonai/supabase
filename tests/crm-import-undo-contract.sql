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
CREATE FUNCTION pg_temp.one(p_row JSONB) RETURNS TABLE (created BOOLEAN, skip_reason TEXT, existing_deal_id UUID) LANGUAGE plpgsql AS $$
DECLARE conn UUID; run UUID; imp UUID;
BEGIN
  SELECT id INTO conn FROM public.crm_ensure_csv_connection('org_und_a');
  INSERT INTO public.crm_sync_runs (organization_id, connection_id, mode, objects) VALUES ('org_und_a', conn, 'first_import', ARRAY['deal']) RETURNING id INTO run;
  INSERT INTO public.crm_imports (organization_id, kind, object, status, run_id) VALUES ('org_und_a', 'import', 'deal', 'running', run) RETURNING id INTO imp;
  RETURN QUERY SELECT x.created, x.skip_reason, x.existing_deal_id FROM public.crm_import_deals('org_und_a', imp,
    jsonb_build_array(p_row || jsonb_build_object('key', imp || ':' || (p_row->>'row')))) x;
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
  y := pg_temp.go(s2, jsonb_build_array(feb || '{"row": 9}', undated || '{"row": 10}', jan || '{"row": 11, "closed_at": "2026-03-15"}'));
  PERFORM pg_temp.is(y.made = 2 AND 'closed_deal_exists' = ANY (y.reasons), 'a second file: ' || y::text);
  -- what is another sale: another day, person, name, company, pipeline, amount, currency, or won and not lost
  up := (SELECT id FROM public.create_crm_pipeline('org_und_a', 'user_und_a', 'Upsell', 'new_business', '[{"name": "Lead", "meaning": "lead", "probability": 10}]'::jsonb));
  y := pg_temp.go(s3, jsonb_build_array(jan || '{"row": 20, "closed_at": "2026-01-16"}', jan || jsonb_build_object('row', 21, 'contact_ids', jsonb_build_array(ben)),
         jan || '{"row": 22, "name": "Licence B"}', jan || jsonb_build_object('row', 23, 'company_id', other, 'contact_ids', '[]'::jsonb),
         jan || '{"row": 24, "status": "lost"}', jan || jsonb_build_object('row', 25, 'pipeline_id', up),
         jan || '{"row": 26, "amount": "101"}', jan || '{"row": 27, "currency": "CHF"}', jan || '{"row": 28, "amount": null}'));
  PERFORM pg_temp.is(y.made = 9, 'nine other sales: ' || y::text);
  -- an empty name is no name: such rows are made
  y := pg_temp.go(repeat('1', 64), jsonb_build_array(jan || '{"row": 29, "name": " "}'));
  PERFORM pg_temp.is(y.made = 1, 'no name');
  y := pg_temp.go(repeat('2', 64), jsonb_build_array(jan || '{"row": 29, "name": ""}'));
  PERFORM pg_temp.is(y.made = 1, 'no name, again in another file: ' || y::text);
  -- in doubt it is made and says which one it looks like
  PERFORM pg_temp.is((SELECT bool_and(created AND existing_deal_id IS NOT NULL) FROM pg_temp.one(jan || '{"row": 31, "amount": "77"}')), 'the same day, another amount');
  PERFORM pg_temp.is((SELECT bool_and(created AND existing_deal_id IS NOT NULL) FROM pg_temp.one(undated || '{"row": 32}')), 'no date');
  PERFORM pg_temp.is((SELECT bool_and(created AND existing_deal_id IS NULL) FROM pg_temp.one(jan || '{"row": 33, "closed_at": "2025-07-01"}')), 'another month is no doubt');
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

  -- two rows of one call with one key: never one answer
  y := pg_temp.go(NULL, jsonb_build_array(undated || '{"row": 63, "key": "x:SAME"}', undated || '{"row": 64, "key": "x:SAME", "name": "Second"}'));
  PERFORM pg_temp.is(y.made = 1 AND 'same_key_in_file' = ANY (y.reasons), 'one key twice: ' || y::text);
  -- an id that is no UUID fails its row only
  y := pg_temp.go(NULL, jsonb_build_array(undated || '{"row": 65, "sellton_id": "not-one"}', undated || '{"row": 66, "name": "Beside it"}'));
  PERFORM pg_temp.is(y.made = 1 AND 'bad_sellton_id' = ANY (y.reasons), 'a bad id: ' || y::text);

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

-- 5. What an undo keeps (review 3) -----------------------------------------------------------------------------------------------
CREATE FUNCTION pg_temp.keeps(p_what TEXT) RETURNS JSONB LANGUAGE plpgsql AS $$
DECLARE a TEXT := 'org_und_b'; conn UUID; crm UUID; run UUID; other UUID; imp UUID; co UUID; ct UUID; d UUID; t0 TIMESTAMPTZ := now() - interval '1 hour'; v JSONB;
BEGIN
  SELECT id INTO conn FROM public.crm_ensure_csv_connection(a);
  SELECT id INTO crm FROM public.crm_connections WHERE organization_id = a AND provider = 'undo_crm';
  INSERT INTO public.crm_sync_runs (organization_id, connection_id, mode, objects) VALUES (a, conn, 'first_import', ARRAY['deal']) RETURNING id INTO run;
  INSERT INTO public.crm_sync_runs (organization_id, connection_id, mode, objects) VALUES (a, conn, 'first_import', ARRAY['deal']) RETURNING id INTO other;
  INSERT INTO public.crm_imports (organization_id, kind, object, status, run_id, file_path, finished_at, undo_until)
  VALUES (a, 'import', 'deal', 'done', run, 'f.csv', now() - interval '30 minutes', now() + interval '1 day') RETURNING id INTO imp;
  INSERT INTO public.companies (organization_id, name) VALUES (a, 'K ' || p_what) RETURNING id INTO co;
  INSERT INTO public.contacts (organization_id, name) VALUES (a, 'K ' || p_what) RETURNING id INTO ct;
  INSERT INTO public.company_contacts (organization_id, company_id, contact_id) VALUES (a, co, ct);
  INSERT INTO public.deals (organization_id, company_id, primary_contact_id, name, stage, creation_source, source_kind, pipeline_id)
  VALUES (a, co, ct, 'K ' || p_what, 'LEAD', 'manual', 'import', public.ensure_crm_default_pipeline(a)) RETURNING id INTO d;
  INSERT INTO public.crm_external_ids (organization_id, connection_id, object, sellton_id, remote_id, created_run_id, created_at)
  VALUES (a, conn, 'company', co, 'n:' || co, run, t0), (a, conn, 'person', ct, 'n:' || ct, run, t0), (a, conn, 'deal', d, imp || ':1', run, t0);
  CASE p_what
    WHEN 'crm link of the deal' THEN INSERT INTO public.crm_external_ids (organization_id, connection_id, object, sellton_id, remote_id) VALUES (a, crm, 'deal', d, '77-' || d);
    WHEN 'crm link of the contact' THEN INSERT INTO public.crm_external_ids (organization_id, connection_id, object, sellton_id, remote_id) VALUES (a, crm, 'person', ct, '77-' || ct);
    WHEN 'another import''s link' THEN INSERT INTO public.crm_external_ids (organization_id, connection_id, object, sellton_id, remote_id) VALUES (a, conn, 'company', co, 'd:other' || co);
    WHEN 'a second row of this file' THEN
      INSERT INTO public.crm_external_ids (organization_id, connection_id, object, sellton_id, remote_id) VALUES (a, conn, 'person', ct, 'l:second' || ct);
      INSERT INTO public.crm_sync_records (organization_id, connection_id, run_id, object, remote_id, payload, raw_hash) VALUES (a, conn, run, 'person', 'l:second' || ct, '{}', 'h');
    WHEN 'a tombstone' THEN INSERT INTO public.crm_external_ids (organization_id, connection_id, object, sellton_id, remote_id, tombstoned_at) VALUES (a, crm, 'deal', d, '78-' || d, now());
    WHEN 'a note on the deal' THEN INSERT INTO public.deal_activities (organization_id, deal_id, activity_type, actor, title) VALUES (a, d, 'note', 'user', 'n');
    WHEN 'the import''s own note' THEN INSERT INTO public.deal_activities (organization_id, deal_id, activity_type, actor, title) VALUES (a, d, 'note', 'system', 'n');
    WHEN 'a note on the contact' THEN INSERT INTO public.contact_notes (organization_id, contact_id, user_id, content) VALUES (a, ct, 'user_und_a', 'n');
    WHEN 'a note of the contact page' THEN INSERT INTO public.contact_activities (organization_id, contact_id, activity_type, user_id) VALUES (a, ct, 'note', 'user_und_a');
    WHEN 'a note on the company' THEN INSERT INTO public.company_activities (organization_id, company_id, activity_type, created_by_user_id) VALUES (a, co, 'note_added', 'user_und_a');
    WHEN 'what the system wrote' THEN
      INSERT INTO public.company_activities (organization_id, company_id, activity_type, created_by_user_id) VALUES (a, co, 'note_added', 'system');
      INSERT INTO public.contact_activities (organization_id, contact_id, activity_type, user_id) VALUES (a, ct, 'created', 'user_und_a');
    WHEN 'an open task of the company' THEN INSERT INTO public.tasks (organization_id, company_id, title, status) VALUES (a, co, 't', 'pending');
    WHEN 'a done task of the company' THEN INSERT INTO public.tasks (organization_id, company_id, title, status) VALUES (a, co, 't', 'completed');
    ELSE NULL;
  END CASE;
  PERFORM set_config('session_replication_role', 'replica', true);
  UPDATE public.deals SET updated_at = t0 WHERE id = d; UPDATE public.contacts SET updated_at = t0 WHERE id = ct; UPDATE public.companies SET updated_at = t0 WHERE id = co;
  PERFORM set_config('session_replication_role', 'origin', true);
  v := public.crm_undo_import(a, imp, 2000);
  RETURN v || jsonb_build_object('stay', (SELECT count(*) FROM public.deals WHERE id = d) || '/' || (SELECT count(*) FROM public.contacts WHERE id = ct) || '/'
                                         || (SELECT count(*) FROM public.companies WHERE id = co));
END;
$$;
DO $$
DECLARE w RECORD; v JSONB;
BEGIN
  INSERT INTO public.organization (id, name) VALUES ('org_und_b', 'Undo B');
  INSERT INTO public.crm_providers (provider, display_name, is_crm) VALUES ('undo_crm', 'Undo CRM', true);
  INSERT INTO public.crm_connections (organization_id, provider, status, auth_type, remote_account_id) VALUES ('org_und_b', 'undo_crm', 'active', 'api_token', 'c');
  FOR w IN SELECT * FROM (VALUES ('nothing', '0/0/0', 0), ('crm link of the deal', '1/1/1', 3), ('crm link of the contact', '0/1/1', 2), ('another import''s link', '0/0/1', 1),
      ('a second row of this file', '0/0/0', 0), ('a tombstone', '0/0/0', 0), ('a note on the deal', '1/1/1', 3), ('the import''s own note', '0/0/0', 0),
      ('a note on the contact', '0/1/1', 2), ('a note of the contact page', '0/1/1', 2), ('a note on the company', '0/0/1', 1), ('what the system wrote', '0/0/0', 0),
      ('an open task of the company', '0/0/1', 1), ('a done task of the company', '0/0/0', 0)) AS x(what, stay, kept) LOOP
    v := pg_temp.keeps(w.what);
    IF v->>'stay' <> w.stay OR (v->>'kept')::int <> w.kept OR NOT (v->>'done')::boolean THEN RAISE EXCEPTION '%: %', w.what, v; END IF;
  END LOOP;
END;
$$;

-- 6. An undo that cannot go on, its way out, and what starts beside it (review 8, 11, 12) --------------------------------------------------
CREATE FUNCTION public.zz_refuse() RETURNS trigger LANGUAGE plpgsql AS $$
BEGIN IF OLD.name = 'R 3' THEN RAISE EXCEPTION 'no' USING ERRCODE = 'P0001'; END IF; RETURN OLD; END $$;
CREATE TRIGGER zz_refuse BEFORE DELETE ON public.contacts FOR EACH ROW EXECUTE FUNCTION public.zz_refuse();
CREATE FUNCTION pg_temp.people(p_name TEXT, p_n INTEGER) RETURNS UUID LANGUAGE plpgsql AS $$
DECLARE a TEXT := 'org_und_c'; conn UUID; run UUID; imp UUID; t0 TIMESTAMPTZ := now() - interval '1 hour';
BEGIN
  SELECT id INTO conn FROM public.crm_ensure_csv_connection(a);
  INSERT INTO public.crm_sync_runs (organization_id, connection_id, mode, objects) VALUES (a, conn, 'first_import', ARRAY['person']) RETURNING id INTO run;
  INSERT INTO public.crm_imports (organization_id, kind, object, status, run_id, file_path, finished_at, undo_until)
  VALUES (a, 'import', 'person', 'done', run, 'f.csv', now() - interval '30 minutes', now() + interval '1 day') RETURNING id INTO imp;
  INSERT INTO public.contacts (organization_id, name) SELECT a, p_name || ' ' || g FROM generate_series(1, p_n) g;
  PERFORM set_config('session_replication_role', 'replica', true);
  UPDATE public.contacts SET updated_at = t0 WHERE organization_id = a AND name LIKE p_name || ' %';
  PERFORM set_config('session_replication_role', 'origin', true);
  INSERT INTO public.crm_external_ids (organization_id, connection_id, object, sellton_id, remote_id, created_run_id)
  SELECT a, conn, 'person', id, 'n:' || name, run FROM public.contacts WHERE organization_id = a AND name LIKE p_name || ' %';
  RETURN imp;
END;
$$;
DO $$
DECLARE a TEXT := 'org_und_c'; one UUID; two UUID; three UUID; failed UUID; v JSONB; r public.crm_imports; hint TEXT; code TEXT; n INTEGER; runs UUID[]; co UUID;
BEGIN
  INSERT INTO public.organization (id, name) VALUES (a, 'Undo C');
  one := pg_temp.people('R', 5); two := pg_temp.people('S', 5); three := pg_temp.people('T', 5);
  INSERT INTO public.crm_imports (organization_id, kind, object, status, file_path) VALUES (a, 'import', 'deal', 'failed', 'f.csv') RETURNING id INTO failed;
  -- a record whose delete fails with any error is kept and counted; the undo is through
  v := public.crm_undo_import(a, one, 2000);
  SELECT * INTO r FROM public.crm_imports WHERE id = one;
  IF r.status <> 'undone' OR (v->>'contacts')::int <> 4 OR (v->>'kept')::int <> 1 OR (r.counts->'undo'->>'errors')::int <> 1 THEN
    RAISE EXCEPTION 'a delete that fails: % %', v, r.counts;
  END IF;
  -- begun: under way from then on
  v := public.crm_begin_undo(a, two); PERFORM public.crm_begin_undo(a, three);
  IF v <> '{"left": 5}'::jsonb OR (SELECT count(*) FROM public.crm_imports WHERE organization_id = a AND status = 'undoing') <> 2 THEN RAISE EXCEPTION 'begun: %', v; END IF;
  -- nothing starts beside it
  FOREACH hint IN ARRAY ARRAY['insert', 'restart'] LOOP
    BEGIN
      IF hint = 'insert' THEN
        INSERT INTO public.crm_imports (organization_id, kind, object, status) VALUES (a, 'import', 'deal', 'waiting');
      ELSE
        PERFORM public.crm_restart_import(a, failed);
      END IF;
      RAISE EXCEPTION 'a start beside an undo must be refused: %', hint;
    EXCEPTION WHEN SQLSTATE '55000' THEN
      GET STACKED DIAGNOSTICS code = PG_EXCEPTION_DETAIL;
      IF code <> 'undo_under_way' THEN RAISE EXCEPTION 'wrong refusal %', code; END IF;
    END;
  END LOOP;
  INSERT INTO public.crm_imports (organization_id, kind, object, status) VALUES (a, 'export', 'deal', 'waiting'), ('org_und_a', 'import', 'deal', 'waiting');
  -- one import a run of the cron
  UPDATE public.crm_imports SET updated_at = now() - interval '2 minutes' WHERE id IN (two, three);
  n := public.crm_continue_undos();
  IF n <> 1 OR (SELECT count(*) FROM public.crm_imports WHERE id IN (two, three) AND status = 'undoing') <> 1 THEN
    RAISE EXCEPTION 'one import a run: %', n;
  END IF;
  -- one that fails altogether is shown, and can be ended: what is left is kept
  SELECT id INTO two FROM public.crm_imports WHERE id IN (two, three) AND status = 'undoing';
  UPDATE public.crm_imports SET finished_at = NULL, updated_at = now() - interval '2 minutes' WHERE id = two;
  n := public.crm_continue_undos();
  IF n <> 0 OR (SELECT error_code FROM public.crm_imports WHERE id = two) IS DISTINCT FROM 'undo_22023' THEN RAISE EXCEPTION 'its error is shown'; END IF;
  UPDATE public.crm_imports SET finished_at = now() - interval '30 minutes' WHERE id = two;
  v := public.crm_end_undo(a, two);
  SELECT * INTO r FROM public.crm_imports WHERE id = two;
  IF r.status <> 'undone' OR (v->>'kept')::int <> 5 OR NOT (r.counts->'undo'->>'ended_early')::boolean OR r.counts->'undo' ? 'left'
     OR EXISTS (SELECT 1 FROM public.crm_external_ids WHERE created_run_id = r.run_id) THEN RAISE EXCEPTION 'ended: % %', v, r.counts; END IF;
  BEGIN
    PERFORM public.crm_end_undo(a, one);
    RAISE EXCEPTION 'only an undo under way is ended';
  EXCEPTION WHEN SQLSTATE '22023' THEN
    GET STACKED DIAGNOSTICS code = PG_EXCEPTION_DETAIL;
    IF code <> 'not_undoing' THEN RAISE EXCEPTION 'wrong refusal %', code; END IF;
  END;
  -- now it starts
  PERFORM public.crm_restart_import(a, failed);
END;
$$;

-- 7. What an undo under way is about to take is not there ------------------------------------------------------------------------------------
DO $$
DECLARE co UUID; y RECORD; first UUID; jan JSONB; d UUID;
BEGIN
  INSERT INTO public.companies (organization_id, name) VALUES ('org_und_a', 'Undone GmbH') RETURNING id INTO co;
  jan := jsonb_build_object('company_id', co, 'status', 'won', 'name', 'Going', 'amount', '5', 'closed_at', '2026-01-15');
  y := pg_temp.go(repeat('9', 64), jsonb_build_array(jan || '{"row": 1}', jan || '{"row": 2, "name": "Going too", "key": "x:GO"}', jan || '{"row": 3, "name": "Third"}'));
  first := y.imp;
  SELECT id INTO d FROM public.deals WHERE company_id = co AND name = 'Third';
  UPDATE public.crm_imports SET status = 'undoing', finished_at = now(), undo_until = now() + interval '1 day' WHERE id = first;
  -- an import that was running already (its row is not made beside the undo)
  UPDATE public.crm_imports SET status = 'done' WHERE id = first;
  y := pg_temp.go(repeat('8', 64), '[]'::jsonb);
  UPDATE public.crm_imports SET status = 'undoing' WHERE id = first;
  UPDATE public.crm_imports SET file_sha256 = repeat('9', 64) WHERE id = y.imp;
  PERFORM pg_temp.is((SELECT count(*) FROM public.crm_import_deals('org_und_a', y.imp, jsonb_build_array(
    jan || jsonb_build_object('row', 1, 'key', y.imp || ':1'), jan || '{"row": 2, "name": "Going too", "key": "x:GO"}',
    jan || jsonb_build_object('row', 3, 'key', y.imp || ':3', 'name', 'Third', 'sellton_id', d))) WHERE created) = 3, 'made, although the going ones are still here');
  PERFORM pg_temp.is((SELECT count(*) FROM public.crm_external_ids WHERE object = 'deal' AND remote_id IN (y.imp || ':1', y.imp || ':2', y.imp || ':3')) = 3, 'with links of their own');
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
