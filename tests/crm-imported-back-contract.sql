\set ON_ERROR_STOP on

-- 517: companies of an import marked 'failed' for having no play, back to 'imported'. Run with
-- tests/run-crm-imported-back-contract.sh. Everything rolls back. A disposable database only.
BEGIN;

INSERT INTO public.organization (id, name) VALUES ('org_back_a', 'Back A'), ('org_back_b', 'Back B');

DO $$
DECLARE
  a TEXT := 'org_back_a';
  conn UUID; run UUID; co UUID; r RECORD; n INTEGER; after BIGINT; total INTEGER := 0; calls INTEGER := 0; was INTEGER;
BEGIN
  SELECT id INTO conn FROM public.crm_ensure_csv_connection(a);
  INSERT INTO public.crm_sync_runs (organization_id, connection_id, mode, objects)
  VALUES (a, conn, 'first_import', ARRAY['company']) RETURNING id INTO run;

  -- made as an import makes them, then marked as the cron marked them
  FOR r IN SELECT * FROM public.crm_insert_companies(a, (
      SELECT JSONB_AGG(JSONB_BUILD_OBJECT('key', k, 'name', k)) FROM UNNEST(ARRAY[
        'plain 1', 'plain 2', 'plain 3', 'in a play', 'other reason', 'had an error', 'had attempts', 'waits', 'researched',
        'logged', 'searched', 'blocked', 'own score', 'no score', 'not made by a run', 'no link', 'approved', 'still imported',
        'scheduled', 'two links']) k)) LOOP
    IF r.key <> 'no link' THEN
      INSERT INTO public.crm_external_ids (organization_id, connection_id, object, sellton_id, remote_id, created_run_id)
      VALUES (a, conn, 'company', r.id, r.key, CASE WHEN r.key = 'not made by a run' THEN NULL ELSE run END);
    END IF;
    UPDATE public.companies SET processing_status = 'failed', failure_reason = 'orphaned_no_campaign_link' WHERE id = r.id;
    UPDATE public.companies SET
      failure_reason = CASE r.key WHEN 'other reason' THEN 'no_company_url' WHEN 'still imported' THEN NULL ELSE failure_reason END,
      processing_status = CASE r.key WHEN 'approved' THEN 'approved' WHEN 'still imported' THEN 'imported'
                                     WHEN 'scheduled' THEN 'scheduled' ELSE processing_status END,
      processing_error = CASE WHEN r.key = 'had an error' THEN 'x' END,
      retry_attempts = CASE WHEN r.key = 'had attempts' THEN 1 ELSE 0 END,
      next_retry_at = CASE WHEN r.key = 'waits' THEN now() END,
      deep_research = CASE WHEN r.key = 'researched' THEN '{}'::JSONB END,
      processing_log = CASE WHEN r.key = 'logged' THEN '{}'::JSONB END,
      contact_extraction_status = CASE WHEN r.key = 'searched' THEN 'extraction_complete' ELSE 'extraction_not_started' END,
      blocked_by_icp = (r.key = 'blocked'),
      icp_score = CASE r.key WHEN 'own score' THEN '{"total_score": 55}'::JSONB WHEN 'no score' THEN NULL ELSE icp_score END
     WHERE id = r.id;
    IF r.key = 'in a play' THEN
      INSERT INTO public.campaign_companies (campaign_id, company_id, organization_id) VALUES (gen_random_uuid(), r.id, a);
    ELSIF r.key = 'two links' THEN
      INSERT INTO public.crm_external_ids (organization_id, connection_id, object, sellton_id, remote_id, created_run_id)
      VALUES (a, conn, 'company', r.id, 'two links again', run);
    END IF;
  END LOOP;
  -- a person's link with the id of no company, and a link that names another workspace
  SELECT id INTO co FROM public.companies WHERE organization_id = a AND name = 'plain 3';
  UPDATE public.crm_external_ids SET organization_id = 'org_back_b' WHERE sellton_id = co;
  INSERT INTO public.crm_external_ids (organization_id, connection_id, object, sellton_id, remote_id, created_run_id)
  SELECT a, conn, 'person', co, 'p', run;

  -- small batches: goes on from next_after, ends with NULL
  after := 0;
  LOOP
    calls := calls + 1;
    SELECT b.next_after, b.restored INTO after, n FROM public.crm_restore_imported_companies(after, 4) b;
    total := total + n;
    EXIT WHEN after IS NULL;
    IF calls > 30 THEN RAISE EXCEPTION 'the batches do not end'; END IF;
  END LOOP;
  IF total <> 3 OR calls < 4 THEN RAISE EXCEPTION 'restored % in % calls, 3 expected', total, calls; END IF;
  SELECT count(*) INTO n FROM public.companies
   WHERE organization_id = a AND name IN ('plain 1', 'plain 2', 'two links') AND processing_status = 'imported' AND failure_reason IS NULL;
  IF n <> 3 THEN RAISE EXCEPTION 'wrong companies restored'; END IF;
  SELECT count(*) INTO n FROM public.companies
   WHERE organization_id = a AND processing_status = 'failed' AND name IN ('plain 3', 'in a play', 'other reason', 'had an error',
     'had attempts', 'waits', 'researched', 'logged', 'searched', 'blocked', 'own score', 'no score', 'not made by a run', 'no link');
  IF n <> 14 THEN RAISE EXCEPTION 'a company that must stay failed did not: %', n; END IF;
  SELECT count(*) INTO n FROM public.companies
   WHERE organization_id = a AND (name, processing_status) IN (('approved', 'approved'), ('scheduled', 'scheduled'), ('still imported', 'imported'));
  IF n <> 3 THEN RAISE EXCEPTION 'another status changed'; END IF;

  -- twice changes nothing; limits are clamped, never an endless call
  SELECT b.next_after, b.restored INTO after, n FROM public.crm_restore_imported_companies() b;
  IF after IS NOT NULL OR n <> 0 THEN RAISE EXCEPTION 'the second run changed % rows', n; END IF;
  SELECT b.next_after, b.restored INTO after, n FROM public.crm_restore_imported_companies(NULL, 0) b;
  IF after IS NULL OR n <> 0 THEN RAISE EXCEPTION 'a limit of 0 must read one link'; END IF;

  IF has_function_privilege('anon', 'public.crm_restore_imported_companies(bigint, integer)', 'EXECUTE')
     OR has_function_privilege('authenticated', 'public.crm_restore_imported_companies(bigint, integer)', 'EXECUTE')
     OR NOT has_function_privilege('service_role', 'public.crm_restore_imported_companies(bigint, integer)', 'EXECUTE') THEN
    RAISE EXCEPTION 'grants';
  END IF;
