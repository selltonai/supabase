\set ON_ERROR_STOP on

-- 513 (CRM C2): a batch of crm_run_followup_starts beside a session that holds a deal of the page: it never waits, writes the
-- free ones, does the page again, and finishes once the deal is free; a second runner takes nothing meanwhile. Two sessions
-- (dblink), so the rows are committed: a disposable database only. Run with tests/run-crm-pipeline-modes-contract.sh.
CREATE EXTENSION IF NOT EXISTS dblink;
INSERT INTO public.organization (id, name) VALUES ('org_fsc', 'Starts concurrent');
INSERT INTO public."user" (id, email) VALUES ('u_fsc', 'fsc@example.com');
INSERT INTO public.user_organizations (user_id, organization_id) VALUES ('u_fsc', 'org_fsc');
SELECT public.ensure_crm_default_pipeline('org_fsc');
INSERT INTO public.companies (id, organization_id, name)
SELECT ('c5150000-0000-4000-8000-00000000000' || n)::UUID, 'org_fsc', 'Company ' || n FROM GENERATE_SERIES(1, 5) n;
INSERT INTO public.deals (id, organization_id, company_id, name, stage, owner_user_id, currency, pipeline_id, source_kind, last_activity_at)
SELECT ('d5150000-0000-4000-8000-00000000000' || n)::UUID, 'org_fsc', ('c5150000-0000-4000-8000-00000000000' || n)::UUID, 'Deal ' || n,
       'LEAD', 'u_fsc', 'EUR', (SELECT id FROM public.pipelines WHERE organization_id = 'org_fsc'), 'manual', NOW() - INTERVAL '50 days'
FROM GENERATE_SERIES(1, 5) n;
SELECT public.set_crm_pipeline_mode('org_fsc', id, 'u_fsc', 'engage') FROM public.pipelines WHERE organization_id = 'org_fsc';
SELECT public.set_crm_pipeline_mode('org_fsc', id, 'u_fsc', 'nurture') FROM public.pipelines WHERE organization_id = 'org_fsc';
DO $$
DECLARE
  c TEXT := FORMAT('host=%s dbname=%s user=%s', SPLIT_PART(current_setting('unix_socket_directories'), ',', 1), current_database(), current_user);
  r TEXT;
BEGIN
  PERFORM dblink_connect('a', c);
  PERFORM dblink_connect('b', c);
  PERFORM dblink_exec('b', 'SET lock_timeout = ''2s''');
  PERFORM dblink_exec('a', 'BEGIN');
  PERFORM * FROM dblink('a', 'SELECT id::TEXT FROM public.deals WHERE id = ''d5150000-0000-4000-8000-000000000003'' FOR UPDATE') AS t(x TEXT);
  SELECT x INTO r FROM dblink('b', 'SELECT public.crm_run_followup_starts(10)::TEXT') AS t(x TEXT);
  IF (r::JSONB->>'skipped_locked')::INTEGER <> 1 OR (r::JSONB->>'written')::INTEGER <> 4 OR (r::JSONB->>'finished')::BOOLEAN THEN RAISE EXCEPTION 'beside a held deal: %', r; END IF;
  PERFORM dblink_exec('a', 'COMMIT');
  SELECT x INTO r FROM dblink('b', 'SELECT public.crm_run_followup_starts(10)::TEXT') AS t(x TEXT);
  IF (r::JSONB->>'written')::INTEGER <> 1 THEN RAISE EXCEPTION 'once it is free: %', r; END IF;
  SELECT x INTO r FROM dblink('b', 'SELECT public.crm_run_followup_starts(10)::TEXT') AS t(x TEXT);
  IF NOT (r::JSONB->>'finished')::BOOLEAN THEN RAISE EXCEPTION 'the last pass: %', r; END IF;
  IF (SELECT COUNT(DISTINCT next_nurture_at) FROM public.deals WHERE organization_id = 'org_fsc') <> 1 THEN RAISE EXCEPTION 'one day for five deals'; END IF;

  -- N4: a row that points at a deal (a foreign key's share lock) is no reason to skip it
  PERFORM public.set_crm_pipeline_mode('org_fsc', id, 'u_fsc', 'engage') FROM public.pipelines WHERE organization_id = 'org_fsc';
  UPDATE public.deals SET next_nurture_at = NULL WHERE organization_id = 'org_fsc';
  PERFORM public.set_crm_pipeline_mode('org_fsc', id, 'u_fsc', 'engage') FROM public.pipelines WHERE organization_id = 'org_fsc';
  PERFORM dblink_disconnect('a');
  PERFORM dblink_disconnect('b');
END $$;
SELECT public.set_crm_pipeline_mode('org_fsc', id, 'u_fsc', 'nurture') FROM public.pipelines WHERE organization_id = 'org_fsc';
DO $$
DECLARE
  c TEXT := FORMAT('host=%s dbname=%s user=%s', SPLIT_PART(current_setting('unix_socket_directories'), ',', 1), current_database(), current_user);
  r TEXT;
BEGIN
  PERFORM dblink_connect('a', c);
  PERFORM dblink_connect('b', c);
  PERFORM dblink_exec('a', 'BEGIN');
  PERFORM * FROM dblink('a', 'SELECT id::TEXT FROM public.deals WHERE id = ''d5150000-0000-4000-8000-000000000003'' FOR KEY SHARE') AS t(x TEXT);
  SELECT x INTO r FROM dblink('b', 'SELECT public.crm_run_followup_starts(10)::TEXT') AS t(x TEXT);
  IF (r::JSONB->>'skipped_locked')::INTEGER <> 0 OR (r::JSONB->>'written')::INTEGER <> 5 THEN RAISE EXCEPTION 'beside a key share lock: %', r; END IF;
  PERFORM dblink_exec('a', 'COMMIT');

  -- two runners: the second finds the start taken and takes nothing
  PERFORM dblink_exec('a', 'BEGIN');
  PERFORM * FROM dblink('a', 'SELECT public.crm_run_followup_starts(10)::TEXT') AS t(x TEXT);
  SELECT x INTO r FROM dblink('b', 'SELECT public.crm_run_followup_starts(10)::TEXT') AS t(x TEXT);
  IF r::JSONB->>'pipeline_id' IS NOT NULL THEN RAISE EXCEPTION 'two runners: %', r; END IF;
  PERFORM dblink_exec('a', 'COMMIT');
  PERFORM dblink_disconnect('a');
  PERFORM dblink_disconnect('b');
END $$;
