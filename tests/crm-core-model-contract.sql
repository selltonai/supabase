\set ON_ERROR_STOP on

-- 459, 460 (CRM DB-4): pipelines, stages in step, lines, people, labels, currency.
-- Run with tests/run-crm-core-contract.sh. Everything below rolls back.
BEGIN;

INSERT INTO public.organization (id, name) VALUES ('org_crm_core_a', 'Core A'), ('org_crm_core_b', 'Core B');
INSERT INTO public."user" (id) VALUES ('user_core_a');
INSERT INTO public.user_organizations (user_id, organization_id) VALUES ('user_core_a', 'org_crm_core_a');
INSERT INTO public.companies (id, organization_id, name) VALUES
  ('c4590000-0000-4000-8000-000000000001', 'org_crm_core_a', 'Core One'),
  ('c4590000-0000-4000-8000-000000000002', 'org_crm_core_a', 'Core Two'),
  ('c4590000-0000-4000-8000-000000000003', 'org_crm_core_a', 'Core Three'),
  ('c4590000-0000-4000-8000-000000000009', 'org_crm_core_b', 'Core B Co');
INSERT INTO public.contacts (id, organization_id, name) VALUES
  ('a4590000-0000-4000-8000-000000000001', 'org_crm_core_a', 'Ada One'),
  ('a4590000-0000-4000-8000-000000000002', 'org_crm_core_a', 'Bo Two'),
  ('a4590000-0000-4000-8000-000000000009', 'org_crm_core_b', 'Cy Other');
INSERT INTO public.company_contacts (organization_id, company_id, contact_id) VALUES
  ('org_crm_core_a', 'c4590000-0000-4000-8000-000000000001', 'a4590000-0000-4000-8000-000000000001'),
  ('org_crm_core_a', 'c4590000-0000-4000-8000-000000000001', 'a4590000-0000-4000-8000-000000000002'),
  ('org_crm_core_b', 'c4590000-0000-4000-8000-000000000009', 'a4590000-0000-4000-8000-000000000009');

-- 1. The default pipeline: Sales, six stages with today's meanings and probabilities, once.
DO $$
DECLARE
  v_id UUID := public.ensure_crm_default_pipeline('org_crm_core_a');
  v_meanings TEXT[];
BEGIN
  IF public.ensure_crm_default_pipeline('org_crm_core_a') <> v_id THEN RAISE EXCEPTION '1: not idempotent'; END IF;
  SELECT ARRAY_AGG(meaning || ':' || probability ORDER BY position) INTO v_meanings FROM public.pipeline_stages WHERE pipeline_id = v_id;
  IF v_meanings <> ARRAY['lead:10','meeting_requested:20','meeting_booked:30','presentation:50','negotiation:70','agreement:90'] THEN
    RAISE EXCEPTION '1: stages wrong: %', v_meanings;
  END IF;
  IF (SELECT COUNT(*) FROM public.pipelines WHERE organization_id = 'org_crm_core_a') <> 1
     OR NOT (SELECT is_default AND name = 'Sales' AND kind = 'new_business' FROM public.pipelines WHERE id = v_id) THEN
    RAISE EXCEPTION '1: default pipeline wrong';
  END IF;
END $$;

-- 2. A deal made the old way (projection) lands in the default pipeline at the stage of its meaning; source play;
--    its main person has a deal_people row.
UPDATE public.contacts SET pipeline_stage = 'LEAD', stage_updated_at = NOW() WHERE id = 'a4590000-0000-4000-8000-000000000001';
DO $$
DECLARE
  v public.deals;
BEGIN
  SELECT * INTO v FROM public.deals WHERE company_id = 'c4590000-0000-4000-8000-000000000001';
  IF v.pipeline_id <> public.ensure_crm_default_pipeline('org_crm_core_a') OR v.source_kind <> 'play'
     OR (SELECT meaning FROM public.pipeline_stages WHERE id = v.pipeline_stage_id) <> 'lead' THEN
    RAISE EXCEPTION '2: projected deal wrong: %', ROW_TO_JSON(v);
  END IF;
  IF NOT EXISTS (SELECT 1 FROM public.deal_people WHERE deal_id = v.id AND contact_id = 'a4590000-0000-4000-8000-000000000001') THEN
    RAISE EXCEPTION '2: main person has no deal_people row';
  END IF;
END $$;

-- 3. Stage in step both ways: the old way (update_crm_deal stage) and the new way (pipeline_stage_id).
DO $$
DECLARE
  v_deal UUID := (SELECT id FROM public.deals WHERE company_id = 'c4590000-0000-4000-8000-000000000001');
  v public.deals;
  v_negotiation UUID;
