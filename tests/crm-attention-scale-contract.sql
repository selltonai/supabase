\set ON_ERROR_STOP on

-- 513 (CRM C3) at 100,000 open deals of one pipeline (and 100,000 closed): the list page, the last page, the counts, a
-- member's own list, and the spread when follow-ups go on. Prints the times and fails over the budgets. Rolled back.
BEGIN;
SET LOCAL TIME ZONE 'UTC';
SET LOCAL statement_timeout = 0;
INSERT INTO public.organization (id, name) VALUES ('org_att_scale', 'Attention scale');
INSERT INTO public."user" (id, email) VALUES ('u_att_1', 'att1@example.com'), ('u_att_2', 'att2@example.com');
INSERT INTO public.user_organizations (user_id, organization_id) VALUES ('u_att_1', 'org_att_scale'), ('u_att_2', 'org_att_scale');
SELECT public.ensure_crm_default_pipeline('org_att_scale');

SET LOCAL session_replication_role = replica;
INSERT INTO public.companies (id, organization_id, name)
SELECT ('c5140000-0000-4000-8000-' || LPAD(n::TEXT, 12, '0'))::UUID, 'org_att_scale', 'Company ' || n FROM GENERATE_SERIES(1, 100000) n;
-- 1 of 1,000 open deals needs attention; the rest are fine.
INSERT INTO public.deals (id, organization_id, company_id, name, stage, owner_user_id, currency, pipeline_id, pipeline_stage_id,
                          source_kind, goal, primary_contact_id, created_at, last_activity_at, last_inbound_at, last_outbound_at,
                          stage_updated_at, expected_close_date, nurture_enabled, closed_at)
SELECT gen_random_uuid(), 'org_att_scale', ('c5140000-0000-4000-8000-' || LPAD(n::TEXT, 12, '0'))::UUID, 'Deal ' || n, CASE WHEN c.closed_at IS NULL THEN 'LEAD' ELSE 'LOST' END,
       CASE WHEN n % 50 = 0 THEN 'u_att_2' ELSE 'u_att_1' END, 'EUR', p.id, s.id, 'import', 'a goal', gen_random_uuid(),
       NOW() - INTERVAL '100 days', NOW() - MAKE_INTERVAL(secs => n * 15), NOW() - INTERVAL '2 days', NOW() - INTERVAL '3 days',
       NOW() - INTERVAL '2 days', CASE WHEN n % 1000 = 0 THEN CURRENT_DATE - 2 ELSE CURRENT_DATE + 30 END, TRUE, c.closed_at
FROM GENERATE_SERIES(1, 100000) n
CROSS JOIN (SELECT id FROM public.pipelines WHERE organization_id = 'org_att_scale') p
CROSS JOIN LATERAL (SELECT x.id FROM public.pipeline_stages x WHERE x.pipeline_id = p.id ORDER BY x.position LIMIT 1) s
CROSS JOIN (VALUES (NULL::TIMESTAMPTZ), (NOW() - INTERVAL '1 day')) AS c(closed_at);
SET LOCAL session_replication_role = origin;
ANALYZE public.deals;
ANALYZE public.companies;
ANALYZE public.pipelines;

DO $$
DECLARE
  p UUID := (SELECT id FROM public.pipelines WHERE organization_id = 'org_att_scale');
  t TIMESTAMPTZ;
  ms NUMERIC;
  n INTEGER;
  r RECORD;
  v_line TEXT;
  v_plan TEXT := '';
  v_batch JSONB;
  v_worst NUMERIC;
