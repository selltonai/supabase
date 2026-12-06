\set ON_ERROR_STOP on

-- 466 (CRM DB-9): the due query and its claim (C67). Done when (A to Z plan 10.4): due workspaces found through the
-- partial index (the query plan is printed as a NOTICE). Run with tests/run-crm-pipelines-contract.sh. Everything
-- rolls back.
BEGIN;

-- 355's snooze column (stage has it; the core fixture does not).
ALTER TABLE public.deals ADD COLUMN IF NOT EXISTS snoozed_until TIMESTAMPTZ;

CREATE FUNCTION pg_temp.refused(p_sql TEXT, p_state TEXT, p_detail TEXT) RETURNS TEXT
LANGUAGE plpgsql AS $$
DECLARE
  v_state TEXT;
  v_detail TEXT;
BEGIN
  BEGIN
    EXECUTE p_sql;
  EXCEPTION WHEN OTHERS THEN
    GET STACKED DIAGNOSTICS v_state = RETURNED_SQLSTATE, v_detail = PG_EXCEPTION_DETAIL;
    IF v_state <> p_state OR COALESCE(v_detail, '') <> COALESCE(p_detail, '') THEN
      RAISE EXCEPTION 'expected % % for [%], got % %', p_state, p_detail, LEFT(p_sql, 120), v_state, v_detail;
    END IF;
    RETURN '';
  END;
  RAISE EXCEPTION 'expected % % for [%], got no error', p_state, p_detail, LEFT(p_sql, 120);
END;
$$;

INSERT INTO public.organization (id, name) VALUES ('org_crm_nn_a', 'Nurture A'), ('org_crm_nn_b', 'Nurture B'),
  ('org_crm_nn_c', 'Nurture C');
INSERT INTO public.companies (id, organization_id, name)
SELECT ('c4660000-0000-4000-8000-00000000000' || n)::UUID, 'org_crm_nn_a', 'A ' || n FROM generate_series(1, 7) n;
INSERT INTO public.companies (id, organization_id, name) VALUES
  ('c4660000-0000-4000-8000-000000000011', 'org_crm_nn_b', 'B 1'),
  ('c4660000-0000-4000-8000-000000000021', 'org_crm_nn_c', 'C 1');

-- A: 1 due (2 hours ago), 2 due (1 hour ago), 3 not yet due, 4 closed, 5 nurture off, 6 snoozed, 7 in a pipeline with
-- follow-ups off. B: 1 due (3 hours ago, the oldest). C: nothing due.
DO $$
DECLARE
  v_off UUID;
BEGIN
  v_off := (public.create_crm_pipeline('org_crm_nn_a', NULL, 'Pulled', 'new_business', '[{"name":"Open","meaning":"lead"}]')).id;
  UPDATE public.pipelines SET followups_enabled = FALSE WHERE id = v_off;
  INSERT INTO public.deals (id, organization_id, company_id, name, next_nurture_at, nurture_enabled, snoozed_until, pipeline_id)
  VALUES
    ('d4660000-0000-4000-8000-000000000001', 'org_crm_nn_a', 'c4660000-0000-4000-8000-000000000001', 'due 1', NOW() - INTERVAL '2 hours', TRUE, NULL, NULL),
    ('d4660000-0000-4000-8000-000000000002', 'org_crm_nn_a', 'c4660000-0000-4000-8000-000000000002', 'due 2', NOW() - INTERVAL '1 hour', TRUE, NULL, NULL),
    ('d4660000-0000-4000-8000-000000000003', 'org_crm_nn_a', 'c4660000-0000-4000-8000-000000000003', 'later', NOW() + INTERVAL '1 day', TRUE, NULL, NULL),
    ('d4660000-0000-4000-8000-000000000005', 'org_crm_nn_a', 'c4660000-0000-4000-8000-000000000005', 'off', NOW() - INTERVAL '1 hour', FALSE, NULL, NULL),
    ('d4660000-0000-4000-8000-000000000006', 'org_crm_nn_a', 'c4660000-0000-4000-8000-000000000006', 'snoozed', NOW() - INTERVAL '1 hour', TRUE, NOW() + INTERVAL '2 days', NULL),
    ('d4660000-0000-4000-8000-000000000007', 'org_crm_nn_a', 'c4660000-0000-4000-8000-000000000007', 'pulled', NOW() - INTERVAL '1 hour', TRUE, NULL, v_off),
    ('d4660000-0000-4000-8000-000000000011', 'org_crm_nn_b', 'c4660000-0000-4000-8000-000000000011', 'b due', NOW() - INTERVAL '3 hours', TRUE, NULL, NULL),
    ('d4660000-0000-4000-8000-000000000021', 'org_crm_nn_c', 'c4660000-0000-4000-8000-000000000021', 'c later', NOW() + INTERVAL '1 hour', TRUE, NULL, NULL);
  INSERT INTO public.deals (id, organization_id, company_id, name, stage, closed_at, next_nurture_at)
  VALUES ('d4660000-0000-4000-8000-000000000004', 'org_crm_nn_a', 'c4660000-0000-4000-8000-000000000004', 'closed', 'LOST', NOW(), NOW() - INTERVAL '1 hour');
