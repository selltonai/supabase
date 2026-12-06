\set ON_ERROR_STOP on

-- 521: the company fields an import or a connector brings, their marks, the lookups of empty companies, the numbers of an
-- import and the undo beside a lookup. Run with tests/run-crm-import-company-data-contract.sh. Everything rolls back. A
-- disposable database only.
BEGIN;
SET LOCAL TIME ZONE 'UTC';

INSERT INTO public.organization (id, name) VALUES ('org_data', 'Data'), ('org_data_b', 'Other');
INSERT INTO public."user" (id) VALUES ('user_data');
INSERT INTO public.user_organizations (user_id, organization_id) VALUES ('user_data', 'org_data');

CREATE FUNCTION pg_temp.is(p_what text, p_have anyelement, p_want anyelement) RETURNS void LANGUAGE plpgsql AS $$
BEGIN
  IF p_have IS DISTINCT FROM p_want THEN RAISE EXCEPTION '%: have %, want %', p_what, p_have, p_want; END IF;
END;
$$;
CREATE FUNCTION pg_temp.co(p_name text) RETURNS public.companies LANGUAGE sql AS $$
  SELECT c FROM public.companies c WHERE c.organization_id = 'org_data' AND c.name = p_name
$$;

-- 1. A row of the write functions ----------------------------------------------------------------------------------------
DO $$
DECLARE d record;
BEGIN
  SELECT * INTO d FROM public.crm_company_details(jsonb_build_object('description', repeat('x', 3000), 'industries', '["Software", " ", "Retail"]'::jsonb,
    'employee_count', 120, 'size', '51-200', 'founded_year', 1999, 'logo', 'https://a.example.com/l.png'));
  PERFORM pg_temp.is('description cut', length(d.description), 2000);
  PERFORM pg_temp.is('industries', d.industries, ARRAY['Software', 'Retail']);
  PERFORM pg_temp.is('count', d.employee_count, 120);
  PERFORM pg_temp.is('size', d.size, '51-200'::text);
  PERFORM pg_temp.is('year', d.founded_year, 1999);
  PERFORM pg_temp.is('logo', d.logo, 'https://a.example.com/l.png'::text);
  -- what is none is NULL and fails no page
  SELECT * INTO d FROM public.crm_company_details('{"description": "  ", "industries": "Software", "employee_count": "many", "founded_year": "99", "logo": "http://a.example.com/l.png"}');
  PERFORM pg_temp.is('nothing read', d.description IS NULL AND d.industries IS NULL AND d.employee_count IS NULL AND d.size IS NULL
                                     AND d.founded_year IS NULL AND d.logo IS NULL, true);
  SELECT * INTO d FROM public.crm_company_details('{"industries": [" "], "logo": "javascript:alert(1)"}');
  PERFORM pg_temp.is('no industry', d.industries IS NULL AND d.logo IS NULL, true);
END;
$$;

-- 2. A new company: the fields, the marks, and status imported as before -------------------------------------------------
DO $$
DECLARE c public.companies; n integer;
BEGIN
  PERFORM public.crm_insert_companies('org_data', '[
    {"key": "a", "name": "Full", "website": "https://full.example.com", "location": "Berlin, Germany", "description": "Makes things.",
     "industries": ["Software", "Retail"], "employee_count": 120, "founded_year": 1999, "logo": "https://full.example.com/l.png"},
    {"key": "b", "name": "Bare", "website": "https://bare.example.com"},
    {"key": "c", "name": "Name only"}]');
  c := pg_temp.co('Full');
  PERFORM pg_temp.is('fields', (c.description, c.industries::text, c.employee_count, c.founded_year, c.location)::text,
                     ('Makes things.'::text, '{Software,Retail}'::text, 120, 1999, 'Berlin, Germany'::text)::text);
  PERFORM pg_temp.is('status', c.processing_status, 'imported'::text);
  SELECT count(*) INTO n FROM jsonb_object_keys(c.brought_fields);
  PERFORM pg_temp.is('marks', n, 5);
  PERFORM pg_temp.is('mark of the description', c.brought_fields->>'description', md5('Makes things.'));
  PERFORM pg_temp.is('mark of the industries', c.brought_fields->>'industries', md5('Software' || chr(31) || 'Retail'));
  PERFORM pg_temp.is('mark of the count', c.brought_fields->>'employee_count', md5('120'));
  PERFORM pg_temp.is('a website is no mark', (pg_temp.co('Bare')).brought_fields IS NULL, true);
  PERFORM pg_temp.is('none', (pg_temp.co('Name only')).brought_fields IS NULL, true);
  -- a taken name: the company that is there, nothing of it changed
  PERFORM public.crm_insert_companies('org_data', '[{"key": "x", "name": "Name only", "description": "no"}]');
  PERFORM pg_temp.is('taken', (pg_temp.co('Name only')).description IS NULL, true);
