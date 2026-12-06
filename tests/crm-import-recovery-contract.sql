\set ON_ERROR_STOP on

-- 515: an import that failed, and the links of a record deleted in Sellton. Run with
-- tests/run-crm-import-recovery-contract.sh. Everything rolls back. A disposable database only.
BEGIN;
SET LOCAL TIME ZONE 'UTC';

INSERT INTO public.organization (id, name) VALUES ('org_rec_a', 'Recovery A'), ('org_rec_b', 'Recovery B');
INSERT INTO public."user" (id) VALUES ('user_rec_a');
INSERT INTO public.user_organizations (user_id, organization_id) VALUES ('user_rec_a', 'org_rec_a');
-- a connector nobody named in a function: an outside CRM; and a file source that is none
INSERT INTO public.crm_providers (provider, display_name, is_crm) VALUES ('made_up_crm', 'Made Up', true), ('made_up_file', 'Files', false);

-- 1. Every way a job ends failed ends its import ------------------------------------------------------------------------
DO $$
DECLARE
  a TEXT := 'org_rec_a';
  conn UUID; run UUID; imp UUID; job public.crm_jobs; claimed public.crm_jobs; again public.crm_jobs;
  r public.crm_imports; way TEXT; n INTEGER; hint TEXT; base TIMESTAMPTZ := now();
BEGIN
  SELECT id INTO conn FROM public.crm_ensure_csv_connection(a);
  FOREACH way IN ARRAY ARRAY['handler', 'lock'] LOOP
    INSERT INTO public.crm_sync_runs (organization_id, connection_id, mode, objects)
    VALUES (a, conn, 'first_import', ARRAY['company']) RETURNING id INTO run;
    INSERT INTO public.crm_imports (organization_id, kind, object, status, run_id, file_path, created_by)
    VALUES (a, 'import', 'deal', 'running', run, 'f.csv', 'user_rec_a') RETURNING id INTO imp;
    SELECT * INTO job FROM public.crm_enqueue_job(a, 'csv_import', JSONB_BUILD_OBJECT('import_id', imp), 'csv_import:' || imp, base);
    UPDATE public.crm_imports SET job_id = job.id WHERE id = imp;
    IF way = 'handler' THEN
      SELECT * INTO claimed FROM public.crm_claim_jobs(base, 600, 5, ARRAY['csv_import']);
      PERFORM public.crm_finish_job(a, job.id, 'waiting', claimed.locked_until, '{"run_id": "x", "offsets": {"deal": 500}, "away_waits": 3}',
                                    'handler_error', 'a fault', base, true);
      SELECT status INTO hint FROM public.crm_imports WHERE id = imp;
      IF hint <> 'running' THEN RAISE EXCEPTION 'a job that waits again must not end its import: %', hint; END IF;
      SELECT * INTO claimed FROM public.crm_claim_jobs(base, 600, 5, ARRAY['csv_import']);
      PERFORM public.crm_finish_job(a, job.id, 'failed', claimed.locked_until, NULL, 'handler_error', 'a fault', NULL, true);
      hint := 'handler_error';
    ELSE
      -- a worker killed three times: the claim itself fails the job
      FOR n IN 1..4 LOOP
        PERFORM public.crm_claim_jobs(base + make_interval(secs => n * 700), 600, 5, ARRAY['csv_import']);
      END LOOP;
      hint := 'lock_expired';
    END IF;
    SELECT * INTO r FROM public.crm_imports WHERE id = imp;
    IF r.status <> 'failed' OR r.error_code <> hint OR r.finished_at IS NULL OR r.undo_until IS NULL
       OR (SELECT status FROM public.crm_sync_runs WHERE id = run) <> 'failed' THEN
      RAISE EXCEPTION '% must end the import failed with its code: %', way, r;
    END IF;
    IF way = 'handler' THEN
      -- started again, with what was read
      SELECT * INTO again FROM public.crm_restart_import(a, imp);
      SELECT * INTO r FROM public.crm_imports WHERE id = imp;
      IF again.id = job.id OR again.status <> 'waiting' OR again.attempts <> 0 OR again.payload <> job.payload
         OR again.result <> '{"run_id": "x", "offsets": {"deal": 500}}'::JSONB
         OR r.status <> 'waiting' OR r.job_id <> again.id OR r.error_code IS NOT NULL OR r.undo_until IS NOT NULL
         OR r.run_id <> run THEN
        RAISE EXCEPTION 'the restart: % %', again, r;
      END IF;
      BEGIN
        PERFORM public.crm_restart_import(a, imp);
        RAISE EXCEPTION 'a restart of a waiting import must be refused';
      EXCEPTION WHEN SQLSTATE '22023' THEN
        GET STACKED DIAGNOSTICS hint = PG_EXCEPTION_DETAIL;
        IF hint <> 'import_not_failed' THEN RAISE EXCEPTION 'wrong refusal %', hint; END IF;
      END;
      BEGIN
        PERFORM public.crm_restart_import('org_rec_b', imp);
        RAISE EXCEPTION 'another workspace must be refused';
      EXCEPTION WHEN SQLSTATE 'P0002' THEN NULL;
      END;
      UPDATE public.crm_jobs SET status = 'done' WHERE id = again.id;
      UPDATE public.crm_imports SET status = 'failed', counts = '{"undo": {}}' WHERE id = imp;
      BEGIN
        PERFORM public.crm_restart_import(a, imp);
        RAISE EXCEPTION 'an import that is being undone must be refused';
      EXCEPTION WHEN SQLSTATE '22023' THEN
        GET STACKED DIAGNOSTICS hint = PG_EXCEPTION_DETAIL;
        IF hint <> 'undo_started' THEN RAISE EXCEPTION 'wrong refusal %', hint; END IF;
      END;
    END IF;
  END LOOP;

  -- an export too; a job without an import, and an import that is done, are left alone
  INSERT INTO public.crm_imports (organization_id, kind, object, status, created_by)
  VALUES (a, 'export', 'deal', 'running', 'user_rec_a') RETURNING id INTO imp;
  SELECT * INTO job FROM public.crm_enqueue_job(a, 'csv_export', JSONB_BUILD_OBJECT('import_id', imp), 'x:' || imp, base);
  UPDATE public.crm_jobs SET status = 'failed', error_code = 'no_handler' WHERE id = job.id;
  SELECT * INTO r FROM public.crm_imports WHERE id = imp;
  IF r.status <> 'failed' OR r.error_code <> 'no_handler' OR r.undo_until IS NOT NULL THEN RAISE EXCEPTION 'export: %', r; END IF;
  INSERT INTO public.crm_imports (organization_id, kind, object, status, created_by)
  VALUES (a, 'import', 'deal', 'done', 'user_rec_a') RETURNING id INTO imp;
  SELECT * INTO job FROM public.crm_enqueue_job(a, 'csv_import', JSONB_BUILD_OBJECT('import_id', imp), 'y:' || imp, base);
  UPDATE public.crm_jobs SET status = 'failed', error_code = 'late' WHERE id = job.id;
  IF (SELECT status FROM public.crm_imports WHERE id = imp) <> 'done' THEN RAISE EXCEPTION 'a done import was changed'; END IF;