END;
$$;

-- 20,000 marked companies among 20,000 that are not, through the body the migration runs
DO $$
DECLARE
  a TEXT := 'org_back_b'; conn UUID; run UUID; after BIGINT := 0; n INTEGER; total INTEGER := 0; t0 TIMESTAMPTZ := clock_timestamp();
BEGIN
  SELECT id INTO conn FROM public.crm_ensure_csv_connection(a);
  INSERT INTO public.crm_sync_runs (organization_id, connection_id, mode, objects)
  VALUES (a, conn, 'first_import', ARRAY['company']) RETURNING id INTO run;
  WITH c AS (
    INSERT INTO public.companies (organization_id, name, processing_status, failure_reason, icp_score)
    SELECT a, 'co ' || g, CASE WHEN g % 2 = 0 THEN 'failed' ELSE 'imported' END,
           CASE WHEN g % 2 = 0 THEN 'orphaned_no_campaign_link' END, '{"source": "crm_import"}'
      FROM generate_series(1, 40000) g
    RETURNING id, name)
  INSERT INTO public.crm_external_ids (organization_id, connection_id, object, sellton_id, remote_id, created_run_id)
  SELECT a, conn, 'company', c.id, c.name, run FROM c;
  LOOP
    SELECT b.next_after, b.restored INTO after, n FROM public.crm_restore_imported_companies(after, 5000) b;
    total := total + n;
    EXIT WHEN after IS NULL;
  END LOOP;
  IF total <> 20000 OR EXISTS (SELECT 1 FROM public.companies WHERE organization_id = a AND processing_status = 'failed') THEN
    RAISE EXCEPTION 'restored % of 20000', total;
  END IF;
  RAISE NOTICE '20,000 set back in % ms', round(extract(epoch FROM clock_timestamp() - t0) * 1000);
END;
$$;

ROLLBACK;
\echo 'Imported companies back contract passed.'