END $$;

-- 1. Due workspaces, oldest due first, with their counts.
DO $$
DECLARE
  v_rows TEXT[];
BEGIN
  SELECT ARRAY_AGG(w.organization_id || ':' || w.due_count) INTO v_rows FROM public.crm_due_nurture_workspaces(NOW(), 10) w
  WHERE w.organization_id LIKE 'org_crm_nn_%';
  IF v_rows <> ARRAY['org_crm_nn_b:1', 'org_crm_nn_a:2'] THEN RAISE EXCEPTION '1: %', v_rows; END IF;
  SELECT ARRAY_AGG(w.organization_id) INTO v_rows FROM public.crm_due_nurture_workspaces(NOW(), 1) w;
  IF v_rows <> ARRAY['org_crm_nn_b'] THEN RAISE EXCEPTION '1 limit: %', v_rows; END IF;
END $$;

-- 2. The claim: oldest first, the limit, next_nurture_at 15 minutes on, updated_at kept; a second claim finds the
--    claimed deal again only after the 15 minutes; another workspace's deals are never claimed.
DO $$
DECLARE
  v_ids UUID[];
  v_updated TIMESTAMPTZ;
  v_now TIMESTAMPTZ := NOW();
BEGIN
  UPDATE public.deals SET updated_at = v_now - INTERVAL '5 days' WHERE id = 'd4660000-0000-4000-8000-000000000001';
  SELECT updated_at INTO v_updated FROM public.deals WHERE id = 'd4660000-0000-4000-8000-000000000001';
  v_ids := ARRAY(SELECT public.claim_crm_due_deals('org_crm_nn_a', v_now, 1));
  IF v_ids <> ARRAY['d4660000-0000-4000-8000-000000000001']::UUID[] THEN RAISE EXCEPTION '2 first: %', v_ids; END IF;
  IF (SELECT next_nurture_at FROM public.deals WHERE id = 'd4660000-0000-4000-8000-000000000001') <> v_now + INTERVAL '15 minutes' THEN
    RAISE EXCEPTION '2: next_nurture_at not moved';
  END IF;
  IF (SELECT updated_at FROM public.deals WHERE id = 'd4660000-0000-4000-8000-000000000001') <> v_updated THEN
    RAISE EXCEPTION '2: updated_at moved';
  END IF;
  IF COALESCE(current_setting('app.crm_keep_updated_at', TRUE), '') = 'on' THEN
    RAISE EXCEPTION '2: the keep switch was left on';
  END IF;
  v_ids := ARRAY(SELECT public.claim_crm_due_deals('org_crm_nn_a', v_now, 10));
  IF v_ids <> ARRAY['d4660000-0000-4000-8000-000000000002']::UUID[] THEN RAISE EXCEPTION '2 rest: %', v_ids; END IF;
  v_ids := ARRAY(SELECT public.claim_crm_due_deals('org_crm_nn_a', v_now, 10));
  IF CARDINALITY(v_ids) <> 0 THEN RAISE EXCEPTION '2 again: %', v_ids; END IF;
  v_ids := ARRAY(SELECT public.claim_crm_due_deals('org_crm_nn_a', v_now + INTERVAL '16 minutes', 10) ORDER BY 1);
  IF v_ids <> ARRAY['d4660000-0000-4000-8000-000000000001', 'd4660000-0000-4000-8000-000000000002']::UUID[] THEN
    RAISE EXCEPTION '2 retry: %', v_ids;
  END IF;
  IF (SELECT next_nurture_at FROM public.deals WHERE id = 'd4660000-0000-4000-8000-000000000011') >= v_now THEN
    RAISE EXCEPTION '2: B''s deal was claimed';
  END IF;
  IF EXISTS (SELECT 1 FROM public.claim_crm_due_deals('org_crm_nn_c', v_now, 10)) THEN RAISE EXCEPTION '2: C has none'; END IF;