END;
$$;

-- 2. The deals of a page twice, and the undo of a failed import --------------------------------------------------------------
DO $$
DECLARE
  a TEXT := 'org_rec_a';
  conn UUID; run UUID; imp UUID; co UUID; gone UUID; ct UUID; first UUID; second UUID; won1 UUID; won2 UUID; n INTEGER; v JSONB;
  page JSONB;
BEGIN
  SELECT id INTO conn FROM public.crm_ensure_csv_connection(a);
  INSERT INTO public.crm_sync_runs (organization_id, connection_id, mode, objects)
  VALUES (a, conn, 'first_import', ARRAY['deal']) RETURNING id INTO run;
  INSERT INTO public.crm_imports (organization_id, kind, object, status, run_id, file_path, created_by)
  VALUES (a, 'import', 'deal', 'running', run, 'f.csv', 'user_rec_a') RETURNING id INTO imp;
  INSERT INTO public.companies (organization_id, name) VALUES (a, 'Twice GmbH') RETURNING id INTO co;
  INSERT INTO public.companies (organization_id, name) VALUES (a, 'Gone GmbH') RETURNING id INTO gone;
  INSERT INTO public.contacts (organization_id, name) VALUES (a, 'Undo Person') RETURNING id INTO ct;
  INSERT INTO public.crm_external_ids (organization_id, connection_id, object, sellton_id, remote_id, created_run_id)
  VALUES (a, conn, 'company', co, 'n:twice', run), (a, conn, 'company', gone, 'n:gone', run), (a, conn, 'person', ct, 'n:p', run);
  page := JSONB_BUILD_ARRAY(
    JSONB_BUILD_OBJECT('key', imp || ':2', 'company_id', co),
    JSONB_BUILD_OBJECT('key', imp || ':3', 'company_id', co, 'status', 'won'));
  SELECT MAX(deal_id::text) FILTER (WHERE key LIKE '%:2'), MAX(deal_id::text) FILTER (WHERE key LIKE '%:3') INTO first, won1
  FROM public.crm_import_deals(a, imp, page) WHERE created;
  SELECT MAX(deal_id::text) FILTER (WHERE key LIKE '%:2'), MAX(deal_id::text) FILTER (WHERE key LIKE '%:3') INTO second, won2
  FROM public.crm_import_deals(a, imp, page) WHERE created;
  SELECT count(*) INTO n FROM public.deals WHERE company_id = co;
  IF first IS NULL OR won1 IS NULL OR first <> second OR won1 <> won2 OR n <> 2 THEN
    RAISE EXCEPTION 'the same page twice must make its deals once: % % % % %', first, second, won1, won2, n;
  END IF;
  SELECT count(*) INTO n FROM public.crm_external_ids
  WHERE connection_id = conn AND object = 'deal' AND created_run_id = run AND sellton_id IN (first, won1);
  IF n <> 2 THEN RAISE EXCEPTION 'the deals'' links must be written with them: %', n; END IF;

  -- it fails; a person deletes one company; the rest is undone
  UPDATE public.deals SET updated_at = now() - interval '1 hour' WHERE company_id = co;
  UPDATE public.companies SET updated_at = now() - interval '1 hour' WHERE id IN (co, gone);
  UPDATE public.contacts SET updated_at = now() - interval '1 hour' WHERE id = ct;
  UPDATE public.crm_imports SET status = 'failed', finished_at = now() + interval '1 second', undo_until = now() + interval '7 days' WHERE id = imp;
  DELETE FROM public.companies WHERE id = gone;
  v := public.crm_undo_import(a, imp, 2000);
  IF v <> '{"deals": 2, "contacts": 1, "companies": 1, "kept": 0, "done": true}'::JSONB THEN
    RAISE EXCEPTION 'the undo of a failed import: %', v;
  END IF;
  IF EXISTS (SELECT 1 FROM public.crm_external_ids WHERE created_run_id = run)
     OR (SELECT status FROM public.crm_imports WHERE id = imp) <> 'undone' THEN
    RAISE EXCEPTION 'the undo must leave no link';
  END IF;
