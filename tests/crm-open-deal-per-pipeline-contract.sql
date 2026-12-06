\set ON_ERROR_STOP on

-- 462 and 463 (CRM DB-6): one open deal per company per pipeline, routing (plan 4.3), holds per pipeline (C12, C38),
-- each owner once for a signal. Done when (A to Z plan 10.4): two open deals for one company in two pipelines; the
-- hold tests pass. Run with tests/run-crm-pipelines-contract.sh. Everything rolls back.
BEGIN;

ALTER TABLE public.campaigns ADD COLUMN IF NOT EXISTS status TEXT NOT NULL DEFAULT 'draft';
-- 352's event key (stage has it; the core fixture does not), read by record_crm_deal_activity_for_contact.
ALTER TABLE public.deal_activities ADD COLUMN IF NOT EXISTS source_event_key TEXT;
CREATE UNIQUE INDEX IF NOT EXISTS idx_deal_activities_org_source_event
  ON public.deal_activities (organization_id, source_event_key) WHERE source_event_key IS NOT NULL;

CREATE FUNCTION pg_temp.refused(p_sql TEXT, p_state TEXT, p_detail TEXT) RETURNS TEXT
LANGUAGE plpgsql AS $$
DECLARE
  v_state TEXT;
  v_detail TEXT;
  v_hint TEXT;
BEGIN
  BEGIN
    EXECUTE p_sql;
  EXCEPTION WHEN OTHERS THEN
    GET STACKED DIAGNOSTICS v_state = RETURNED_SQLSTATE, v_detail = PG_EXCEPTION_DETAIL, v_hint = PG_EXCEPTION_HINT;
    IF v_state <> p_state OR COALESCE(v_detail, '') <> COALESCE(p_detail, '') THEN
      RAISE EXCEPTION 'expected % % for [%], got % %', p_state, p_detail, LEFT(p_sql, 120), v_state, v_detail;
    END IF;
    RETURN COALESCE(v_hint, '');
  END;
  RAISE EXCEPTION 'expected % % for [%], got no error', p_state, p_detail, LEFT(p_sql, 120);
END;
$$;

INSERT INTO public.organization (id, name) VALUES ('org_crm_dsix_a', 'Six A'), ('org_crm_dsix_b', 'Six B');
INSERT INTO public.organization_settings (organization_id) VALUES ('org_crm_dsix_a');
INSERT INTO public."user" (id) VALUES ('user_dsix_a'), ('user_dsix_b');
INSERT INTO public.user_organizations (user_id, organization_id) VALUES
  ('user_dsix_a', 'org_crm_dsix_a'), ('user_dsix_b', 'org_crm_dsix_a');

CREATE TEMP TABLE ids (k TEXT PRIMARY KEY, id UUID);

-- Pipelines: the default "Sales", an "Upsell" pipeline, a "Closed" one (closed to new deals), and B's default.
DO $$
DECLARE
  v public.pipelines;
BEGIN
  INSERT INTO ids VALUES ('sales', public.ensure_crm_default_pipeline('org_crm_dsix_a'));
  v := public.create_crm_pipeline('org_crm_dsix_a', NULL, 'Upsell', 'upsell',
    '[{"name":"Open","meaning":"lead"},{"name":"Talks","meaning":"negotiation"}]');
  INSERT INTO ids VALUES ('upsell', v.id);
  v := public.create_crm_pipeline('org_crm_dsix_a', NULL, 'Closed', 'new_business', '[{"name":"Open","meaning":"lead"}]');
  INSERT INTO ids VALUES ('closed', v.id);
  v := public.create_crm_pipeline('org_crm_dsix_a', NULL, 'Old', 'new_business', '[{"name":"Open","meaning":"lead"}]');
  INSERT INTO ids VALUES ('old', v.id);
  INSERT INTO ids VALUES ('b_sales', public.ensure_crm_default_pipeline('org_crm_dsix_b'));
END $$;

-- Company X with three people: Anna in play P1 (Sales, a play from before phase 2), Bob in play P2 (Upsell),
-- Carl in no play. Company W: Dan in play P3 (Closed pipeline). Company Y and Z for hand-made deals.
INSERT INTO public.companies (id, organization_id, name) VALUES
  ('c4620000-0000-4000-8000-000000000001', 'org_crm_dsix_a', 'Acme X'),
  ('c4620000-0000-4000-8000-000000000002', 'org_crm_dsix_a', 'West W'),
  ('c4620000-0000-4000-8000-000000000003', 'org_crm_dsix_a', 'Yew Y'),
  ('c4620000-0000-4000-8000-000000000004', 'org_crm_dsix_a', 'Zed Z'),
  ('c4620000-0000-4000-8000-000000000009', 'org_crm_dsix_b', 'B Co');
