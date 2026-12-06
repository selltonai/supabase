-- CRM scale proof check (DB-13; A to Z plan 9.7 and 9.9). Runs after seed_crm_scale.sql. Each hot query runs in one
-- statement; the statement counts the full scans the query made of the big tables (pg_stat_get_xact_numscans: sequential scans, this
-- transaction only) and its time, and fails when a big table was scanned in full or the plan's budget is passed.
-- Big tables: deals, deal_people, deal_activities, deal_records, companies, contacts, company_contacts, deal_lines,
-- crm_jobs, pipeline_daily_stats, pipeline_stage_stats. Small ones (pipelines, stages, close reasons) may be scanned.
-- Prints one line per check. Contains no BEGIN or COMMIT; writes nothing that stays except the rollups and the claim
-- marks of made-up rows (removed by cleanup_crm_scale.sql, or by the ROLLBACK of the rolled-back run).

SET statement_timeout = 0;

CREATE TEMP TABLE crm_scale_result (
  n SERIAL,
  label TEXT,
  ms NUMERIC,
  budget_ms NUMERIC,
  full_scans TEXT,
  ok BOOLEAN
);

CREATE FUNCTION pg_temp.crm_scale_scans() RETURNS JSONB
LANGUAGE sql AS $$
  SELECT JSONB_OBJECT_AGG(c.relname, pg_stat_get_xact_numscans(c.oid))
  FROM pg_class c
  JOIN pg_namespace s ON s.oid = c.relnamespace AND s.nspname = 'public'
  WHERE c.relname IN ('deals', 'deal_people', 'deal_activities', 'deal_records', 'companies', 'contacts',
                      'company_contacts', 'deal_lines', 'crm_jobs', 'pipeline_daily_stats', 'pipeline_stage_stats');
$$;

-- Runs p_sql p_repeat times; the time is the slowest run (budget per run), the scans are the sum.
CREATE FUNCTION pg_temp.crm_scale_measure(p_label TEXT, p_sql TEXT, p_budget_ms NUMERIC, p_repeat INTEGER DEFAULT 1)
RETURNS VOID
LANGUAGE plpgsql AS $$
DECLARE
  v_before JSONB := pg_temp.crm_scale_scans();
  v_after JSONB;
  v_start TIMESTAMPTZ;
  v_ms NUMERIC := 0;
  v_scans TEXT;
  i INTEGER;
BEGIN
  FOR i IN 1..p_repeat LOOP
    v_start := CLOCK_TIMESTAMP();
    EXECUTE p_sql;
    v_ms := GREATEST(v_ms, ROUND((EXTRACT(EPOCH FROM CLOCK_TIMESTAMP() - v_start) * 1000)::NUMERIC, 1));
  END LOOP;
  v_after := pg_temp.crm_scale_scans();
  SELECT STRING_AGG(a.key || ' ' || ((a.value)::INTEGER - COALESCE((v_before->>a.key)::INTEGER, 0)), ', ')
  INTO v_scans
  FROM JSONB_EACH_TEXT(v_after) a
  WHERE (a.value)::INTEGER > COALESCE((v_before->>a.key)::INTEGER, 0);
  INSERT INTO crm_scale_result (label, ms, budget_ms, full_scans, ok)
  VALUES (p_label, v_ms, p_budget_ms, COALESCE(v_scans, 'none'), v_scans IS NULL AND v_ms <= p_budget_ms);
END;
$$;

-- 500: the pipeline report never compiles with JIT (its estimates pass the thresholds; the work is about 100 ms).
DO $$
BEGIN
  IF NOT EXISTS (SELECT 1 FROM pg_proc WHERE oid = 'public.crm_pipeline_report(text, uuid, date, date)'::REGPROCEDURE
                 AND 'jit=off' = ANY (proconfig)) THEN
    RAISE EXCEPTION 'crm_pipeline_report must have jit=off (500)';
  END IF;
END $$;