BEGIN
  SELECT * INTO v FROM public.update_crm_deal(v_deal, 'org_crm_core_a', 'user_core_a', '{"stage":"PRESENTATION"}');
  IF (SELECT meaning FROM public.pipeline_stages WHERE id = v.pipeline_stage_id) <> 'presentation' THEN
    RAISE EXCEPTION '3: pipeline stage did not follow the stage';
  END IF;
  SELECT id INTO v_negotiation FROM public.pipeline_stages WHERE pipeline_id = v.pipeline_id AND meaning = 'negotiation';
  UPDATE public.deals SET pipeline_stage_id = v_negotiation WHERE id = v_deal RETURNING * INTO v;
  IF v.stage <> 'NEGOTIATION' THEN RAISE EXCEPTION '3: stage did not follow the pipeline stage: %', v.stage; END IF;
  IF NOT EXISTS (SELECT 1 FROM public.deal_activities WHERE deal_id = v_deal AND activity_type = 'stage_change'
                 AND metadata->>'from' = 'PRESENTATION' AND metadata->>'to' = 'NEGOTIATION') THEN
    RAISE EXCEPTION '3: the new-way move wrote no stage_change row';
  END IF;
END $$;

-- 4. A pipeline without "meeting booked": a move to MEETING_BOOKED is held at its nearest earlier stage, and
--    deals.stage follows (house rule 9). A stage of another pipeline and a pipeline of another workspace are refused.
DO $$
DECLARE
  v_short UUID;
  v_other UUID;
  v_deal UUID;
  v public.deals;
  v_detail TEXT;
BEGIN
  INSERT INTO public.pipelines (organization_id, name) VALUES ('org_crm_core_a', 'Upsell') RETURNING id INTO v_short;
  INSERT INTO public.pipeline_stages (organization_id, pipeline_id, name, meaning, position, probability) VALUES
    ('org_crm_core_a', v_short, 'New', 'lead', 0, 10),
    ('org_crm_core_a', v_short, 'Asked', 'meeting_requested', 1, 25),
    ('org_crm_core_a', v_short, 'Offer', 'negotiation', 2, 60);
  INSERT INTO public.deals (organization_id, company_id, name, stage, pipeline_id)
  VALUES ('org_crm_core_a', 'c4590000-0000-4000-8000-000000000003', 'Upsell deal', 'LEAD', v_short) RETURNING id INTO v_deal;
  UPDATE public.deals SET stage = 'MEETING_BOOKED' WHERE id = v_deal RETURNING * INTO v;
  IF v.stage <> 'MEETING_REQUESTED' OR (SELECT name FROM public.pipeline_stages WHERE id = v.pipeline_stage_id) <> 'Asked' THEN
    RAISE EXCEPTION '4: missing meaning not held at the nearest earlier stage: % %', v.stage, v.pipeline_stage_id;
  END IF;
  BEGIN
    UPDATE public.deals SET pipeline_stage_id = (SELECT id FROM public.pipeline_stages
      WHERE pipeline_id = public.ensure_crm_default_pipeline('org_crm_core_a') AND meaning = 'agreement') WHERE id = v_deal;
    RAISE EXCEPTION '4: a stage of another pipeline was accepted';
  EXCEPTION WHEN check_violation THEN
    GET STACKED DIAGNOSTICS v_detail = PG_EXCEPTION_DETAIL;
    IF v_detail <> 'stage_other_pipeline' THEN RAISE EXCEPTION '4: detail %', v_detail; END IF;
  END;
  v_other := public.ensure_crm_default_pipeline('org_crm_core_b');
  BEGIN
    UPDATE public.deals SET pipeline_id = v_other WHERE id = v_deal;
    RAISE EXCEPTION '4: a pipeline of another workspace was accepted';
  EXCEPTION WHEN check_violation THEN
    GET STACKED DIAGNOSTICS v_detail = PG_EXCEPTION_DETAIL;
    IF v_detail <> 'pipeline_other_workspace' THEN RAISE EXCEPTION '4: detail %', v_detail; END IF;
  END;
  -- Since 462 (DB-6) only the per-pipeline one-open-deal index exists.
  IF NOT EXISTS (SELECT 1 FROM pg_indexes WHERE indexname = 'idx_deals_one_open_per_company_pipeline')
     OR EXISTS (SELECT 1 FROM pg_indexes WHERE indexname = 'idx_deals_one_open_per_company') THEN
    RAISE EXCEPTION '4: the one-open-deal index is not the per-pipeline one only';
  END IF;
END $$;

-- 5. Currency: any three capitals through update_crm_deal and create_crm_deal; lower case refused; expected close.
DO $$
DECLARE
  v public.deals;
BEGIN
  SELECT * INTO v FROM public.create_crm_deal('org_crm_core_a', 'c4590000-0000-4000-8000-000000000002', NULL, NULL,
    'user_core_a', 'Yen deal', 'LEAD', 1000, 'JPY', 'user_core_a');
  IF v.currency <> 'JPY' OR v.source_kind <> 'manual' OR v.pipeline_id IS NULL THEN
    RAISE EXCEPTION '5: create_crm_deal wrong: %', ROW_TO_JSON(v);
  END IF;
  SELECT * INTO v FROM public.update_crm_deal(v.id, 'org_crm_core_a', 'user_core_a', '{"currency":"CHF","expected_close_date":"2027-03-31"}');
  IF v.currency <> 'CHF' OR v.expected_close_date <> DATE '2027-03-31' THEN RAISE EXCEPTION '5: update wrong'; END IF;
  BEGIN
    PERFORM public.update_crm_deal(v.id, 'org_crm_core_a', 'user_core_a', '{"currency":"chf"}');
    RAISE EXCEPTION '5: lower-case currency accepted';
  EXCEPTION WHEN invalid_parameter_value THEN NULL;
  END;
