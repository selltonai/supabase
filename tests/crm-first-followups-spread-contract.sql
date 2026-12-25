-- 578 contract: a pipeline made from old deals spreads its first follow-ups, one that already runs stays as it is. Needs
-- crm-old-deals-bootstrap before 456 and crm-old-deals-running-bootstrap between 513 and 578. A disposable database only.
\set ON_ERROR_STOP on
BEGIN;

-- 1. A row for the two workspaces with old open deals; none for deals switched off, none for the pipeline that runs.
DO $$
DECLARE v_got TEXT[];
BEGIN
  SELECT ARRAY_AGG(organization_id ORDER BY organization_id) INTO v_got FROM public.crm_followup_starts WHERE organization_id LIKE 'org_old%';
  IF v_got IS DISTINCT FROM ARRAY['org_old_big', 'org_old_small'] THEN RAISE EXCEPTION '578 rows: %', v_got; END IF;
END $$;

-- 2. The daily cron may come first: it gives every deal "now", and still nothing is due.
SELECT public.seed_crm_next_nurture('org_old_big', NOW(), 500), public.seed_crm_next_nurture('org_old_small', NOW(), 500);
DO $$
BEGIN
  IF (SELECT COUNT(*) FROM public.claim_crm_due_deals('org_old_big', NOW(), 500)) <> 0 THEN
    RAISE EXCEPTION '578: deals were due before they were spread';
  END IF;
  FOR i IN 1..3 LOOP
    IF EXISTS (SELECT 1 FROM public.crm_due_nurture_workspaces(NOW()) w WHERE w.organization_id IN ('org_old_big', 'org_old_small')) THEN
      RAISE EXCEPTION '578: a workspace was due on the first day';
    END IF;
  END LOOP;
  IF EXISTS (SELECT 1 FROM public.crm_followup_starts WHERE organization_id LIKE 'org_old%' AND finished_at IS NULL) THEN
    RAISE EXCEPTION '578: a start did not finish';
  END IF;
END $$;

-- 3. Nothing before 14 days, at most 20 a day, the quietest first, every open deal has a day, no closed one.
DO $$
DECLARE v_max BIGINT; v_days BIGINT; v_deals BIGINT;
BEGIN
  SELECT MAX(c), COUNT(*), SUM(c) INTO v_max, v_days, v_deals FROM (
    SELECT next_nurture_at, COUNT(*) c FROM public.deals WHERE organization_id = 'org_old_big' AND next_nurture_at IS NOT NULL GROUP BY 1) q;
  IF v_max <> 20 OR v_days <> 15 OR v_deals <> 300 THEN RAISE EXCEPTION '578 spread: max % days % deals %', v_max, v_days, v_deals; END IF;
  IF EXISTS (SELECT 1 FROM public.deals WHERE organization_id LIKE 'org_old_%' AND organization_id <> 'org_old_running'
             AND next_nurture_at < NOW() + INTERVAL '14 days' ) THEN RAISE EXCEPTION '578: a day before the first 14'; END IF;
  IF EXISTS (SELECT 1 FROM public.deals a JOIN public.deals b ON b.organization_id = a.organization_id
             WHERE a.organization_id = 'org_old_big' AND a.closed_at IS NULL AND b.closed_at IS NULL
               AND a.last_activity_at < b.last_activity_at AND a.next_nurture_at > b.next_nurture_at) THEN
    RAISE EXCEPTION '578: not the quietest first'; END IF;
  IF EXISTS (SELECT 1 FROM public.deals WHERE organization_id = 'org_old_big' AND closed_at IS NOT NULL AND next_nurture_at IS NOT NULL) THEN
    RAISE EXCEPTION '578: a closed deal got a day'; END IF;
END $$;

-- 4. The pipeline that runs: its times are untouched, and its deal without one is seeded as before.
DO $$
BEGIN
  IF (SELECT COUNT(*) FROM public.deals WHERE organization_id = 'org_old_running' AND next_nurture_at > NOW() + INTERVAL '2 days'
        AND next_nurture_at < NOW() + INTERVAL '4 days') <> 2
     OR public.seed_crm_next_nurture('org_old_running', NOW(), 500) <> 1
     OR (SELECT COUNT(*) FROM public.claim_crm_due_deals('org_old_running', NOW(), 50)) <> 1 THEN
    RAISE EXCEPTION '578 changed a pipeline whose follow-ups run';
  END IF;
END $$;
ROLLBACK;
\echo 578 contract passed