CREATE TEMP TABLE crm_scale_ids AS
SELECT 'org_crmscale_0001'::TEXT AS big_org,
       (SELECT id FROM public.pipelines WHERE organization_id = 'org_crmscale_0001' AND is_default) AS big_pipeline,
       'org_crmscale_0500'::TEXT AS small_org,
       (SELECT id FROM public.pipelines WHERE organization_id = 'org_crmscale_0500' AND is_default) AS small_pipeline;
ALTER TABLE crm_scale_ids ADD COLUMN big_stage UUID, ADD COLUMN won_deal UUID;
-- The closed deal of check 16 is picked here, so its report is measured, not the pick.
UPDATE crm_scale_ids SET won_deal = (SELECT d.id FROM public.deals d WHERE d.organization_id = big_org AND d.stage = 'WON'
                                     ORDER BY d.id LIMIT 1);
UPDATE crm_scale_ids SET big_stage = (SELECT s.id FROM public.pipeline_stages s WHERE s.pipeline_id = big_pipeline
                                      ORDER BY s.position LIMIT 1);

-- The measure calls print nothing (psql); the table at the end has the results.
\o /dev/null

-- 1. The board (plan 9.5, 9.9: a board page under 300 ms): column counts and sums, then one column's first 50 cards
--    and its count, as GET /api/deals reads them.
SELECT pg_temp.crm_scale_measure('board columns, 20,000-deal workspace',
  FORMAT('SELECT COUNT(*) FROM public.crm_board_columns(%L, %L)', big_org, big_pipeline), 300, 5) FROM crm_scale_ids;
SELECT pg_temp.crm_scale_measure('board column page of 50 and its count',
  FORMAT('SELECT (SELECT COUNT(*) FROM (SELECT d.id FROM public.deals d WHERE d.organization_id = %1$L
            AND d.pipeline_id = %2$L AND d.pipeline_stage_id = %3$L ORDER BY d.stage_updated_at DESC LIMIT 50) page),
          (SELECT COUNT(*) FROM public.deals d WHERE d.organization_id = %1$L AND d.pipeline_id = %2$L
            AND d.pipeline_stage_id = %3$L)', big_org, big_pipeline, big_stage), 300, 5) FROM crm_scale_ids;
SELECT pg_temp.crm_scale_measure('board columns, 31-deal workspace',
  FORMAT('SELECT COUNT(*) FROM public.crm_board_columns(%L, %L)', small_org, small_pipeline), 300, 5) FROM crm_scale_ids;
SELECT pg_temp.crm_scale_measure('deal health of a page of 50 cards',
  FORMAT('SELECT COUNT(*) FROM public.crm_deal_health(%L, ARRAY(SELECT d.id FROM public.deals d
            WHERE d.organization_id = %L AND d.pipeline_id = %L AND d.closed_at IS NULL
            ORDER BY d.stage_updated_at DESC LIMIT 50))', big_org, big_org, big_pipeline), 300, 5) FROM crm_scale_ids;

-- 2. Reply routing (plan 4.3, 9.9: under 50 ms): twenty people of the big workspace, each its own call.
SELECT pg_temp.crm_scale_measure('reply routing, slowest of 20 people',
  FORMAT('SELECT public.crm_route_deal(%L, (''5ca1e003-0000-4000-8000-'' || LPAD((1 + FLOOR(RANDOM() * 20000))::TEXT, 12, ''0''))::UUID)',
         big_org), 50, 20) FROM crm_scale_ids;
SELECT pg_temp.crm_scale_measure('open deals of a person, slowest of 20',
  FORMAT('SELECT COUNT(*) FROM public.crm_open_deals_for_contact(%L, (''5ca1e002-0000-4000-8000-'' || LPAD((1 + FLOOR(RANDOM() * 20000))::TEXT, 12, ''0''))::UUID)',
         big_org), 50, 20) FROM crm_scale_ids;