END;
$$;

-- 3. A company that is there ----------------------------------------------------------------------------------------------
DO $$
DECLARE c public.companies; v uuid;
BEGIN
  v := (pg_temp.co('Full')).id;
  -- what an import or a connector set follows its source
  PERFORM public.crm_update_companies('org_data', jsonb_build_array(jsonb_build_object('id', v, 'description', 'Makes more.', 'employee_count', 130)));
  c := pg_temp.co('Full');
  PERFORM pg_temp.is('follows', c.description || c.employee_count, 'Makes more.130'::text);
  PERFORM pg_temp.is('mark follows', c.brought_fields->>'description', md5('Makes more.'));
  -- a person changed it: theirs, and the mark stays the old one
  UPDATE public.companies SET description = 'Ours.' WHERE id = v;
  PERFORM public.crm_update_companies('org_data', jsonb_build_array(jsonb_build_object('id', v, 'description', 'Makes even more.', 'employee_count', 131)));
  c := pg_temp.co('Full');
  PERFORM pg_temp.is('a person''s stays', c.description || c.employee_count, 'Ours.131'::text);
  PERFORM pg_temp.is('its mark stays', c.brought_fields->>'description', md5('Makes more.'));
  -- a company nobody brought: only blanks
  INSERT INTO public.companies (organization_id, name, description, industries) VALUES ('org_data', 'There', 'Typed.', '{}') RETURNING id INTO v;
  PERFORM public.crm_update_companies('org_data', jsonb_build_array(jsonb_build_object('id', v, 'description', 'File.', 'industries', '["Steel"]'::jsonb, 'size', '2-10')));
  c := pg_temp.co('There');
  PERFORM pg_temp.is('blanks only', c.description || c.industries::text || c.size, 'Typed.{Steel}2-10'::text);
  PERFORM pg_temp.is('marks of what was written', (SELECT string_agg(k, ',' ORDER BY k) FROM jsonb_object_keys(c.brought_fields) AS k), 'industries,size'::text);
  -- the fields that were there before 521 are written as before, also over a value
  PERFORM public.crm_update_companies('org_data', jsonb_build_array(jsonb_build_object('id', v, 'website', 'https://there.example.com', 'location', 'Graz')));
  PERFORM public.crm_update_companies('org_data', jsonb_build_array(jsonb_build_object('id', v, 'location', '', 'assigned_to_user_id', 'user_data')));
  c := pg_temp.co('There');
  PERFORM pg_temp.is('as before', c.website || COALESCE(c.location, '-') || c.assigned_to_user_id, 'https://there.example.com-user_data'::text);
  PERFORM pg_temp.is('and unmarked', c.brought_fields ?| ARRAY['website', 'linkedin_url', 'location'], false);
  -- an owner alone marks nothing
  INSERT INTO public.companies (organization_id, name) VALUES ('org_data', 'Owned') RETURNING id INTO v;
  PERFORM public.crm_update_companies('org_data', jsonb_build_array(jsonb_build_object('id', v, 'assigned_to_user_id', 'user_data')));
  PERFORM pg_temp.is('no mark', (pg_temp.co('Owned')).brought_fields IS NULL, true);
  -- another workspace's company is not touched
  PERFORM pg_temp.is('other workspace', public.crm_update_companies('org_data_b', jsonb_build_array(jsonb_build_object('id', v, 'description', 'x'))),
                     '{"updated": 0}'::jsonb);