END;
$$;

-- 3. A record deleted in Sellton -----------------------------------------------------------------------------------------------
DO $$
DECLARE
  a TEXT := 'org_rec_a';
  file UUID; crm UUID; co UUID; ct UUID; stays UUID; d UUID; obj TEXT; n INTEGER; t INTEGER;
BEGIN
  INSERT INTO public.crm_connections (organization_id, provider, status, auth_type, remote_account_id)
  VALUES (a, 'made_up_file', 'active', 'none', 'f') RETURNING id INTO file;
  INSERT INTO public.crm_connections (organization_id, provider, status, auth_type, remote_account_id)
  VALUES (a, 'made_up_crm', 'active', 'api_token', 'c') RETURNING id INTO crm;
  INSERT INTO public.companies (organization_id, name) VALUES (a, 'Del GmbH') RETURNING id INTO co;
  INSERT INTO public.contacts (organization_id, name) VALUES (a, 'Del') RETURNING id INTO ct;
  INSERT INTO public.contacts (organization_id, name) VALUES (a, 'Stays') RETURNING id INTO stays;
  INSERT INTO public.deals (organization_id, company_id, name, stage, creation_source, pipeline_id)
  VALUES (a, co, 'Del deal', 'LEAD', 'manual', public.ensure_crm_default_pipeline(a)) RETURNING id INTO d;
  INSERT INTO public.crm_external_ids (organization_id, connection_id, object, sellton_id, remote_id)
  SELECT a, c.id, o.object, o.id, o.object || o.id
    FROM (VALUES ('company', co), ('person', ct), ('person', stays), ('deal', d)) AS o(object, id)
   CROSS JOIN (VALUES (file), (crm)) AS c(id);
  DELETE FROM public.deals WHERE id = d;
  DELETE FROM public.contacts WHERE id = ct;
  DELETE FROM public.companies WHERE id = co;
  SELECT count(*), count(tombstoned_at) INTO n, t FROM public.crm_external_ids WHERE connection_id = crm;
  IF n <> 4 OR t <> 3 THEN RAISE EXCEPTION 'an outside CRM''s links are tombstones: % %', n, t; END IF;
  SELECT count(*), count(tombstoned_at) INTO n, t FROM public.crm_external_ids WHERE connection_id = file;
  IF n <> 1 OR t <> 0 OR NOT EXISTS (SELECT 1 FROM public.crm_external_ids WHERE connection_id = file AND sellton_id = stays) THEN
    RAISE EXCEPTION 'a file''s links go with the record: % %', n, t;
  END IF;
