-- Disposable database or stage inside this transaction only, after migration 480. Everything is rolled back.
-- docs/CONTRACT_CRM.md section 8: one waiting or running job per dedupe key, never two running jobs of one kind in
-- one workspace, a stale lock taken back, attempts count failures only, a second workspace is refused.
BEGIN;
SET LOCAL TIME ZONE 'UTC';
INSERT INTO organization(id) VALUES ('crm-jobs-contract-a'), ('crm-jobs-contract-b') ON CONFLICT DO NOTHING;

DO $$
DECLARE
  j1 public.crm_jobs; j2 public.crm_jobs; j3 public.crm_jobs; n integer; got integer;
  t0 timestamptz := '2026-12-01T12:00:00Z';
BEGIN
  -- dedupe
  SELECT * INTO j1 FROM crm_enqueue_job('crm-jobs-contract-a', 'csv_import', '{"import_id":"i1"}', 'csv_import:i1', t0);
  SELECT * INTO j2 FROM crm_enqueue_job('crm-jobs-contract-a', 'csv_import', '{"import_id":"i1"}', 'csv_import:i1', t0);
  IF j1.id IS DISTINCT FROM j2.id THEN RAISE EXCEPTION 'a second enqueue made a second job'; END IF;
  BEGIN
    PERFORM crm_enqueue_job('crm-jobs-contract-b', 'csv_import', '{}', 'csv_import:i1', t0);
    RAISE EXCEPTION 'another workspace took the same dedupe key';
  EXCEPTION WHEN unique_violation THEN NULL;
  END;
  BEGIN
    PERFORM crm_enqueue_job('crm-jobs-contract-a', 'make_coffee', '{}', 'x:1', t0);
    RAISE EXCEPTION 'an unknown kind was queued';
  EXCEPTION WHEN check_violation THEN NULL;
  END;

  -- one running job per workspace and kind
  SELECT * INTO j2 FROM crm_enqueue_job('crm-jobs-contract-a', 'csv_import', '{}', 'csv_import:i2', t0);
  SELECT * INTO j3 FROM crm_enqueue_job('crm-jobs-contract-b', 'csv_import', '{}', 'csv_import:i3', t0);
  SELECT count(*) INTO n FROM crm_claim_jobs(t0, 600, 10, ARRAY['csv_import']);
  IF n <> 2 THEN RAISE EXCEPTION 'expected one claim per workspace, got %', n; END IF;
  SELECT count(*) INTO n FROM crm_jobs WHERE organization_id = 'crm-jobs-contract-a' AND status = 'running';
  IF n <> 1 THEN RAISE EXCEPTION 'two running jobs of one kind in one workspace: %', n; END IF;
  SELECT count(*) INTO n FROM crm_claim_jobs(t0, 600, 10, ARRAY['csv_import']);
  IF n <> 0 THEN RAISE EXCEPTION 'a busy workspace was claimed again'; END IF;

  -- a future job is not due; a stale lock is taken back
  PERFORM crm_enqueue_job('crm-jobs-contract-b', 'purge', '{}', 'purge:b', t0 + interval '1 hour');
  SELECT count(*) INTO n FROM crm_claim_jobs(t0 + interval '11 minutes', 600, 10, ARRAY['csv_import', 'purge']);
  IF n <> 2 THEN RAISE EXCEPTION 'stale locks were not taken back (%)', n; END IF;

  -- finish: another workspace is refused, attempts count failures only, bad status refused
  SELECT id INTO j1 FROM crm_jobs WHERE organization_id = 'crm-jobs-contract-a' AND status = 'running' LIMIT 1;
  BEGIN
    PERFORM crm_finish_job('crm-jobs-contract-b', j1.id, 'done');
    RAISE EXCEPTION 'a job was finished from another workspace';
  EXCEPTION WHEN no_data_found THEN NULL;
  END;
  SELECT * INTO j2 FROM crm_finish_job('crm-jobs-contract-a', j1.id, 'waiting', '{"more":true}', NULL, NULL,
                                       t0 + interval '2 hours', false);
  IF j2.attempts <> 0 OR j2.status <> 'waiting' OR j2.locked_until IS NOT NULL OR j2.result <> '{"more":true}' THEN
    RAISE EXCEPTION 'a requeue was counted or kept its lock';
  END IF;
  SELECT * INTO j2 FROM crm_finish_job('crm-jobs-contract-a', j1.id, 'failed', NULL, 'handler_error', repeat('x', 500),
                                       NULL, true);
  IF j2.attempts <> 1 OR length(j2.error_text) <> 300 OR j2.finished_at IS NULL THEN
    RAISE EXCEPTION 'a failure was not counted or its text not cut';
  END IF;
  BEGIN
    PERFORM crm_finish_job('crm-jobs-contract-a', j1.id, 'running');
    RAISE EXCEPTION 'finish accepted status running';
  EXCEPTION WHEN invalid_parameter_value THEN NULL;
  END;

  -- a done job frees its dedupe key
  SELECT * INTO j3 FROM crm_enqueue_job('crm-jobs-contract-a', 'csv_import', '{}', 'csv_import:i1', t0);
  IF j3.id = j1.id THEN RAISE EXCEPTION 'a failed job held its dedupe key'; END IF;

  -- security
  IF has_function_privilege('authenticated', 'public.crm_claim_jobs(timestamptz,integer,integer,text[])', 'execute')
     OR has_function_privilege('anon', 'public.crm_enqueue_job(text,text,jsonb,text,timestamptz)', 'execute') THEN
    RAISE EXCEPTION 'queue functions exposed to public roles';
  END IF;
  IF NOT has_function_privilege('service_role', 'public.crm_finish_job(text,uuid,text,jsonb,text,text,timestamptz,boolean)', 'execute') THEN
    RAISE EXCEPTION 'service role cannot finish jobs';
  END IF;
  IF has_table_privilege('authenticated', 'public.crm_jobs', 'select') THEN
    RAISE EXCEPTION 'crm_jobs readable by authenticated';
  END IF;
  SELECT count(*) INTO got FROM pg_class WHERE oid = 'public.crm_jobs'::regclass AND relrowsecurity;
  IF got <> 1 THEN RAISE EXCEPTION 'row level security is off on crm_jobs'; END IF;
END $$;

ROLLBACK;