END;
$$;

-- 4. Which companies are empty, and which can be asked for -----------------------------------------------------------------
INSERT INTO public.companies (organization_id, name, website, linkedin_url, description, industries, employee_count, size, ai_ark_company_id) VALUES
  ('org_data', 'L1 site', 'https://l1.example.com', NULL, NULL, '{}', NULL, NULL, NULL),
  ('org_data', 'L2 linkedin', NULL, 'https://www.linkedin.com/company/l2', ' ', NULL, NULL, '', NULL),
  ('org_data', 'L3 site is linkedin', 'https://www.linkedin.com/company/l3', NULL, NULL, NULL, NULL, NULL, NULL),
  ('org_data', 'L4 person page', NULL, 'https://www.linkedin.com/in/l4', NULL, NULL, NULL, NULL, NULL),
  ('org_data', 'L5 name', NULL, NULL, NULL, NULL, NULL, NULL, NULL),
  ('org_data', 'L6 size', 'https://l6.example.com', NULL, NULL, NULL, NULL, '51-200', NULL),
  ('org_data', 'L7 count', 'https://l7.example.com', NULL, NULL, NULL, 5, NULL, NULL),
  ('org_data', 'L8 industry', 'https://l8.example.com', NULL, NULL, '{Steel}', NULL, NULL, NULL),
  ('org_data', 'L9 description', 'https://l9.example.com', NULL, 'Text', NULL, NULL, NULL, NULL),
  ('org_data', 'L10 asked before', 'https://l10.example.com', NULL, NULL, NULL, NULL, NULL, 'ark-1'),
  ('org_data', 'L11 same site', 'http://www.l1.example.com/about', NULL, NULL, NULL, NULL, NULL, NULL),
  ('org_data', 'L12 not in the file', 'https://l12.example.com', NULL, NULL, NULL, NULL, NULL, NULL);

CREATE TEMP TABLE ids ON COMMIT DROP AS SELECT NULL::uuid AS conn, NULL::uuid AS run, NULL::uuid AS imp, NULL::uuid AS sync_run LIMIT 0;
DO $$
DECLARE conn uuid; run uuid; imp uuid; srun uuid;
BEGIN
  SELECT id INTO conn FROM public.crm_ensure_csv_connection('org_data');
  INSERT INTO public.crm_sync_runs (organization_id, connection_id, mode, objects) VALUES ('org_data', conn, 'first_import', ARRAY['company']) RETURNING id INTO run;
  INSERT INTO public.crm_sync_runs (organization_id, connection_id, mode, objects) VALUES ('org_data', conn, 'poll', ARRAY['company']) RETURNING id INTO srun;
  INSERT INTO public.crm_imports (organization_id, kind, object, status, run_id, created_by)
  VALUES ('org_data', 'import', 'company', 'running', run, 'user_data') RETURNING id INTO imp;
  -- L1 to L11 are in the file; the odd ones were made by it. L1 is there in two rows.
  INSERT INTO public.crm_external_ids (organization_id, connection_id, object, sellton_id, remote_id, created_run_id)
  SELECT 'org_data', conn, 'company', c.id, 'n:' || c.name, CASE WHEN substring(c.name FROM 'L(\d+)')::integer % 2 = 1 THEN run END
    FROM public.companies c WHERE c.organization_id = 'org_data' AND c.name ~ '^L\d' AND c.name NOT LIKE 'L12%';
  INSERT INTO public.crm_sync_records (organization_id, connection_id, run_id, object, remote_id, payload)
  SELECT 'org_data', conn, run, 'company', e.remote_id, '{}'::jsonb FROM public.crm_external_ids e WHERE e.connection_id = conn
  UNION ALL SELECT 'org_data', conn, run, 'company', 'n:L1 site', '{}'::jsonb;
  INSERT INTO ids VALUES (conn, run, imp, srun);
END;
$$;