BEGIN
  FOR r IN SELECT * FROM (VALUES
    (1, 'page 1, 1 of 1,000 flagged', 2000, 'SELECT COUNT(*) FROM public.crm_pipeline_attention(''org_att_scale'', %L, ''u_att_1'')'),
    (2, 'a member''s own page', 500, 'SELECT COUNT(*) FROM public.crm_pipeline_attention(''org_att_scale'', %L, ''u_att_2'', ''u_att_2'')'),
    (3, 'count, 1 of 1,000 flagged', 2000, 'SELECT COALESCE(SUM(deal_count), 0) FROM public.crm_attention_counts(''org_att_scale'', ''u_att_1'')'),
    (4, 'a member''s own count', 500, 'SELECT COALESCE(SUM(deal_count), 0) FROM public.crm_attention_counts(''org_att_scale'', ''u_att_2'', ''u_att_2'')')
  ) AS x(k, what, budget, q) ORDER BY k LOOP
    t := CLOCK_TIMESTAMP();
    EXECUTE FORMAT(r.q, p) INTO n;
    ms := ROUND(EXTRACT(EPOCH FROM (CLOCK_TIMESTAMP() - t)) * 1000, 1);
    RAISE NOTICE '% ms (budget %), % rows: %', ms, r.budget, n, r.what;
    IF ms > r.budget THEN RAISE EXCEPTION 'over the budget: % took % ms', r.what, ms; END IF;
  END LOOP;

  -- every deal flagged (an import of old deals): a page and a count stop early
  SET LOCAL session_replication_role = replica;
  UPDATE public.deals SET primary_contact_id = NULL WHERE organization_id = 'org_att_scale' AND closed_at IS NULL;
  SET LOCAL session_replication_role = origin;
  FOR r IN SELECT * FROM (VALUES
    (5, 'page 1, all flagged', 300, 'SELECT COUNT(*) FROM public.crm_pipeline_attention(''org_att_scale'', %L, ''u_att_1'')'),
    (6, 'count, all flagged (capped)', 300, 'SELECT SUM(deal_count) FROM public.crm_attention_counts(''org_att_scale'', ''u_att_1'')')
  ) AS x(k, what, budget, q) ORDER BY k LOOP
    t := CLOCK_TIMESTAMP();
    EXECUTE FORMAT(r.q, p) INTO n;
    ms := ROUND(EXTRACT(EPOCH FROM (CLOCK_TIMESTAMP() - t)) * 1000, 1);
    RAISE NOTICE '% ms (budget %), % rows: %', ms, r.budget, n, r.what;
    IF ms > r.budget THEN RAISE EXCEPTION 'over the budget: % took % ms', r.what, ms; END IF;
  END LOOP;

  -- the pages read idx_deals_open_quiet, never the table in full
  FOR v_line IN EXECUTE FORMAT('EXPLAIN SELECT a.deal_id FROM public.crm_attention_deals a WHERE a.organization_id = ''org_att_scale'' AND a.pipeline_id = %L AND CARDINALITY(a.reasons) > 0 ORDER BY a.last_activity_at, a.deal_id LIMIT 25', p) LOOP
    v_plan := v_plan || v_line || E'\n';
  END LOOP;
  IF v_plan NOT LIKE '%idx_deals_open_quiet%' THEN RAISE EXCEPTION 'the page does not read its index: %', v_plan; END IF;

  -- follow-ups on for 100,000 deals: the call is quick, the deals follow in batches, each quick
  PERFORM public.set_crm_pipeline_mode('org_att_scale', p, 'u_att_1', 'engage');
  t := CLOCK_TIMESTAMP();
  PERFORM public.set_crm_pipeline_mode('org_att_scale', p, 'u_att_1', 'nurture');
  ms := ROUND(EXTRACT(EPOCH FROM (CLOCK_TIMESTAMP() - t)) * 1000, 1);
  RAISE NOTICE '% ms (budget 1000): follow-ups on', ms;
  IF ms > 1000 THEN RAISE EXCEPTION 'the switch took % ms', ms; END IF;
  t := CLOCK_TIMESTAMP();
  IF EXISTS (SELECT 1 FROM public.claim_crm_due_deals('org_att_scale', NOW() + INTERVAL '300 days', 500)) THEN RAISE EXCEPTION 'due before the spread'; END IF;
  RAISE NOTICE '% ms: a claim before the spread', ROUND(EXTRACT(EPOCH FROM (CLOCK_TIMESTAMP() - t)) * 1000, 1);
  t := CLOCK_TIMESTAMP();
  PERFORM * FROM public.crm_due_nurture_workspaces(NOW());
  ms := ROUND(EXTRACT(EPOCH FROM (CLOCK_TIMESTAMP() - t)) * 1000, 1);
  RAISE NOTICE '% ms (budget 2000): a due read that does its batches', ms;
  IF ms > 2000 THEN RAISE EXCEPTION 'the due read took % ms', ms; END IF;
  n := 0;
  v_worst := 0;
  LOOP
    t := CLOCK_TIMESTAMP();
    v_batch := public.crm_run_followup_starts(1000);
    v_worst := GREATEST(v_worst, ROUND(EXTRACT(EPOCH FROM (CLOCK_TIMESTAMP() - t)) * 1000, 1));
    n := n + 1;
    EXIT WHEN (v_batch->>'finished')::BOOLEAN OR n > 150;
  END LOOP;
  RAISE NOTICE '% batches of 1000, the slowest % ms (budget 1000)', n, v_worst;
  IF n > 102 OR v_worst > 1000 THEN RAISE EXCEPTION 'batches: %, slowest % ms', n, v_worst; END IF;
  SELECT MAX(c) INTO n FROM (SELECT COUNT(*) AS c FROM public.deals WHERE organization_id = 'org_att_scale' AND closed_at IS NULL GROUP BY next_nurture_at) x;
  IF n > 1667 OR (SELECT MAX(next_nurture_at) FROM public.deals WHERE organization_id = 'org_att_scale') > NOW() + INTERVAL '75 days'
     OR (SELECT MIN(next_nurture_at) FROM public.deals WHERE organization_id = 'org_att_scale' AND closed_at IS NULL) < NOW() + INTERVAL '14 days'
     OR EXISTS (SELECT 1 FROM public.deals WHERE organization_id = 'org_att_scale' AND closed_at IS NULL AND next_nurture_at IS NULL) THEN
    RAISE EXCEPTION 'spread: % on one day', n;
  END IF;
END $$;
ROLLBACK;