-- 3. The play scope hold check: one set query for a batch of 500 companies (plan 9.7), and the signal owners.
SELECT pg_temp.crm_scale_measure('hold check, 500 companies in one call',
  FORMAT('SELECT COUNT(*) FROM public.deal_hold_companies(%L, ARRAY(SELECT (''5ca1e000-0000-4000-8000-'' || LPAD(g::TEXT, 12, ''0''))::UUID
            FROM GENERATE_SERIES(1, 20000, 40) g), NOW(), %L)', big_org, big_pipeline), 1000, 3) FROM crm_scale_ids;
SELECT pg_temp.crm_scale_measure('open deal owners, 500 companies',
  FORMAT('SELECT COUNT(*) FROM public.crm_company_open_deal_owners(%L, ARRAY(SELECT (''5ca1e000-0000-4000-8000-'' || LPAD(g::TEXT, 12, ''0''))::UUID
            FROM GENERATE_SERIES(1, 20000, 40) g))', big_org), 1000, 3) FROM crm_scale_ids;

-- 4. The follow-up dispatcher (plan 9.3, 9.9: due workspaces found under 5 s), asked as of 2030-03-01.
SELECT pg_temp.crm_scale_measure('due follow-up workspaces (2030-03-01)',
  'SELECT COUNT(*) FROM public.crm_due_nurture_workspaces(TIMESTAMPTZ ''2030-03-01 00:00:00+00'', 500)', 5000, 3);
SELECT pg_temp.crm_scale_measure('claim 50 due deals of the big workspace',
  FORMAT('SELECT COUNT(*) FROM public.claim_crm_due_deals(%L, TIMESTAMPTZ ''2030-03-01 00:00:00+00'', 50)', big_org),
  1000, 1) FROM crm_scale_ids;
SELECT pg_temp.crm_scale_measure('claim queued jobs (empty queue)',
  'SELECT COUNT(*) FROM public.crm_claim_jobs(NOW(), 300, 20)', 1000, 3);

-- 5. The nightly rollups (plan 9.5, 9.9: under 10 minutes): every pipeline of every scale workspace for one day,
--    then the stage medians of the big workspace.
SELECT pg_temp.crm_scale_measure('rollup of one day, all 2,010 pipelines',
  'SELECT COUNT(public.refresh_crm_pipeline_stats(p.organization_id, p.id, (NOW() AT TIME ZONE ''UTC'')::DATE - 1))
   FROM public.pipelines p WHERE p.organization_id LIKE ''org\_crmscale\_%''', 600000, 1);
SELECT pg_temp.crm_scale_measure('stage medians, big workspace pipeline',
  FORMAT('SELECT public.refresh_crm_stage_stats(%L, %L)', big_org, big_pipeline), 60000, 1) FROM crm_scale_ids;

-- 6. Reports (plan 9.9: a pipeline report under 1 s) and the dashboard cards.
SELECT pg_temp.crm_scale_measure('pipeline report, 20,000-deal workspace, one year',
  FORMAT('SELECT public.crm_pipeline_report(%L, %L, (NOW() - INTERVAL ''365 days'')::DATE, NOW()::DATE)',
         big_org, big_pipeline), 1000, 3) FROM crm_scale_ids;
SELECT pg_temp.crm_scale_measure('workspace cards, 20,000-deal workspace',
  FORMAT('SELECT public.crm_workspace_cards(%L)', big_org), 1000, 3) FROM crm_scale_ids;
SELECT pg_temp.crm_scale_measure('deal report of one closed deal',
  FORMAT('SELECT public.crm_deal_report(%L, %L)', big_org, won_deal), 1000, 3) FROM crm_scale_ids;

\o
SELECT n, label, ms, budget_ms, full_scans, CASE WHEN ok THEN 'PASS' ELSE 'FAIL' END AS result
FROM crm_scale_result ORDER BY n;

DO $$
DECLARE
  v_failed TEXT;
BEGIN
  SELECT STRING_AGG(label, '; ') INTO v_failed FROM crm_scale_result WHERE NOT ok;
  IF v_failed IS NOT NULL THEN
    RAISE EXCEPTION 'CRM scale check failed: %', v_failed;
  END IF;
  RAISE NOTICE 'CRM scale check: % checks passed', (SELECT COUNT(*) FROM crm_scale_result);
END $$;