DO $$
DECLARE i record; v jsonb; n integer;
BEGIN
  SELECT * INTO i FROM ids;
  v := public.crm_import_company_data('org_data', i.imp);
  PERFORM pg_temp.is('before', v - ARRAY['companies'], '{"have_data": 4, "queued": 0, "waiting_for_limit": 0, "filled": 0, "cannot_be_looked_up": 4,
    "no_address": 3, "nothing_found": 1, "not_asked": 3, "lookup_failed": 0}'::jsonb);
  PERFORM pg_temp.is('companies once', v->>'companies', '11'::text);

  -- pages of four records, a page twice, and the whole again: one row per empty company with an address, one per domain
  n := 0;
  v := jsonb_build_object('next_after', 0);
  WHILE v->>'next_after' IS NOT NULL LOOP
    v := public.crm_queue_company_lookups('org_data', i.run, 'user_data', false, (v->>'next_after')::bigint, 4);
    n := n + (v->>'queued')::integer;
  END LOOP;
  PERFORM pg_temp.is('queued', n, 2);
  PERFORM pg_temp.is('again', public.crm_queue_company_lookups('org_data', i.run, 'user_data'), '{"queued": 0, "next_after": null}'::jsonb);
  PERFORM pg_temp.is('rows', (SELECT string_agg(c.name || '/' || q.kind || '/' || q.source || '/' || q.research_ticked || '/' || q.requested_by, ', ' ORDER BY c.name)
                                FROM public.company_work_queue q JOIN public.companies c ON c.id = q.company_id WHERE q.source_id = i.imp),
    (SELECT string_agg(x, ', ' ORDER BY x) FROM (SELECT (SELECT min(c.name) FROM public.company_work_queue q JOIN public.companies c ON c.id = q.company_id
       WHERE q.source_id = i.imp AND c.name <> 'L2 linkedin') || '/details/crm_import/false/user_data' AS x
       UNION ALL SELECT 'L2 linkedin/details/crm_import/false/user_data') y));
  v := public.crm_import_company_data('org_data', i.imp);
  PERFORM pg_temp.is('after', v - ARRAY['companies'], '{"have_data": 4, "queued": 2, "waiting_for_limit": 0, "filled": 0, "cannot_be_looked_up": 4,
    "no_address": 3, "nothing_found": 1, "not_asked": 1, "lookup_failed": 0}'::jsonb);
  PERFORM pg_temp.is('no status changed', (SELECT count(*) FROM public.companies WHERE organization_id = 'org_data' AND name ~ '^L\d' AND processing_status IS NOT NULL), 0::bigint);
  PERFORM pg_temp.is('the page', (SELECT count(*) FROM public.crm_import_company_page('org_data', i.imp, 'queued')), 2::bigint);
  PERFORM pg_temp.is('the page goes on', (SELECT count(*) FROM public.crm_import_company_page('org_data', i.imp, NULL,
    (SELECT max(p.company_id::text)::uuid FROM public.crm_import_company_page('org_data', i.imp, NULL, NULL, 5) p))), 6::bigint);
  PERFORM pg_temp.is('made', (SELECT count(*) FROM public.crm_import_company_page('org_data', i.imp) WHERE created), 6::bigint);

  -- the worker's end of a row
  UPDATE public.company_work_queue q SET status = 'done', finished_at = now() FROM public.companies c
   WHERE c.id = q.company_id AND c.name = 'L2 linkedin' AND q.source_id = i.imp;
  PERFORM pg_temp.is('nothing found', public.crm_import_company_data('org_data', i.imp)->>'nothing_found', '2'::text);
  UPDATE public.companies SET description = 'From the lookup.' WHERE organization_id = 'org_data' AND name = 'L2 linkedin';
  PERFORM pg_temp.is('filled', public.crm_import_company_data('org_data', i.imp)->>'filled', '1'::text);
  UPDATE public.company_work_queue SET blocked_since = now() WHERE source_id = i.imp AND status = 'waiting';
  PERFORM pg_temp.is('at the spend limit', public.crm_import_company_data('org_data', i.imp)->>'waiting_for_limit', '1'::text);
  UPDATE public.company_work_queue SET status = 'failed' WHERE source_id = i.imp AND status = 'waiting';
  PERFORM pg_temp.is('failed', (public.crm_import_company_data('org_data', i.imp)->>'lookup_failed')::integer, 1);
  PERFORM pg_temp.is('a failed one is not asked again by this import', public.crm_queue_company_lookups('org_data', i.run, 'u')->>'queued', '0'::text);