END $$;

-- 3. Bad input.
DO $$
BEGIN
  PERFORM pg_temp.refused($q$SELECT * FROM public.crm_due_nurture_workspaces(NOW(), 0)$q$, '22023', 'input_invalid');
  PERFORM pg_temp.refused($q$SELECT * FROM public.crm_due_nurture_workspaces(NULL, 10)$q$, '22023', 'input_invalid');
  PERFORM pg_temp.refused($q$SELECT * FROM public.claim_crm_due_deals('org_crm_nn_a', NOW(), 501)$q$, '22023', 'input_invalid');
  PERFORM pg_temp.refused($q$SELECT * FROM public.claim_crm_due_deals(NULL, NOW(), 5)$q$, '22023', 'input_invalid');
END $$;

-- 4. The due query goes through 460's partial index: 3,000 open deals that are not yet due are added and the table is
--    analyzed, so the planner chooses as it would on real data; the plan is printed for the PR.
INSERT INTO public.companies (id, organization_id, name)
SELECT gen_random_uuid(), 'org_crm_nn_c', 'Bulk ' || n FROM generate_series(1, 3000) n;
INSERT INTO public.deals (organization_id, company_id, name, next_nurture_at)
SELECT c.organization_id, c.id, c.name, NOW() + (1 + (ROW_NUMBER() OVER (ORDER BY c.id)) % 30) * INTERVAL '1 day'
FROM public.companies c WHERE c.organization_id = 'org_crm_nn_c' AND c.name LIKE 'Bulk %';
ANALYZE public.deals;
ANALYZE public.pipelines;
DO $$
DECLARE
  v_line TEXT;
  v_plan TEXT := '';
BEGIN
  FOR v_line IN EXECUTE $q$EXPLAIN SELECT d.organization_id, COUNT(*), MIN(d.next_nurture_at)
    FROM public.deals d JOIN public.pipelines p ON p.id = d.pipeline_id
    WHERE d.next_nurture_at <= NOW() AND d.closed_at IS NULL AND d.nurture_enabled
      AND (d.snoozed_until IS NULL OR d.snoozed_until <= NOW()) AND p.followups_enabled
    GROUP BY d.organization_id ORDER BY MIN(d.next_nurture_at), d.organization_id LIMIT 500$q$ LOOP
    v_plan := v_plan || E'\n' || v_line;
  END LOOP;
  RAISE NOTICE 'due query plan:%', v_plan;
  IF POSITION('idx_deals_next_nurture_due' IN v_plan) = 0 THEN RAISE EXCEPTION '4: the partial index is not used'; END IF;
  -- The answer is unchanged by the 3,000 deals that are not due.
  IF (SELECT COUNT(*) FROM public.crm_due_nurture_workspaces(NOW(), 10) w WHERE w.organization_id = 'org_crm_nn_c') <> 0 THEN
    RAISE EXCEPTION '4: C is not due';
  END IF;
END $$;

-- 5. Security.
DO $$
DECLARE
  v_fn TEXT;
BEGIN
  FOREACH v_fn IN ARRAY ARRAY[
    'public.crm_due_nurture_workspaces(timestamptz, integer)', 'public.claim_crm_due_deals(text, timestamptz, integer)'
  ] LOOP
    IF HAS_FUNCTION_PRIVILEGE('anon', v_fn, 'EXECUTE') OR HAS_FUNCTION_PRIVILEGE('authenticated', v_fn, 'EXECUTE')
       OR NOT HAS_FUNCTION_PRIVILEGE('service_role', v_fn, 'EXECUTE') THEN
      RAISE EXCEPTION '5: grants of %', v_fn;
    END IF;
  END LOOP;
END $$;

ROLLBACK;