END;
$$;

-- 4. The link is gone, the opt-out is not: the contact a later file makes is Do Not Contact -------------------------------------
DO $$
DECLARE
  a TEXT := 'org_rec_a';
  file UUID; ct UUID; v JSONB;
BEGIN
  SELECT id INTO file FROM public.crm_ensure_csv_connection(a);
  INSERT INTO public.contacts (organization_id, name, email) VALUES (a, 'Out', 'out@example.com') RETURNING id INTO ct;
  INSERT INTO public.crm_external_ids (organization_id, connection_id, object, sellton_id, remote_id)
  VALUES (a, file, 'person', ct, 'e:out@example.com');
  PERFORM public.crm_take_opt_outs(a, file, JSONB_BUILD_ARRAY(JSONB_BUILD_OBJECT(
    'record', 'e:out@example.com#1', 'contact_id', ct, 'emails', JSONB_BUILD_ARRAY('out@example.com'))));
  DELETE FROM public.contacts WHERE id = ct;
  v := public.crm_take_opt_outs(a, file, '[]', '{}', ARRAY['out@example.com', 'other@example.com']);
  IF EXISTS (SELECT 1 FROM public.crm_external_ids WHERE connection_id = file AND remote_id = 'e:out@example.com')
     OR v -> 'listed' <> '["out@example.com"]'::JSONB THEN
    RAISE EXCEPTION 'the opt-out must outlive the link: %', v;
  END IF;
END;
$$;

-- 5. A restart and the undo: what a person changed between the two is theirs (review N1) ----------------------------------------
DO $$
DECLARE
  a TEXT := 'org_rec_b';
  conn UUID; run UUID; imp UUID; early UUID; edited UUID; late UUID; late_edited UUID; v JSONB; t0 TIMESTAMPTZ := now() - interval '5 hours';
  hint TEXT; r public.crm_imports; n INTEGER; job public.crm_jobs;