END;
$$;

-- 5. A later sync: only the companies it made -------------------------------------------------------------------------------
DO $$
DECLARE i record; v jsonb;
BEGIN
  SELECT * INTO i FROM ids;
  INSERT INTO public.crm_external_ids (organization_id, connection_id, object, sellton_id, remote_id, created_run_id)
  SELECT 'org_data', i.conn, 'company', c.id, 's:' || c.name, i.sync_run FROM public.companies c WHERE c.organization_id = 'org_data' AND c.name = 'L12 not in the file';
  INSERT INTO public.crm_sync_records (organization_id, connection_id, run_id, object, remote_id, payload)
  VALUES ('org_data', i.conn, i.sync_run, 'company', 'n:L1 site', '{}'), ('org_data', i.conn, i.sync_run, 'company', 's:L12 not in the file', '{}');
  v := public.crm_queue_company_lookups('org_data', i.sync_run, NULL, true);
  PERFORM pg_temp.is('the new one', v->>'queued', '1'::text);
  PERFORM pg_temp.is('its row', (SELECT q.source || '/' || q.requested_by FROM public.company_work_queue q WHERE q.source_id = i.sync_run), 'crm_sync/crm'::text);
  -- what a webhook of the connection made since is asked by the next poll, once, also when its lookup failed
  INSERT INTO public.companies (organization_id, name, website) VALUES ('org_data', 'L13 by webhook', 'https://l13.example.com'), ('org_data', 'L14 long ago', 'https://l14.example.com');
  INSERT INTO public.crm_sync_runs (organization_id, connection_id, mode, objects, started_at)
  VALUES ('org_data', i.conn, 'webhook', ARRAY['company'], now()), ('org_data', i.conn, 'webhook', ARRAY['company'], now() - interval '3 days');
  INSERT INTO public.crm_external_ids (organization_id, connection_id, object, sellton_id, remote_id, created_run_id)
  SELECT 'org_data', i.conn, 'company', c.id, 'w:' || c.name, (SELECT w.id FROM public.crm_sync_runs w WHERE w.connection_id = i.conn AND w.mode = 'webhook'
    ORDER BY w.started_at DESC LIMIT 1 OFFSET CASE WHEN c.name LIKE 'L13%' THEN 0 ELSE 1 END) FROM public.companies c WHERE c.organization_id = 'org_data' AND c.name ~ '^L1[34]';
  PERFORM pg_temp.is('an import asks for no webhook''s', public.crm_queue_company_lookups('org_data', i.run, NULL, false)->>'queued', '0'::text);
  PERFORM pg_temp.is('by webhook', public.crm_queue_company_lookups('org_data', i.sync_run, NULL, true)->>'queued', '1'::text);
  UPDATE public.company_work_queue q SET status = 'failed' FROM public.companies c WHERE c.id = q.company_id AND c.name = 'L13 by webhook';
  DECLARE later uuid;
  BEGIN
    INSERT INTO public.crm_sync_runs (organization_id, connection_id, mode, objects) VALUES ('org_data', i.conn, 'poll', ARRAY['company']) RETURNING id INTO later;
    PERFORM pg_temp.is('once', public.crm_queue_company_lookups('org_data', later, NULL, true)->>'queued', '0'::text);
  END;
  BEGIN
    PERFORM public.crm_queue_company_lookups('org_data_b', i.run, 'u');
    RAISE EXCEPTION 'another workspace''s run was taken';
  EXCEPTION WHEN SQLSTATE 'P0002' THEN NULL;
  END;
  BEGIN
    PERFORM public.crm_import_company_data('org_data_b', i.imp);
    RAISE EXCEPTION 'another workspace''s import was read';
  EXCEPTION WHEN SQLSTATE 'P0002' THEN NULL;
  END;
  -- a paid run is still only the tick of a list upload
  BEGIN
    INSERT INTO public.company_work_queue (organization_id, company_id, kind, research_ticked, source, source_id, requested_by)
    SELECT 'org_data', c.id, 'research', true, 'crm_import', i.imp, 'u' FROM public.companies c WHERE c.name = 'L1 site';
    RAISE EXCEPTION 'an import queued paid research';
  EXCEPTION WHEN check_violation THEN NULL;
  END;
  -- the worker of 520 takes the new rows as they are
  PERFORM pg_temp.is('claimed', (SELECT source FROM public.company_work_claim('details')), 'crm_sync'::text);