INSERT INTO public.campaigns (id, organization_id, name, deal_pipeline_id) VALUES
  ('e4620000-0000-4000-8000-000000000001', 'org_crm_dsix_a', 'P1', NULL),
  ('e4620000-0000-4000-8000-000000000002', 'org_crm_dsix_a', 'P2', (SELECT id FROM ids WHERE k = 'upsell')),
  ('e4620000-0000-4000-8000-000000000003', 'org_crm_dsix_a', 'P3', (SELECT id FROM ids WHERE k = 'closed'));
INSERT INTO public.campaign_companies (campaign_id, company_id, organization_id) VALUES
  ('e4620000-0000-4000-8000-000000000001', 'c4620000-0000-4000-8000-000000000001', 'org_crm_dsix_a'),
  ('e4620000-0000-4000-8000-000000000002', 'c4620000-0000-4000-8000-000000000001', 'org_crm_dsix_a'),
  ('e4620000-0000-4000-8000-000000000003', 'c4620000-0000-4000-8000-000000000002', 'org_crm_dsix_a');
INSERT INTO public.contacts (id, organization_id, name) VALUES
  ('a4620000-0000-4000-8000-000000000001', 'org_crm_dsix_a', 'Anna'),
  ('a4620000-0000-4000-8000-000000000002', 'org_crm_dsix_a', 'Bob'),
  ('a4620000-0000-4000-8000-000000000003', 'org_crm_dsix_a', 'Carl'),
  ('a4620000-0000-4000-8000-000000000004', 'org_crm_dsix_a', 'Dan'),
  ('a4620000-0000-4000-8000-000000000005', 'org_crm_dsix_a', 'Yara'),
  ('a4620000-0000-4000-8000-000000000009', 'org_crm_dsix_b', 'B person');
INSERT INTO public.company_contacts (organization_id, company_id, contact_id) VALUES
  ('org_crm_dsix_a', 'c4620000-0000-4000-8000-000000000001', 'a4620000-0000-4000-8000-000000000001'),
  ('org_crm_dsix_a', 'c4620000-0000-4000-8000-000000000001', 'a4620000-0000-4000-8000-000000000002'),
  ('org_crm_dsix_a', 'c4620000-0000-4000-8000-000000000001', 'a4620000-0000-4000-8000-000000000003'),
  ('org_crm_dsix_a', 'c4620000-0000-4000-8000-000000000002', 'a4620000-0000-4000-8000-000000000004'),
  ('org_crm_dsix_a', 'c4620000-0000-4000-8000-000000000003', 'a4620000-0000-4000-8000-000000000005'),
  ('org_crm_dsix_b', 'c4620000-0000-4000-8000-000000000009', 'a4620000-0000-4000-8000-000000000009');
INSERT INTO public.tasks (organization_id, contact_id, campaign_id, task_type, created_at) VALUES
  ('org_crm_dsix_a', 'a4620000-0000-4000-8000-000000000001', 'e4620000-0000-4000-8000-000000000001', 'review_draft', NOW() - INTERVAL '2 days'),
  ('org_crm_dsix_a', 'a4620000-0000-4000-8000-000000000004', 'e4620000-0000-4000-8000-000000000003', 'review_draft', NOW() - INTERVAL '2 days');
INSERT INTO public.campaign_contacts (campaign_id, contact_id, organization_id) VALUES
  ('e4620000-0000-4000-8000-000000000002', 'a4620000-0000-4000-8000-000000000002', 'org_crm_dsix_a');

-- 1. The old per-company index is gone; the per-pipeline one stays.
DO $$
BEGIN
  IF EXISTS (SELECT 1 FROM pg_indexes WHERE indexname = 'idx_deals_one_open_per_company') THEN
    RAISE EXCEPTION '1: the old index is still there';
  END IF;
  IF NOT EXISTS (SELECT 1 FROM pg_indexes WHERE indexname = 'idx_deals_one_open_per_company_pipeline') THEN
    RAISE EXCEPTION '1: the per-pipeline index is missing';
  END IF;
END $$;

-- 2. The plays: Anna's play sends to Sales (no pipeline set = the default), Bob's to Upsell, Carl has none of his own
--    and the company has two plays, so nothing is known; a play given by the caller wins.
DO $$
DECLARE
  v RECORD;