BEGIN
  SELECT id INTO conn FROM public.crm_ensure_csv_connection(a);
  INSERT INTO public.crm_sync_runs (organization_id, connection_id, mode, objects)
  VALUES (a, conn, 'first_import', ARRAY['company']) RETURNING id INTO run;
  INSERT INTO public.crm_imports (organization_id, kind, object, status, run_id, file_path, finished_at, undo_until)
  VALUES (a, 'import', 'company', 'failed', run, 'f.csv', t0 + interval '1 hour', now() + interval '1 day') RETURNING id INTO imp;
  -- before the restart: one untouched, one a person edited after the failed end
  INSERT INTO public.companies (organization_id, name, updated_at) VALUES (a, 'Early', t0) RETURNING id INTO early;
  INSERT INTO public.companies (organization_id, name, updated_at) VALUES (a, 'Edited', t0 + interval '2 hours') RETURNING id INTO edited;
  -- after it: one untouched, one edited after the second end
  INSERT INTO public.companies (organization_id, name, updated_at) VALUES (a, 'Late', t0 + interval '3 hours 10 minutes') RETURNING id INTO late;
  INSERT INTO public.companies (organization_id, name, updated_at) VALUES (a, 'Late edited', t0 + interval '4 hours 30 minutes') RETURNING id INTO late_edited;
  UPDATE public.companies SET updated_at = t0 WHERE id = early;
  INSERT INTO public.crm_external_ids (organization_id, connection_id, object, sellton_id, remote_id, created_run_id, created_at)
  VALUES (a, conn, 'company', early, 'n:early', run, t0), (a, conn, 'company', edited, 'n:edited', run, t0),
         (a, conn, 'company', late, 'n:late', run, t0 + interval '3 hours 10 minutes'),
         (a, conn, 'company', late_edited, 'n:late edited', run, t0 + interval '3 hours 10 minutes');

  -- a job of it that is not over refuses the restart (N4)
  SELECT * INTO job FROM public.crm_enqueue_job(a, 'csv_import', JSONB_BUILD_OBJECT('import_id', imp), 'csv_import:' || imp);
  FOREACH hint IN ARRAY ARRAY['waiting', 'running'] LOOP
    UPDATE public.crm_jobs SET status = hint WHERE id = job.id;
    BEGIN
      PERFORM public.crm_restart_import(a, imp);
      RAISE EXCEPTION 'a restart beside a % job must be refused', hint;
    EXCEPTION WHEN SQLSTATE '22023' THEN
      GET STACKED DIAGNOSTICS hint = PG_EXCEPTION_DETAIL;
      IF hint <> 'job_open' THEN RAISE EXCEPTION 'wrong refusal %', hint; END IF;
    END;
  END LOOP;
  UPDATE public.crm_jobs SET status = 'failed' WHERE id = job.id;

  -- three at once (N3): a file that never came stops counting after 30 minutes
  INSERT INTO public.crm_imports (organization_id, kind, object, status, job_id, created_at)
  VALUES (a, 'import', 'deal', 'waiting', NULL, now() - interval '31 minutes'), (a, 'import', 'deal', 'running', job.id, now()),
         (a, 'import', 'deal', 'waiting', NULL, now()), (a, 'export', 'deal', 'running', job.id, now());
  INSERT INTO public.crm_imports (organization_id, kind, object, status, file_name) VALUES (a, 'import', 'deal', 'running', 'third');
  BEGIN
    PERFORM public.crm_restart_import(a, imp);
    RAISE EXCEPTION 'a fourth import must be refused';
  EXCEPTION WHEN SQLSTATE '22023' THEN
    GET STACKED DIAGNOSTICS hint = PG_EXCEPTION_DETAIL;
    IF hint <> 'import_limit' THEN RAISE EXCEPTION 'wrong refusal %', hint; END IF;
  END;
  DELETE FROM public.crm_imports WHERE organization_id = a AND file_name = 'third';
  SELECT count(*) INTO n FROM public.crm_restart_import(a, imp);
  SELECT count(*) INTO n FROM pg_locks WHERE locktype = 'advisory' AND pid = pg_backend_pid()
    AND objid = (hashtext('public.crm_imports:' || a)::bigint & 4294967295)::oid;
  IF n <> 1 THEN RAISE EXCEPTION 'the count is taken under the workspace''s lock'; END IF;

  SELECT * INTO r FROM public.crm_imports WHERE id = imp;
  IF jsonb_array_length(r.restarts) <> 1 OR (r.restarts -> 0 ->> 'ended_at')::timestamptz <> t0 + interval '1 hour' THEN
    RAISE EXCEPTION 'the first end must be kept: %', r.restarts;
  END IF;
  -- restarted at +3 h, ended at +4 h
  UPDATE public.crm_imports SET status = 'done', finished_at = t0 + interval '4 hours', undo_until = now() + interval '1 day',
         restarts = JSONB_SET(restarts, '{0,restarted_at}', TO_JSONB(t0 + interval '3 hours')) WHERE id = imp;
  v := public.crm_undo_import(a, imp, 2000);
  IF EXISTS (SELECT 1 FROM public.companies WHERE id IN (early, late)) OR NOT EXISTS (SELECT 1 FROM public.companies WHERE id = edited)
     OR NOT EXISTS (SELECT 1 FROM public.companies WHERE id = late_edited) OR (v ->> 'companies')::int <> 2 OR (v ->> 'kept')::int <> 2 THEN
    RAISE EXCEPTION 'the undo after a restart: % %', v, (SELECT array_agg(name) FROM public.companies WHERE organization_id = a);
  END IF;
END;
$$;

-- 6. No plan is kept for the links of a deleted record (N2)
DO $$
BEGIN
  IF NOT 'plan_cache_mode=force_custom_plan' = ANY (SELECT unnest(proconfig) FROM pg_proc WHERE oid = 'public.crm_tombstone_links()'::regprocedure) THEN
    RAISE EXCEPTION 'crm_tombstone_links must plan each call';
  END IF;
END;
$$;

DO $$
BEGIN
  IF has_function_privilege('authenticated', 'public.crm_restart_import(text, uuid)', 'EXECUTE')
     OR NOT has_function_privilege('service_role', 'public.crm_restart_import(text, uuid)', 'EXECUTE') THEN
    RAISE EXCEPTION 'crm_restart_import is for the service role only';
  END IF;
END;
$$;
ROLLBACK;