END;
$$;

-- 6. The undo beside a lookup -----------------------------------------------------------------------------------------------
CREATE FUNCTION pg_temp.touch() RETURNS trigger LANGUAGE plpgsql AS $$ BEGIN NEW.updated_at := clock_timestamp(); RETURN NEW; END; $$;
DO $$
DECLARE i record; run uuid; imp uuid; nm text; v_before timestamptz; v_after timestamptz; v jsonb;
BEGIN
  SELECT * INTO i FROM ids;
  INSERT INTO public.crm_sync_runs (organization_id, connection_id, mode, objects) VALUES ('org_data', i.conn, 'first_import', ARRAY['company']) RETURNING id INTO run;
  INSERT INTO public.crm_imports (organization_id, kind, object, status, run_id, created_by)
  VALUES ('org_data', 'import', 'company', 'running', run, 'user_data') RETURNING id INTO imp;
  FOREACH nm IN ARRAY ARRAY['U untouched', 'U lookup', 'U lookup then person', 'U person then lookup', 'U person', 'U waits'] LOOP
    INSERT INTO public.companies (organization_id, name, website, updated_at)
    VALUES ('org_data', nm, 'https://' || replace(lower(nm), ' ', '-') || '.example.com', now() - interval '1 hour');
    INSERT INTO public.crm_external_ids (organization_id, connection_id, object, sellton_id, remote_id, created_run_id, created_at)
    SELECT 'org_data', i.conn, 'company', c.id, 'n:' || nm, run, now() - interval '1 hour' FROM public.companies c WHERE c.name = nm;
    INSERT INTO public.crm_sync_records (organization_id, connection_id, run_id, object, remote_id, payload) VALUES ('org_data', i.conn, run, 'company', 'n:' || nm, '{}');
  END LOOP;
  UPDATE public.crm_imports SET status = 'done', finished_at = now() - interval '50 minutes', undo_until = now() + interval '1 day' WHERE id = imp;
  PERFORM public.crm_queue_company_lookups('org_data', run, 'user_data');
  PERFORM pg_temp.is('six lookups', (SELECT count(*) FROM public.company_work_queue WHERE source_id = imp), 6::bigint);

  CREATE TRIGGER t_touch BEFORE UPDATE ON public.companies FOR EACH ROW EXECUTE FUNCTION pg_temp.touch();
  UPDATE public.companies SET description = 'A person''s.' WHERE name IN ('U person', 'U person then lookup');
  FOREACH nm IN ARRAY ARRAY['U lookup', 'U lookup then person', 'U person then lookup'] LOOP
    SELECT updated_at INTO v_before FROM public.companies WHERE name = nm;
    UPDATE public.companies SET employee_count = 7 WHERE name = nm RETURNING updated_at INTO v_after;
    UPDATE public.company_work_queue q SET status = 'done', company_before = v_before, company_after = v_after
      FROM public.companies c WHERE c.id = q.company_id AND c.name = nm;
  END LOOP;
  UPDATE public.companies SET description = 'A person''s.' WHERE name = 'U lookup then person';

  v := public.crm_undo_import('org_data', imp, 2000);
  PERFORM pg_temp.is('undone', v - ARRAY['done'], '{"deals": 0, "contacts": 0, "companies": 3, "kept": 3}'::jsonb);
  PERFORM pg_temp.is('kept', (SELECT string_agg(name, ', ' ORDER BY name) FROM public.companies WHERE name LIKE 'U %'),
                     'U lookup then person, U person, U person then lookup'::text);
  PERFORM pg_temp.is('no lookup waits', (SELECT count(*) FROM public.company_work_queue WHERE source_id = imp AND status = 'waiting'), 0::bigint);
  PERFORM pg_temp.is('none is queued after', public.crm_queue_company_lookups('org_data', run, 'u')->>'queued', '0'::text);
