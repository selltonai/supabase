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
  INSERT INTO public.crm_imports (organization_id, kind, object, status, run_id, created_by) VALUES ('org_und_a', 'import', 'deal', 'running', run, 'user_und_a') RETURNING id INTO imp;
  RETURN QUERY SELECT x.created, x.skip_reason, x.existing_deal_id FROM public.crm_import_deals('org_und_a', imp,
    jsonb_build_array(p_row || jsonb_build_object('key', imp || ':' || (p_row->>'row')))) x;
END;
$$;
CREATE FUNCTION pg_temp.is(p_ok BOOLEAN, p_what TEXT) RETURNS VOID LANGUAGE plpgsql AS $$
BEGIN IF p_ok IS NOT TRUE THEN RAISE EXCEPTION 'not so: %', p_what; END IF; END $$;

DO $$
DECLARE
  co UUID; other UUID; ann UUID; ben UUID; x RECORD; y RECORD; jan JSONB; feb JSONB; undated JSONB; d UUID; up UUID; w RECORD; n INTEGER;
BEGIN
  INSERT INTO public.companies (organization_id, name) VALUES ('org_und_a', 'Customer GmbH') RETURNING id INTO co;
  INSERT INTO public.companies (organization_id, name) VALUES ('org_und_a', 'Other GmbH') RETURNING id INTO other;
  INSERT INTO public.contacts (organization_id, name) VALUES ('org_und_a', 'Ann') RETURNING id INTO ann;
  INSERT INTO public.contacts (organization_id, name) VALUES ('org_und_a', 'Ben') RETURNING id INTO ben;
  INSERT INTO public.company_contacts (organization_id, company_id, contact_id) VALUES ('org_und_a', co, ann), ('org_und_a', co, ben);
  jan := jsonb_build_object('row', 2, 'company_id', co, 'contact_ids', jsonb_build_array(ann), 'person_named', true, 'status', 'won',
                            'name', 'Licence', 'amount', '100', 'currency', 'EUR', 'closed_at', '2026-01-15');
  feb := jan || '{"row": 3, "closed_at": "2026-02-15"}';
  undated := (jan - 'closed_at') || '{"row": 4, "status": "lost", "name": "Pilot"}';

  x := pg_temp.go(repeat('a', 64), jsonb_build_array(jan, feb, undated));
  PERFORM pg_temp.is(x.made = 3, 'two sales of one customer in two months, and a lost one without a date');
  y := pg_temp.go(repeat('a', 64), jsonb_build_array(jan, feb, undated));
  PERFORM pg_temp.is(y.made = 0 AND y.reasons = ARRAY['deal_already_there', 'deal_already_there', 'deal_already_there'], 'the same bytes: ' || y::text);
  -- another file: everything equal is the repeat, without a date it is made
  y := pg_temp.go(repeat('b', 64), jsonb_build_array(feb || '{"row": 9}', undated || '{"row": 10}', feb || '{"row": 11, "closed_at": "2026-03-15"}'));
  PERFORM pg_temp.is(y.made = 2 AND 'closed_deal_exists' = ANY (y.reasons), 'a second file: ' || y::text);
  -- the same bytes a third time, of a file whose row was a repeat itself
  y := pg_temp.go(repeat('b', 64), jsonb_build_array(feb || '{"row": 9}', undated || '{"row": 10}', feb || '{"row": 11, "closed_at": "2026-03-15"}'));
  PERFORM pg_temp.is(y.made = 0, 'the same bytes, a repeat among them: ' || y::text);

  -- anything that differs is another sale
  up := (SELECT id FROM public.create_crm_pipeline('org_und_a', 'user_und_a', 'Upsell', 'new_business', '[{"name": "Lead", "meaning": "lead", "probability": 10}]'::jsonb));
  FOR w IN SELECT * FROM jsonb_each(jsonb_build_object(
      'day', '{"closed_at": "2026-01-16"}', 'person', jsonb_build_object('contact_ids', jsonb_build_array(ben)), 'no person', '{"contact_ids": [], "person_named": false}',
      'name', '{"name": "Licence B"}', 'letters', '{"name": "LICENCE"}', 'company', jsonb_build_object('company_id', other, 'contact_ids', '[]'::jsonb, 'person_named', false),
      'lost', '{"status": "lost"}', 'pipeline', jsonb_build_object('pipeline_id', up), 'amount', '{"amount": "101"}', 'no amount', '{"amount": null}',
      'currency', '{"currency": "CHF"}', 'own id', '{"own_id": "OPP-1"}')) LOOP
    SELECT count(*) INTO n FROM pg_temp.one(jan || (CASE jsonb_typeof(w.value) WHEN 'string' THEN (w.value #>> '{}')::jsonb ELSE w.value END) || '{"row": 20}') o WHERE o.created;
    PERFORM pg_temp.is(n = 1, 'differs in its ' || w.key);
  END LOOP;
  -- and each of them is the repeat of what was just made
  SELECT count(*) INTO n FROM pg_temp.one(jan || '{"row": 21, "amount": "101"}') o WHERE o.skip_reason = 'closed_deal_exists';
  PERFORM pg_temp.is(n = 1, 'equal in everything');
  SELECT count(*) INTO n FROM pg_temp.one(jan || '{"row": 21, "amount": "100.00", "currency": "eur", "closed_at": "2026-01-15T18:00:00Z", "name": " Licence "}') o WHERE o.skip_reason = 'closed_deal_exists';
  PERFORM pg_temp.is(n = 1, 'equal, written another way');
  -- a person who could not be found says too little
  SELECT count(*) INTO n FROM pg_temp.one(jan || '{"row": 22, "contact_ids": []}') o WHERE o.created;
  PERFORM pg_temp.is(n = 1, 'a person is named and not found');
  -- no name, no date: made
  FOR n IN 1..2 LOOP
    PERFORM pg_temp.is((SELECT bool_and(created) FROM pg_temp.one(jan || '{"row": 29, "name": " "}')), 'no name');
    PERFORM pg_temp.is((SELECT bool_and(created) FROM pg_temp.one(undated || '{"row": 30}')), 'no date');
  END LOOP;

  -- a deal stands for one row of an import: two equal rows are two sales, the first time and every time, also over two calls
  y := pg_temp.go(repeat('d', 64), jsonb_build_array(jan || '{"row": 40, "name": "Twin"}', jan || '{"row": 41, "name": "Twin"}'));
  PERFORM pg_temp.is(y.made = 2, 'two equal rows: ' || y::text);
  y := pg_temp.go(repeat('e', 64), jsonb_build_array(jan || '{"row": 50, "name": "Twin"}', jan || '{"row": 51, "name": "Twin"}', jan || '{"row": 52, "name": "Twin"}'));
  PERFORM pg_temp.is(y.made = 1, 'a third one is new: ' || y::text);
  y := pg_temp.go(repeat('f', 64), jsonb_build_array(jan || '{"row": 60, "name": "Twin"}', jan || '{"row": 61, "name": "Twin"}'));
  SELECT count(*) FILTER (WHERE created) INTO n FROM public.crm_import_deals('org_und_a', y.imp, jsonb_build_array(
    jan || jsonb_build_object('row', 60, 'name', 'Twin', 'key', y.imp || ':60'), jan || jsonb_build_object('row', 62, 'name', 'Twin', 'key', y.imp || ':62'),
    jan || jsonb_build_object('row', 63, 'name', 'Twin', 'key', y.imp || ':63')));
  PERFORM pg_temp.is(y.made = 0 AND n = 1, 'three deals, four rows in two calls, one row twice: ' || y::text || ' ' || n);
  -- one of two equal deals of a file is deleted: the same bytes make that one again, and only that one
  SELECT e.sellton_id INTO d FROM public.crm_external_ids e JOIN public.crm_imports i ON e.remote_id = i.id || ':40' WHERE i.file_sha256 = repeat('d', 64);
  DELETE FROM public.deals WHERE id = d;
  y := pg_temp.go(repeat('d', 64), jsonb_build_array(jan || '{"row": 40, "name": "Twin"}', jan || '{"row": 41, "name": "Twin"}'));
  PERFORM pg_temp.is(y.made <= 1 AND 'deal_already_there' = ANY (y.reasons), 'a deleted one: ' || y::text);

  -- with no other deal like them: the deleted one is made again, the other row's deal is that row's
  y := pg_temp.go(repeat('7', 64), jsonb_build_array(jan || '{"row": 40, "name": "Pair"}', jan || '{"row": 41, "name": "Pair"}'));
  DELETE FROM public.deals WHERE id = (SELECT e.sellton_id FROM public.crm_external_ids e WHERE e.remote_id = y.imp || ':40');
  y := pg_temp.go(repeat('7', 64), jsonb_build_array(jan || '{"row": 40, "name": "Pair"}', jan || '{"row": 41, "name": "Pair"}'));
  PERFORM pg_temp.is(y.made = 1 AND (SELECT count(*) FROM public.deals WHERE organization_id = 'org_und_a' AND name = 'Pair') = 2, 'one of a pair: ' || y::text);

  -- own ids
  PERFORM pg_temp.is((SELECT bool_and(created AND existing_deal_id IS NULL) FROM pg_temp.one(jan || '{"row": 70, "name": "Own", "own_id": "A-1"}')), 'its own id');
  PERFORM pg_temp.is((SELECT bool_and(skip_reason = 'closed_deal_exists') FROM pg_temp.one(jan || '{"row": 71, "name": "Own", "own_id": "A-1"}')), 'the same id and everything');
  PERFORM pg_temp.is((SELECT bool_and(created AND existing_deal_id IS NOT NULL) FROM pg_temp.one(jan || '{"row": 72, "name": "Own", "own_id": "A-1", "amount": "5"}')), 'the same id, another amount: made, and told');
  PERFORM pg_temp.is((SELECT bool_and(created AND existing_deal_id IS NOT NULL) FROM pg_temp.one(jan || jsonb_build_object('row', 73, 'own_id', 'A-1', 'company_id', other, 'contact_ids', '[]'::jsonb, 'person_named', false, 'name', 'Else'))), 'the same id, another company');
  PERFORM pg_temp.is((SELECT bool_and(created AND existing_deal_id IS NULL) FROM pg_temp.one(jan || '{"row": 74, "name": "Own", "own_id": "A-2"}')), 'another id, the rest equal: always two, no doubt');
  PERFORM pg_temp.is((SELECT bool_and(created) FROM pg_temp.one(jan || '{"row": 75, "name": "Own"}')), 'no id beside one with an id');
  PERFORM pg_temp.is((SELECT bool_and(skip_reason = 'closed_deal_exists') FROM pg_temp.one(jan || '{"row": 76, "name": "Own"}')), 'no id, and one without');
  -- a Sellton id
  SELECT id INTO d FROM public.deals WHERE organization_id = 'org_und_a' AND name = 'Twin' LIMIT 1;
  PERFORM pg_temp.is((SELECT bool_and(skip_reason = 'deal_already_there' AND existing_deal_id = d) FROM pg_temp.one(jan || jsonb_build_object('row', 80, 'name', 'Anything', 'sellton_id', d, 'own_id', d))), 'an export comes back');
  up := gen_random_uuid();
  PERFORM pg_temp.is((SELECT bool_and(created) FROM pg_temp.one(jan || jsonb_build_object('row', 81, 'name', 'Anything', 'sellton_id', up, 'own_id', up))), 'an id that is nobody''s is an own id');
  PERFORM pg_temp.is((SELECT bool_and(skip_reason = 'closed_deal_exists') FROM pg_temp.one(jan || jsonb_build_object('row', 82, 'name', 'Anything', 'sellton_id', up, 'own_id', up))), 'like any other');
  -- one key twice in a call; an id that is no UUID fails its row only
  y := pg_temp.go(NULL, jsonb_build_array(undated || '{"row": 83, "key": "x:SAME"}', undated || '{"row": 84, "key": "x:SAME", "name": "Second"}'));
  PERFORM pg_temp.is(y.made = 1 AND 'same_key_in_file' = ANY (y.reasons), 'one key twice: ' || y::text);
  y := pg_temp.go(NULL, jsonb_build_array(undated || '{"row": 85, "sellton_id": "not-one"}', undated || '{"row": 86, "name": "Beside it"}'));
  PERFORM pg_temp.is(y.made = 1 AND 'bad_sellton_id' = ANY (y.reasons), 'a bad id: ' || y::text);
  -- told: the same day with another amount, no date; no doubt: another month
  PERFORM pg_temp.is((SELECT bool_and(created AND existing_deal_id IS NOT NULL) FROM pg_temp.one(jan || '{"row": 87, "amount": "77"}')), 'the same day, another amount');
  PERFORM pg_temp.is((SELECT bool_and(created AND existing_deal_id IS NOT NULL) FROM pg_temp.one(undated || '{"row": 88}')), 'no date');
  PERFORM pg_temp.is((SELECT bool_and(created AND existing_deal_id IS NULL) FROM pg_temp.one(jan || '{"row": 89, "closed_at": "2025-07-01"}')), 'another month');

  -- an open deal of the file was won since: the same file does not open it again
  y := pg_temp.go(repeat('1', 64), jsonb_build_array(jsonb_build_object('row', 90, 'company_id', other, 'name', 'Open one')));
  PERFORM pg_temp.is(y.made = 1, 'open');
  UPDATE public.deals SET stage = 'WON' WHERE organization_id = 'org_und_a' AND name = 'Open one';
  y := pg_temp.go(repeat('1', 64), jsonb_build_array(jsonb_build_object('row', 90, 'company_id', other, 'name', 'Open one')));
  PERFORM pg_temp.is(y.made = 0, 'the same row again: ' || y::text);
  -- a deal deleted in Sellton comes again with the file (515)
  DELETE FROM public.deals WHERE organization_id = 'org_und_a' AND name = 'Open one';
  y := pg_temp.go(repeat('1', 64), jsonb_build_array(jsonb_build_object('row', 90, 'company_id', other, 'name', 'Open one')));
  PERFORM pg_temp.is(y.made = 1, 'deleted, then the file again: ' || y::text);

  -- the same page twice in one import answers the same deals
  INSERT INTO public.crm_sync_runs (organization_id, connection_id, mode, objects)
  SELECT 'org_und_a', id, 'first_import', ARRAY['deal'] FROM public.crm_ensure_csv_connection('org_und_a') RETURNING id INTO d;
  INSERT INTO public.crm_imports (organization_id, kind, object, status, run_id, created_by) VALUES ('org_und_a', 'import', 'deal', 'running', d, 'user_und_a') RETURNING id INTO up;
  SELECT deal_id INTO x FROM public.crm_import_deals('org_und_a', up, jsonb_build_array(jan || '{"key": "k1", "name": "Again"}')) WHERE created;
  SELECT deal_id INTO y FROM public.crm_import_deals('org_und_a', up, jsonb_build_array(jan || '{"key": "k1", "name": "Again"}')) WHERE created;
  PERFORM pg_temp.is(x.deal_id IS NOT NULL AND x.deal_id = y.deal_id, 'a page whose answer was lost');
END;
$$;

-- a row somebody is in the way of is never refused for that: the page is tried again
CREATE FUNCTION public.zz_way() RETURNS trigger LANGUAGE plpgsql AS $$
BEGIN IF NEW.name LIKE 'Way %' THEN RAISE EXCEPTION 'x' USING ERRCODE = substr(NEW.name, 5); END IF; RETURN NEW; END $$;
CREATE TRIGGER zz_way BEFORE INSERT ON public.deals FOR EACH ROW EXECUTE FUNCTION public.zz_way();
DO $$
DECLARE c TEXT; co UUID; got TEXT;
BEGIN
  SELECT id INTO co FROM public.companies WHERE organization_id = 'org_und_a' AND name = 'Other GmbH';
  FOREACH c IN ARRAY ARRAY['40P01', '40001', '55P03', 'P0001'] LOOP
    got := 'answered';
    BEGIN
      PERFORM pg_temp.one(jsonb_build_object('row', 1, 'company_id', co, 'status', 'won', 'name', 'Way ' || c, 'closed_at', '2026-01-01'));
    EXCEPTION WHEN OTHERS THEN got := SQLSTATE;
    END;
    IF got <> (CASE c WHEN 'P0001' THEN 'answered' ELSE c END) THEN RAISE EXCEPTION '% gave %', c, got; END IF;
  END LOOP;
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
    WHEN 'another import''s repeat' THEN
      INSERT INTO public.crm_imports (organization_id, kind, object, status, run_id) VALUES (a, 'import', 'deal', 'done', other) RETURNING id INTO other;
      INSERT INTO public.crm_import_repeats (import_id, key, deal_id) VALUES (other, other || ':1', d);
    WHEN 'an undone import''s repeat' THEN
      INSERT INTO public.crm_imports (organization_id, kind, object, status, run_id) VALUES (a, 'import', 'deal', 'undone', other) RETURNING id INTO other;
      INSERT INTO public.crm_import_repeats (import_id, key, deal_id) VALUES (other, other || ':1', d);
    WHEN 'its own repeat' THEN INSERT INTO public.crm_import_repeats (import_id, key, deal_id) VALUES (imp, imp || ':2', d);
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
      ('another import''s repeat', '1/1/1', 3), ('an undone import''s repeat', '0/0/0', 0), ('its own repeat', '0/0/0', 0),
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
BEGIN
  IF OLD.name = 'R 3' THEN RAISE EXCEPTION 'no' USING ERRCODE = 'P0001'; END IF;
  IF OLD.name LIKE 'V %' AND EXISTS (SELECT 1 FROM public.zz_code z WHERE z.name = OLD.name) THEN
    RAISE EXCEPTION 'way' USING ERRCODE = (SELECT z.code FROM public.zz_code z WHERE z.name = OLD.name);
  END IF;
  RETURN OLD;
END $$;
CREATE TABLE public.zz_code (name text PRIMARY KEY, code text);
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
DECLARE a TEXT := 'org_und_c'; way UUID; one UUID; two UUID; three UUID; failed UUID; v JSONB; r public.crm_imports; hint TEXT; code TEXT; n INTEGER; runs UUID[]; co UUID;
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
  -- a record somebody is in the way of is left for the next call, alone or beside one that fails for good
  INSERT INTO public.zz_code VALUES ('V 1', '40P01'), ('V 2', '40001'), ('V 3', '55P03');
  way := pg_temp.people('V', 8);
  UPDATE public.crm_imports SET error_code = 'undo_P0001' WHERE id = way;
  v := public.crm_undo_import(a, way, 2000);
  SELECT * INTO r FROM public.crm_imports WHERE id = way;
  IF (v->>'done')::boolean OR r.status <> 'undoing' OR (v->>'kept')::int <> 0 THEN RAISE EXCEPTION 'in the way: % %', v, r.counts; END IF;
  DELETE FROM public.zz_code WHERE name = 'V 1';   -- the part's first fault is for good now: one by one
  UPDATE public.zz_code SET code = 'P0001' WHERE name = 'V 2'; INSERT INTO public.zz_code VALUES ('V 4', '40001');
  v := public.crm_undo_import(a, way, 2000);
  IF (v->>'done')::boolean THEN RAISE EXCEPTION 'still in the way: %', v; END IF;
  DELETE FROM public.zz_code WHERE name <> 'V 2';
  v := public.crm_undo_import(a, way, 2000);
  SELECT * INTO r FROM public.crm_imports WHERE id = way;
  IF r.status <> 'undone' OR (r.counts->'undo'->>'contacts')::int <> 7 OR (r.counts->'undo'->>'kept')::int <> 1 OR r.error_code IS NOT NULL THEN
    RAISE EXCEPTION 'out of the way: % % %', v, r.counts, r.error_code;
  END IF;
  -- not begun while another import of the workspace runs
  INSERT INTO public.crm_imports (organization_id, kind, object, status) VALUES (a, 'import', 'deal', 'running') RETURNING id INTO way;
  FOREACH hint IN ARRAY ARRAY['begin waiting', 'undo waiting', 'begin running', 'undo running'] LOOP
    INSERT INTO public.crm_jobs (organization_id, kind, status, dedupe_key, payload)
    VALUES (a, 'csv_import', split_part(hint, ' ', 2), 'way', jsonb_build_object('import_id', way));
    BEGIN
      IF hint LIKE 'begin%' THEN PERFORM public.crm_begin_undo(a, two); ELSE PERFORM public.crm_undo_import(a, two, 2000); END IF;
      RAISE EXCEPTION 'an undo beside a running import must not begin: %', hint;
    EXCEPTION WHEN SQLSTATE '55000' THEN
      GET STACKED DIAGNOSTICS code = PG_EXCEPTION_DETAIL;
      IF code <> 'import_running' THEN RAISE EXCEPTION 'wrong refusal %', code; END IF;
    END;
    UPDATE public.crm_jobs SET status = 'done' WHERE dedupe_key = 'way';
  END LOOP;
  -- an import whose job is over stands in nobody's way, whatever its row says (begun below, beside it)
  INSERT INTO public.crm_imports (organization_id, kind, object, status) VALUES (a, 'import', 'deal', 'waiting') RETURNING id INTO way;
  -- begun: under way from then on
  v := public.crm_begin_undo(a, two); PERFORM public.crm_begin_undo(a, three);
  IF v <> '{"left": 5}'::jsonb OR (SELECT count(*) FROM public.crm_imports WHERE organization_id = a AND status = 'undoing') <> 2 THEN RAISE EXCEPTION 'begun: %', v; END IF;
  -- nothing starts beside it
  FOREACH hint IN ARRAY ARRAY['insert', 'restart', 'run'] LOOP
    BEGIN
      IF hint = 'insert' THEN
        INSERT INTO public.crm_imports (organization_id, kind, object, status) VALUES (a, 'import', 'deal', 'waiting');
      ELSIF hint = 'run' THEN
        UPDATE public.crm_imports SET status = 'running' WHERE id = way;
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
DECLARE co UUID; y RECORD; z RECORD; jan JSONB; d UUID; n INTEGER;
BEGIN
  INSERT INTO public.companies (organization_id, name) VALUES ('org_und_a', 'Undone GmbH') RETURNING id INTO co;
  jan := jsonb_build_object('company_id', co, 'status', 'won', 'name', 'Going', 'amount', '5', 'closed_at', '2026-01-15');
  y := pg_temp.go(repeat('9', 64), jsonb_build_array(jan || '{"row": 1}', jan || '{"row": 2, "name": "Third"}'));
  SELECT id INTO d FROM public.deals WHERE company_id = co AND name = 'Third';
  z := pg_temp.go(repeat('8', 64), '[]'::jsonb);   -- an import that runs already
  UPDATE public.crm_imports SET status = 'undoing', finished_at = now(), undo_until = now() + interval '1 day' WHERE id = y.imp;
  UPDATE public.crm_imports SET file_sha256 = repeat('9', 64) WHERE id = z.imp;
  SELECT count(*) INTO n FROM public.crm_import_deals('org_und_a', z.imp, jsonb_build_array(
    jan || jsonb_build_object('row', 1, 'key', z.imp || ':1'), jan || jsonb_build_object('row', 7, 'key', z.imp || ':7'),
    jan || jsonb_build_object('row', 3, 'key', z.imp || ':3', 'name', 'Third', 'sellton_id', d))) WHERE created;
  PERFORM pg_temp.is(n = 3, 'made, although the going ones are still here: ' || n);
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