END $$;

-- 6. Lines: the amount is their sum; with no line left the amount stays; another workspace's offer refused.
DO $$
DECLARE
  v_deal UUID := (SELECT id FROM public.deals WHERE name = 'Yen deal');
  v_offer UUID;
  v_offer_b UUID;
BEGIN
  INSERT INTO public.offers (organization_id, name, price, currency) VALUES ('org_crm_core_a', 'Platform', 500, 'CHF') RETURNING id INTO v_offer;
  INSERT INTO public.offers (organization_id, name) VALUES ('org_crm_core_b', 'B offer') RETURNING id INTO v_offer_b;
  INSERT INTO public.deal_lines (organization_id, deal_id, offer_id, name, quantity, unit_price, discount_percent) VALUES
    ('org_crm_core_a', v_deal, v_offer, 'Platform', 2, 500, 10),
    ('org_crm_core_a', v_deal, NULL, 'Setup', 1, 250.50, 0);
  IF (SELECT amount FROM public.deals WHERE id = v_deal) <> 1150.50 THEN
    RAISE EXCEPTION '6: amount not the sum: %', (SELECT amount FROM public.deals WHERE id = v_deal);
  END IF;
  DELETE FROM public.deal_lines WHERE deal_id = v_deal;
  IF (SELECT amount FROM public.deals WHERE id = v_deal) <> 1150.50 THEN RAISE EXCEPTION '6: amount changed with no line left'; END IF;
  BEGIN
    INSERT INTO public.deal_lines (organization_id, deal_id, offer_id, name, unit_price) VALUES ('org_crm_core_a', v_deal, v_offer_b, 'X', 1);
    RAISE EXCEPTION '6: another workspace''s offer accepted';
  EXCEPTION WHEN check_violation THEN NULL;
  END;
  BEGIN
    INSERT INTO public.deal_lines (organization_id, deal_id, name, unit_price) VALUES ('org_crm_core_b', v_deal, 'X', 1);
    RAISE EXCEPTION '6: a line of another workspace accepted';
  EXCEPTION WHEN check_violation THEN NULL;
  END;
END $$;

-- 7. People and labels: a new main person gets a row; a person or a label of another workspace is refused;
--    crm_deal_has_contact reads deal_people.
DO $$
DECLARE
  v_deal UUID := (SELECT id FROM public.deals WHERE company_id = 'c4590000-0000-4000-8000-000000000001');
  v_label_b UUID;
BEGIN
  INSERT INTO public.deal_people (deal_id, organization_id, contact_id, role, added_by)
  VALUES (v_deal, 'org_crm_core_a', 'a4590000-0000-4000-8000-000000000002', 'champion', 'user');
  IF NOT public.crm_deal_has_contact(v_deal, 'a4590000-0000-4000-8000-000000000002') THEN
    RAISE EXCEPTION '7: deal_people not read by crm_deal_has_contact';
  END IF;
  BEGIN
    INSERT INTO public.deal_people (deal_id, organization_id, contact_id) VALUES (v_deal, 'org_crm_core_a', 'a4590000-0000-4000-8000-000000000009');
    RAISE EXCEPTION '7: a person of another workspace accepted';
  EXCEPTION WHEN check_violation THEN NULL;
  END;
  INSERT INTO public.deal_labels (organization_id, name) VALUES ('org_crm_core_b', 'Hot') RETURNING id INTO v_label_b;
  BEGIN
    INSERT INTO public.deal_label_links (deal_id, label_id, organization_id) VALUES (v_deal, v_label_b, 'org_crm_core_a');
    RAISE EXCEPTION '7: a label of another workspace accepted';
  EXCEPTION WHEN check_violation THEN NULL;
  END;
END $$;

-- 9. Grants and the security pattern.
DO $$
BEGIN
  IF has_table_privilege('authenticated', 'public.pipelines', 'SELECT')
     OR has_table_privilege('anon', 'public.deal_lines', 'SELECT')
     OR has_function_privilege('authenticated', 'public.ensure_crm_default_pipeline(text)', 'EXECUTE')
     OR has_function_privilege('anon', 'public.create_crm_deal(text,uuid,uuid,uuid,text,text,text,numeric,text,text,uuid)', 'EXECUTE') THEN
    RAISE EXCEPTION '9: a client role reaches a CRM core table or function';
  END IF;
  IF EXISTS (SELECT 1 FROM pg_class c JOIN pg_namespace n ON n.oid = c.relnamespace
             WHERE n.nspname = 'public' AND c.relname IN ('offers','offer_files','pipelines','pipeline_stages','pipeline_offers',
               'pipeline_materials','deal_lines','deal_people','deal_labels','deal_label_links')
               AND NOT c.relrowsecurity) THEN
    RAISE EXCEPTION '9: a new table has row level security off';
  END IF;
END $$;

SELECT 'crm core model contract passed' AS result;

ROLLBACK;