END;
$$;

-- 7. What a lookup filled is no change for the outbox -------------------------------------------------------------------------
DO $$
DECLARE conn uuid; nm text; b timestamptz; a timestamptz; n integer := 0;
BEGIN
  INSERT INTO public.crm_connections (organization_id, provider, status, settings) VALUES ('org_data', 'hubspot', 'active', '{}') RETURNING id INTO conn;
  FOREACH nm IN ARRAY ARRAY['S lookup', 'S lookup then person', 'S person then lookup', 'S person', 'S none'] LOOP
    n := n + 1;
    INSERT INTO public.companies (organization_id, name, website, updated_at) VALUES ('org_data', nm, 'https://s' || n || '.example.com', now() - interval '3 hours');
    INSERT INTO public.crm_external_ids (organization_id, connection_id, object, sellton_id, remote_id, created_at, last_pulled_at)
    SELECT 'org_data', conn, 'company', c.id, 'r' || n, now() - interval '2 hours', now() - interval '2 hours' FROM public.companies c WHERE c.name = nm;
  END LOOP;
  UPDATE public.companies SET description = 'A person''s.' WHERE name IN ('S person', 'S person then lookup');
  FOREACH nm IN ARRAY ARRAY['S lookup', 'S lookup then person', 'S person then lookup'] LOOP
    SELECT updated_at INTO b FROM public.companies WHERE name = nm;
    UPDATE public.companies SET employee_count = 7 WHERE name = nm RETURNING updated_at INTO a;
    INSERT INTO public.company_work_queue (organization_id, company_id, kind, source, source_id, requested_by, status, company_before, company_after)
    SELECT 'org_data', c.id, 'details', 'crm_sync', gen_random_uuid(), 'u', 'done', b, a FROM public.companies c WHERE c.name = nm;
  END LOOP;
  UPDATE public.companies SET description = 'A person''s.' WHERE name = 'S lookup then person';
  PERFORM public.crm_outbox_sweep('org_data', conn);
  PERFORM pg_temp.is('swept', (SELECT string_agg(c.name, ', ' ORDER BY c.name) FROM public.crm_sync_outbox o JOIN public.companies c ON c.id = o.sellton_id WHERE o.connection_id = conn),
                     'S lookup then person, S person, S person then lookup'::text);
END;
$$;

-- 8. Who may call, and the issue kinds --------------------------------------------------------------------------------------
DO $$
DECLARE f text;
BEGIN
  FOREACH f IN ARRAY ARRAY['crm_queue_company_lookups(text, uuid, text, boolean, bigint, integer)', 'crm_import_company_states(text, uuid)',
    'crm_import_company_data(text, uuid)', 'crm_import_company_page(text, uuid, text, uuid, integer)', 'crm_insert_companies(text, jsonb)',
    'crm_update_companies(text, jsonb)'] LOOP
    PERFORM pg_temp.is(f, has_function_privilege('service_role', 'public.' || f, 'EXECUTE')
      AND NOT has_function_privilege('anon', 'public.' || f, 'EXECUTE') AND NOT has_function_privilege('authenticated', 'public.' || f, 'EXECUTE'), true);
  END LOOP;
  INSERT INTO public.crm_sync_issues (organization_id, connection_id, object, kind, reason)
  SELECT 'org_data', conn, 'company', k, 'x' FROM ids, unnest(ARRAY['value_kept', 'value_not_read']) AS k;
END;
$$;

ROLLBACK;