BEGIN
  SELECT * INTO v FROM public.crm_contact_play('org_crm_dsix_a', 'a4620000-0000-4000-8000-000000000001');
  IF v.campaign_id <> 'e4620000-0000-4000-8000-000000000001' OR v.pipeline_id <> (SELECT id FROM ids WHERE k = 'sales') THEN
    RAISE EXCEPTION '2: Anna %', ROW_TO_JSON(v);
  END IF;
  SELECT * INTO v FROM public.crm_contact_play('org_crm_dsix_a', 'a4620000-0000-4000-8000-000000000002');
  IF v.campaign_id <> 'e4620000-0000-4000-8000-000000000002' OR v.pipeline_id <> (SELECT id FROM ids WHERE k = 'upsell') THEN
    RAISE EXCEPTION '2: Bob %', ROW_TO_JSON(v);
  END IF;
  IF EXISTS (SELECT 1 FROM public.crm_contact_play('org_crm_dsix_a', 'a4620000-0000-4000-8000-000000000003')) THEN
    RAISE EXCEPTION '2: Carl has no play';
  END IF;
  SELECT * INTO v FROM public.crm_contact_play('org_crm_dsix_a', 'a4620000-0000-4000-8000-000000000003',
    'e4620000-0000-4000-8000-000000000002');
  IF v.pipeline_id <> (SELECT id FROM ids WHERE k = 'upsell') THEN RAISE EXCEPTION '2: given play %', ROW_TO_JSON(v); END IF;
  IF EXISTS (SELECT 1 FROM public.crm_contact_play('org_crm_dsix_b', 'a4620000-0000-4000-8000-000000000001')) THEN
    RAISE EXCEPTION '2: another workspace sees a play';
  END IF;
END $$;

