\set ON_ERROR_STOP on

-- N2: the rollback of 513 with an unfinished start. Run with tests/run-crm-pipeline-modes-rollback-contract.sh, whose CORE is:
-- 513, tests/fixtures/crm-modes-unfinished-bootstrap.sql (two unfinished starts), 513's rollback. Reads only.
DO $$
DECLARE
  n INTEGER;
BEGIN
  IF to_regclass('public.crm_followup_starts') IS NOT NULL THEN RAISE EXCEPTION 'the table is still there'; END IF;
  SELECT MAX(c) INTO n FROM (SELECT COUNT(*) AS c FROM public.deals WHERE organization_id = 'org_rb' AND nurture_enabled AND closed_at IS NULL
                             GROUP BY pipeline_id, next_nurture_at) x;
  IF n > 20 THEN RAISE EXCEPTION 'N2: % on one day', n; END IF;
  IF (SELECT next_nurture_at FROM public.deals WHERE organization_id = 'org_rb' AND name = 'Later') < NOW() + INTERVAL '80 days' THEN RAISE EXCEPTION 'a later time was made earlier'; END IF;
  IF (SELECT next_nurture_at FROM public.deals WHERE organization_id = 'org_rb' AND name = 'Off') > NOW() THEN RAISE EXCEPTION 'a deal switched off was touched'; END IF;
  IF (SELECT next_nurture_at FROM public.deals WHERE organization_id = 'org_rb' AND name = 'Other pipeline') > NOW() THEN RAISE EXCEPTION 'a finished pipeline was touched'; END IF;
  IF EXISTS (SELECT 1 FROM public.deals WHERE organization_id = 'org_rb' AND updated_at > NOW() - INTERVAL '4 days') THEN RAISE EXCEPTION 'updated_at moved'; END IF;
  IF (SELECT column_default FROM information_schema.columns WHERE table_name = 'pipelines' AND column_name = 'followups_enabled') IS NULL THEN RAISE EXCEPTION 'the default is not back'; END IF;
  -- due is the one deal of the pipeline that was finished, nothing of the two that were not
  SELECT COUNT(*) INTO n FROM public.claim_crm_due_deals('org_rb', NOW() + INTERVAL '9 days', 500) c
  JOIN public.deals d ON d.id = c AND d.name <> 'Other pipeline';
  IF n <> 0 THEN RAISE EXCEPTION 'N2: % deals due right after the rollback', n; END IF;
END $$;