-- 3. Anna and Bob reply positively: two open deals for one company, one in each pipeline (the plan's "done when").
UPDATE public.contacts SET pipeline_stage = 'LEAD', stage_updated_at = NOW() - INTERVAL '1 hour'
WHERE id = 'a4620000-0000-4000-8000-000000000001';
UPDATE public.contacts SET pipeline_stage = 'LEAD', stage_updated_at = NOW()
WHERE id = 'a4620000-0000-4000-8000-000000000002';
DO $$
DECLARE
  v_sales public.deals;
  v_up public.deals;
BEGIN
  SELECT * INTO v_sales FROM public.deals
  WHERE company_id = 'c4620000-0000-4000-8000-000000000001' AND pipeline_id = (SELECT id FROM ids WHERE k = 'sales');
  SELECT * INTO v_up FROM public.deals
  WHERE company_id = 'c4620000-0000-4000-8000-000000000001' AND pipeline_id = (SELECT id FROM ids WHERE k = 'upsell');
  IF v_sales.id IS NULL OR v_up.id IS NULL OR v_sales.closed_at IS NOT NULL OR v_up.closed_at IS NOT NULL THEN
    RAISE EXCEPTION '3: two open deals expected, got % and %', ROW_TO_JSON(v_sales), ROW_TO_JSON(v_up);
  END IF;
  IF v_sales.primary_contact_id <> 'a4620000-0000-4000-8000-000000000001'
     OR v_up.primary_contact_id <> 'a4620000-0000-4000-8000-000000000002' THEN
    RAISE EXCEPTION '3: main persons wrong';
  END IF;
  -- The company has two plays, so 350's one-play attribution leaves the source empty on both.
  IF v_up.pipeline_stage_id IS NULL OR v_up.stage <> 'LEAD' THEN RAISE EXCEPTION '3: Upsell stage %', ROW_TO_JSON(v_up); END IF;
  INSERT INTO ids VALUES ('d_sales', v_sales.id), ('d_up', v_up.id);
  UPDATE public.deals SET last_activity_at = NOW() - INTERVAL '3 days' WHERE id = v_sales.id;
  UPDATE public.deals SET last_activity_at = NOW() - INTERVAL '1 day' WHERE id = v_up.id;
END $$;

-- 4. A second open deal in the same pipeline is refused: by the index, and by create_crm_deal with the deal named.
DO $$
DECLARE
  v_hint TEXT;
  v public.deals;
BEGIN
  BEGIN
    INSERT INTO public.deals (organization_id, company_id, name, pipeline_id)
    VALUES ('org_crm_dsix_a', 'c4620000-0000-4000-8000-000000000001', 'dup', (SELECT id FROM ids WHERE k = 'sales'));
    RAISE EXCEPTION '4: a second open deal in Sales was let in';
  EXCEPTION WHEN unique_violation THEN
    NULL;
  END;
  v_hint := pg_temp.refused($q$SELECT public.create_crm_deal('org_crm_dsix_a', 'c4620000-0000-4000-8000-000000000001',
    NULL, NULL, NULL, 'dup', 'LEAD', NULL, 'USD', NULL)$q$, '23505', 'open_deal_in_pipeline');
  IF (v_hint::JSONB->>'deal_id')::UUID <> (SELECT id FROM ids WHERE k = 'd_sales') THEN RAISE EXCEPTION '4: hint %', v_hint; END IF;
  PERFORM pg_temp.refused($q$SELECT public.create_crm_deal('org_crm_dsix_a', 'c4620000-0000-4000-8000-000000000003',
    NULL, NULL, NULL, 'x', 'LEAD', NULL, 'USD', NULL, (SELECT id FROM ids WHERE k = 'b_sales'))$q$, 'P0002', 'pipeline_not_found');
  UPDATE public.pipelines SET state = 'closed_to_new', closed_to_new_at = NOW() WHERE id = (SELECT id FROM ids WHERE k = 'old');
  PERFORM pg_temp.refused($q$SELECT public.create_crm_deal('org_crm_dsix_a', 'c4620000-0000-4000-8000-000000000003',
    NULL, NULL, NULL, 'x', 'LEAD', NULL, 'USD', NULL, (SELECT id FROM ids WHERE k = 'old'))$q$, '23514', 'pipeline_not_active');
  -- A hand-made deal in a chosen pipeline, and one in the default when none is given (as before).
  v := public.create_crm_deal('org_crm_dsix_a', 'c4620000-0000-4000-8000-000000000003', 'a4620000-0000-4000-8000-000000000005',
    NULL, 'user_dsix_a', NULL, 'LEAD', 100, 'EUR', 'user_dsix_a', (SELECT id FROM ids WHERE k = 'upsell'));
  IF v.pipeline_id <> (SELECT id FROM ids WHERE k = 'upsell') OR v.name <> 'Yew Y' THEN RAISE EXCEPTION '4: %', ROW_TO_JSON(v); END IF;
  v := public.create_crm_deal('org_crm_dsix_a', 'c4620000-0000-4000-8000-000000000003', NULL,
    NULL, 'user_dsix_b', NULL, 'LEAD', NULL, 'USD', NULL);
  IF v.pipeline_id <> (SELECT id FROM ids WHERE k = 'sales') THEN RAISE EXCEPTION '4: default %', ROW_TO_JSON(v); END IF;
  -- Old ten-argument calls by name still work (PostgREST calls by name).
  IF (SELECT COUNT(*) FROM pg_proc WHERE proname = 'create_crm_deal') <> 1 THEN RAISE EXCEPTION '4: two create_crm_deal'; END IF;
END $$;

-- 5. Routing (plan 4.3): the deal person first, then the play's pipeline, then the latest activity.
DO $$
DECLARE
  v_rows TEXT[];
BEGIN
  IF public.crm_route_deal('org_crm_dsix_a', 'a4620000-0000-4000-8000-000000000001') <> (SELECT id FROM ids WHERE k = 'd_sales') THEN
    RAISE EXCEPTION '5: Anna goes to her own deal';
  END IF;
  IF public.crm_route_deal('org_crm_dsix_a', 'a4620000-0000-4000-8000-000000000002') <> (SELECT id FROM ids WHERE k = 'd_up') THEN
    RAISE EXCEPTION '5: Bob goes to his own deal';
  END IF;
  -- Carl: no deal of his, no play: the latest activity (Upsell, 1 day ago).
  IF public.crm_route_deal('org_crm_dsix_a', 'a4620000-0000-4000-8000-000000000003') <> (SELECT id FROM ids WHERE k = 'd_up') THEN
    RAISE EXCEPTION '5: Carl goes to the latest activity';
  END IF;
  -- Carl with the play P1 named: the deal of P1's pipeline.
  IF public.crm_route_deal('org_crm_dsix_a', 'a4620000-0000-4000-8000-000000000003', 'e4620000-0000-4000-8000-000000000001')
     <> (SELECT id FROM ids WHERE k = 'd_sales') THEN
    RAISE EXCEPTION '5: Carl with P1 goes to Sales';
  END IF;
  SELECT ARRAY_AGG(o.via || ':' || (o.deal_id = (SELECT id FROM ids WHERE k = 'd_sales'))::TEXT) INTO v_rows
  FROM public.crm_open_deals_for_contact('org_crm_dsix_a', 'a4620000-0000-4000-8000-000000000001') o;
  IF v_rows <> ARRAY['person:true', 'company:false'] THEN RAISE EXCEPTION '5: open deals of Anna %', v_rows; END IF;
  IF public.crm_route_deal('org_crm_dsix_b', 'a4620000-0000-4000-8000-000000000001') IS NOT NULL
     OR EXISTS (SELECT 1 FROM public.crm_open_deals_for_contact('org_crm_dsix_b', 'a4620000-0000-4000-8000-000000000001')) THEN
    RAISE EXCEPTION '5: another workspace sees a deal';
  END IF;
END $$;

-- 6. Anna books a meeting: only her deal moves.
UPDATE public.contacts SET pipeline_stage = 'APPOINTMENT_SCHEDULED', stage_updated_at = NOW()
WHERE id = 'a4620000-0000-4000-8000-000000000001';
DO $$
BEGIN
  IF (SELECT stage FROM public.deals WHERE id = (SELECT id FROM ids WHERE k = 'd_sales')) <> 'MEETING_BOOKED'
     OR (SELECT stage FROM public.deals WHERE id = (SELECT id FROM ids WHERE k = 'd_up')) <> 'LEAD' THEN
    RAISE EXCEPTION '6: the wrong deal moved: %', (SELECT JSON_AGG(JSON_BUILD_OBJECT('n', name, 'p', pipeline_id, 's', stage, 'c', closed_at)) FROM public.deals WHERE company_id = 'c4620000-0000-4000-8000-000000000001');
  END IF;
END $$;

-- 7. Activities land on the routed deal; metadata.campaign_id steers.
DO $$
DECLARE
  v_id UUID;
BEGIN
  v_id := public.record_crm_deal_activity_for_contact('org_crm_dsix_a', 'a4620000-0000-4000-8000-000000000002',
    'email_in', 'Bob wrote', 'dsix-7-bob');
  IF (SELECT deal_id FROM public.deal_activities WHERE id = v_id) <> (SELECT id FROM ids WHERE k = 'd_up') THEN
    RAISE EXCEPTION '7: Bob''s email';
  END IF;
  v_id := public.record_crm_deal_activity_for_contact('org_crm_dsix_a', 'a4620000-0000-4000-8000-000000000003',
    'email_in', 'Carl wrote', 'dsix-7-carl', '{"campaign_id":"e4620000-0000-4000-8000-000000000001"}'::JSONB);
  IF (SELECT deal_id FROM public.deal_activities WHERE id = v_id) <> (SELECT id FROM ids WHERE k = 'd_sales') THEN
    RAISE EXCEPTION '7: Carl''s email with P1';
  END IF;
END $$;

-- 8. Bob says no at Lead: his deal closes; Anna is active but on the other deal, so she does not keep it open; her
--    deal is untouched. "A reply from a person of deal B moves deal B only" (M-4).
UPDATE public.contacts SET pipeline_stage = 'NOT_INTERESTED', stage_updated_at = NOW()
WHERE id = 'a4620000-0000-4000-8000-000000000002';
DO $$
DECLARE
  v_up public.deals;
  v_sales public.deals;
BEGIN
  SELECT * INTO v_up FROM public.deals WHERE id = (SELECT id FROM ids WHERE k = 'd_up');
  SELECT * INTO v_sales FROM public.deals WHERE id = (SELECT id FROM ids WHERE k = 'd_sales');
  IF v_up.stage <> 'LOST' OR v_up.closed_by <> 'reply' OR v_up.close_reason_code <> 'reply_not_interested' THEN
    RAISE EXCEPTION '8: Bob''s deal %', ROW_TO_JSON(v_up);
  END IF;
  IF v_sales.closed_at IS NOT NULL OR v_sales.stage <> 'MEETING_BOOKED'
     OR EXISTS (SELECT 1 FROM public.deal_activities WHERE deal_id = v_sales.id AND activity_type = 'reply_no') THEN
    RAISE EXCEPTION '8: Anna''s deal was touched %', ROW_TO_JSON(v_sales);
  END IF;
END $$;

-- 9. A play whose pipeline is closed to new deals: Dan's positive reply opens the deal in the default pipeline.
UPDATE public.pipelines SET state = 'closed_to_new', closed_to_new_at = NOW() WHERE id = (SELECT id FROM ids WHERE k = 'closed');
UPDATE public.contacts SET pipeline_stage = 'LEAD', stage_updated_at = NOW()
WHERE id = 'a4620000-0000-4000-8000-000000000004';
DO $$
BEGIN
  IF (SELECT pipeline_id FROM public.deals WHERE company_id = 'c4620000-0000-4000-8000-000000000002')
     <> (SELECT id FROM ids WHERE k = 'sales') THEN
    RAISE EXCEPTION '9: Dan''s deal is not in the default pipeline';
  END IF;
END $$;

-- 10. Holds per pipeline (463). X now has: the Sales deal open at Meeting booked (Anna), the Upsell deal Lost today.
DO $$
DECLARE
  v_rows TEXT[];
  v_people UUID[];
BEGIN
  -- Filling an Upsell play: the Lost Upsell deal holds the company (same pipeline, 365 days); the open Sales deal at
  -- Meeting booked holds only its people.
  SELECT ARRAY_AGG(h.hold_reason || ':' || h.company_held::TEXT ORDER BY h.hold_reason) INTO v_rows
  FROM public.deal_hold_companies('org_crm_dsix_a', ARRAY['c4620000-0000-4000-8000-000000000001']::UUID[], NOW(),
    (SELECT id FROM ids WHERE k = 'upsell')) h;
  IF v_rows <> ARRAY['closed_deal:true', 'deal_people:false'] THEN RAISE EXCEPTION '10a: %', v_rows; END IF;
  SELECT h.held_contact_ids INTO v_people
  FROM public.deal_hold_companies('org_crm_dsix_a', ARRAY['c4620000-0000-4000-8000-000000000001']::UUID[], NOW(),
    (SELECT id FROM ids WHERE k = 'upsell')) h WHERE h.hold_reason = 'deal_people';
  IF NOT ('a4620000-0000-4000-8000-000000000001' = ANY (v_people)) THEN RAISE EXCEPTION '10a: Anna not held %', v_people; END IF;

  -- Filling a Sales play: the open Sales deal holds; the Upsell Lost deal holds everywhere for 90 days.
  SELECT ARRAY_AGG(h.hold_reason || ':' || h.company_held::TEXT || ':' || COALESCE((h.free_on::DATE - CURRENT_DATE)::TEXT, '-')
                   ORDER BY h.hold_reason) INTO v_rows
  FROM public.deal_hold_companies('org_crm_dsix_a', ARRAY['c4620000-0000-4000-8000-000000000001']::UUID[], NOW(),
    (SELECT id FROM ids WHERE k = 'sales')) h;
  IF v_rows <> ARRAY['lost_recently:true:90', 'open_deal:true:-'] THEN RAISE EXCEPTION '10b: %', v_rows; END IF;

  -- No pipeline: today's answer, both deals hold the company.
  SELECT ARRAY_AGG(h.hold_reason || ':' || h.company_held::TEXT ORDER BY h.closed_at NULLS FIRST) INTO v_rows
  FROM public.deal_hold_companies('org_crm_dsix_a', ARRAY['c4620000-0000-4000-8000-000000000001']::UUID[]) h;
  IF v_rows <> ARRAY['open_deal:true', 'closed_deal:true'] THEN RAISE EXCEPTION '10c: %', v_rows; END IF;

  -- A pipeline of another workspace is refused.
  PERFORM pg_temp.refused($q$SELECT * FROM public.deal_hold_companies('org_crm_dsix_a', NULL, NOW(),
    (SELECT id FROM ids WHERE k = 'b_sales'))$q$, 'P0002', 'pipeline_not_found');
  -- Another workspace sees nothing of A.
  IF EXISTS (SELECT 1 FROM public.deal_hold_companies('org_crm_dsix_b', ARRAY['c4620000-0000-4000-8000-000000000001']::UUID[])) THEN
    RAISE EXCEPTION '10: another workspace sees a hold';
  END IF;
END $$;

-- 10d. The Sales deal reaches Negotiation: it holds the company from every pipeline. (The projections above left
--      their person in app.crm_contact_id for this one transaction; a direct write here clears it first.)
SELECT set_config('app.crm_contact_id', '', TRUE), set_config('app.crm_actor', 'system', TRUE);
UPDATE public.deals SET stage = 'NEGOTIATION' WHERE id = (SELECT id FROM ids WHERE k = 'd_sales');
DO $$
DECLARE
  v_rows TEXT[];
BEGIN
  SELECT ARRAY_AGG(h.hold_reason || ':' || h.company_held::TEXT ORDER BY h.hold_reason) INTO v_rows
  FROM public.deal_hold_companies('org_crm_dsix_a', ARRAY['c4620000-0000-4000-8000-000000000001']::UUID[], NOW(),
    (SELECT id FROM ids WHERE k = 'upsell')) h;
  IF v_rows <> ARRAY['closed_deal:true', 'late_stage:true'] THEN RAISE EXCEPTION '10d: %', v_rows; END IF;
END $$;

-- 10e. Lost in another pipeline more than 90 days ago: no hold from Sales; within 365 days still held from Upsell.
--      Closed by age: frees at once everywhere.
UPDATE public.deals SET closed_at = NOW() - INTERVAL '100 days' WHERE id = (SELECT id FROM ids WHERE k = 'd_up');
DO $$
DECLARE
  v_rows TEXT[];
BEGIN
  SELECT ARRAY_AGG(h.hold_reason ORDER BY h.hold_reason) INTO v_rows
  FROM public.deal_hold_companies('org_crm_dsix_a', ARRAY['c4620000-0000-4000-8000-000000000001']::UUID[], NOW(),
    (SELECT id FROM ids WHERE k = 'sales')) h;
  IF v_rows <> ARRAY['open_deal'] THEN RAISE EXCEPTION '10e sales: %', v_rows; END IF;
  SELECT ARRAY_AGG(h.hold_reason ORDER BY h.hold_reason) INTO v_rows
  FROM public.deal_hold_companies('org_crm_dsix_a', ARRAY['c4620000-0000-4000-8000-000000000001']::UUID[], NOW(),
    (SELECT id FROM ids WHERE k = 'upsell')) h;
  IF v_rows <> ARRAY['closed_deal', 'late_stage'] THEN RAISE EXCEPTION '10e upsell: %', v_rows; END IF;
  INSERT INTO public.deal_activities (deal_id, organization_id, activity_type, actor, title, created_at)
  SELECT d.id, d.organization_id, 'aged_close', 'system', 'aged', d.closed_at FROM public.deals d
  WHERE d.id = (SELECT id FROM ids WHERE k = 'd_up');
  SELECT ARRAY_AGG(h.hold_reason ORDER BY h.hold_reason) INTO v_rows
  FROM public.deal_hold_companies('org_crm_dsix_a', ARRAY['c4620000-0000-4000-8000-000000000001']::UUID[], NOW(),
    (SELECT id FROM ids WHERE k = 'upsell')) h;
  IF v_rows <> ARRAY['late_stage'] THEN RAISE EXCEPTION '10e aged: %', v_rows; END IF;
END $$;

-- 10f. C38: a Won deal of an archived pipeline no longer holds; a Lost one holds 90 days, also without a pipeline.
INSERT INTO public.deals (id, organization_id, company_id, name, pipeline_id, stage, closed_at, close_reason_code) VALUES
  ('d4620000-0000-4000-8000-000000000041', 'org_crm_dsix_a', 'c4620000-0000-4000-8000-000000000004', 'Z won',
   (SELECT id FROM ids WHERE k = 'old'), 'WON', NOW(), 'price'),
  ('d4620000-0000-4000-8000-000000000042', 'org_crm_dsix_a', 'c4620000-0000-4000-8000-000000000004', 'Z lost',
   (SELECT id FROM ids WHERE k = 'old'), 'LOST', NOW(), 'price');
UPDATE public.deals SET closed_at = NOW() - INTERVAL '10 days' WHERE id = 'd4620000-0000-4000-8000-000000000041';
UPDATE public.deals SET closed_at = NOW() - INTERVAL '20 days' WHERE id = 'd4620000-0000-4000-8000-000000000042';
DO $$
DECLARE
  v_rows TEXT[];
BEGIN
  SELECT ARRAY_AGG(h.hold_reason ORDER BY h.hold_reason) INTO v_rows
  FROM public.deal_hold_companies('org_crm_dsix_a', ARRAY['c4620000-0000-4000-8000-000000000004']::UUID[]) h;
  IF v_rows <> ARRAY['closed_deal', 'closed_deal'] THEN RAISE EXCEPTION '10f before: %', v_rows; END IF;
  UPDATE public.pipelines SET state = 'archived', archived_at = NOW() WHERE id = (SELECT id FROM ids WHERE k = 'old');
  SELECT ARRAY_AGG(h.hold_reason || ':' || h.stage ORDER BY h.hold_reason) INTO v_rows
  FROM public.deal_hold_companies('org_crm_dsix_a', ARRAY['c4620000-0000-4000-8000-000000000004']::UUID[]) h;
  IF v_rows <> ARRAY['lost_recently:LOST'] THEN RAISE EXCEPTION '10f archived: %', v_rows; END IF;
  SELECT ARRAY_AGG(h.hold_reason ORDER BY h.hold_reason) INTO v_rows
  FROM public.deal_hold_companies('org_crm_dsix_a', ARRAY['c4620000-0000-4000-8000-000000000004']::UUID[], NOW(),
    (SELECT id FROM ids WHERE k = 'upsell')) h;
  IF v_rows <> ARRAY['lost_recently'] THEN RAISE EXCEPTION '10f archived, Upsell: %', v_rows; END IF;
END $$;

-- 11. Each owner once: company Y has an Upsell deal of user_dsix_a and a Sales deal of user_dsix_b (case 4). A third
--     deal of user_dsix_a in a new pipeline gives that owner one row with two deals.
DO $$
DECLARE
  v public.pipelines;
  v_rows TEXT[];
BEGIN
  v := public.create_crm_pipeline('org_crm_dsix_a', NULL, 'Renewals', 'renewal', '[{"name":"Due","meaning":"lead"}]');
  PERFORM public.create_crm_deal('org_crm_dsix_a', 'c4620000-0000-4000-8000-000000000003', NULL, NULL, 'user_dsix_a',
    'Y renewal', 'LEAD', NULL, 'USD', NULL, v.id);
  SELECT ARRAY_AGG(o.owner_user_id || ':' || CARDINALITY(o.deal_ids) ORDER BY o.owner_user_id) INTO v_rows
  FROM public.crm_company_open_deal_owners('org_crm_dsix_a', ARRAY['c4620000-0000-4000-8000-000000000003']::UUID[]) o;
  IF v_rows <> ARRAY['user_dsix_a:2', 'user_dsix_b:1'] THEN RAISE EXCEPTION '11: %', v_rows; END IF;
  IF EXISTS (SELECT 1 FROM public.crm_company_open_deal_owners('org_crm_dsix_b',
      ARRAY['c4620000-0000-4000-8000-000000000003']::UUID[])) THEN
    RAISE EXCEPTION '11: another workspace sees owners';
  END IF;
END $$;

-- 12. Rollout readiness: one open deal per company and pipeline is not a duplicate.
DO $$
DECLARE
  v JSONB := public.crm_deal_reconciliation_readiness('org_crm_dsix_a');
BEGIN
  IF (v->>'duplicate_open_deal_count')::INT <> 0 THEN RAISE EXCEPTION '12: %', v; END IF;
END $$;

-- 13. The projection never failed (its trigger keeps a failure as a row instead of raising).
DO $$
BEGIN
  IF EXISTS (SELECT 1 FROM public.crm_deal_projection_failures WHERE organization_id = 'org_crm_dsix_a') THEN
    RAISE EXCEPTION '13: projection failures %', (SELECT JSON_AGG(error_message) FROM public.crm_deal_projection_failures);
  END IF;
END $$;

-- 14. Security: the new functions are for the service role only.
DO $$
DECLARE
  v_fn TEXT;
BEGIN
  FOREACH v_fn IN ARRAY ARRAY[
    'public.crm_contact_play(text, uuid, uuid)', 'public.crm_open_deals_for_contact(text, uuid, uuid)',
    'public.crm_route_deal(text, uuid, uuid)', 'public.deal_hold_companies(text, uuid[], timestamptz, uuid)',
    'public.crm_company_open_deal_owners(text, uuid[])',
    'public.create_crm_deal(text, uuid, uuid, uuid, text, text, text, numeric, text, text, uuid)'
  ] LOOP
    IF HAS_FUNCTION_PRIVILEGE('anon', v_fn, 'EXECUTE') OR HAS_FUNCTION_PRIVILEGE('authenticated', v_fn, 'EXECUTE')
       OR NOT HAS_FUNCTION_PRIVILEGE('service_role', v_fn, 'EXECUTE') THEN
      RAISE EXCEPTION '14: grants of %', v_fn;
    END IF;
  END LOOP;
END $$;

ROLLBACK;
