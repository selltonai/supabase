\set ON_ERROR_STOP on

-- 561 (reply lane 4, decision 8): a no from Meeting booked on keeps the person's stage; the deal still gets its
-- reply_no row (decide, or outside) and nothing closes. Everything below rolls back.
BEGIN;

\ir ../migrations/next-release/561_crm-reply-no-keep-stage.sql
\ir ../migrations/next-release/561_crm-reply-no-keep-stage.sql

INSERT INTO public.organization (id, name) VALUES ('org_crm_keep', 'Keep');
INSERT INTO public.companies (id, organization_id, name) VALUES
  ('c5610000-0000-4000-8000-000000000001', 'org_crm_keep', 'Booked Co'),
  ('c5610000-0000-4000-8000-000000000002', 'org_crm_keep', 'No Deal Co');
INSERT INTO public.campaigns (id, organization_id, name) VALUES
  ('e5610000-0000-4000-8000-000000000001', 'org_crm_keep', 'Play 1');
INSERT INTO public.campaign_companies (campaign_id, company_id, organization_id) VALUES
  ('e5610000-0000-4000-8000-000000000001', 'c5610000-0000-4000-8000-000000000001', 'org_crm_keep');
INSERT INTO public.contacts (id, organization_id, name) VALUES
  ('a5610000-0000-4000-8000-000000000001', 'org_crm_keep', 'Anna Booked'),
  ('b5610000-0000-4000-8000-000000000001', 'org_crm_keep', 'Ben Outside'),
  ('a5610000-0000-4000-8000-000000000002', 'org_crm_keep', 'Nina No Deal');
INSERT INTO public.company_contacts (organization_id, company_id, contact_id) VALUES
  ('org_crm_keep', 'c5610000-0000-4000-8000-000000000001', 'a5610000-0000-4000-8000-000000000001'),
  ('org_crm_keep', 'c5610000-0000-4000-8000-000000000001', 'b5610000-0000-4000-8000-000000000001'),
  ('org_crm_keep', 'c5610000-0000-4000-8000-000000000002', 'a5610000-0000-4000-8000-000000000002');

-- Anna books a meeting: the projection opens the deal and moves it to Meeting booked.
UPDATE public.contacts SET pipeline_stage = 'LEAD', stage_updated_at = NOW() WHERE id = 'a5610000-0000-4000-8000-000000000001';
UPDATE public.contacts SET pipeline_stage = 'APPOINTMENT_SCHEDULED', stage_updated_at = NOW()
WHERE id = 'a5610000-0000-4000-8000-000000000001';
UPDATE public.contacts SET pipeline_stage = 'PROSPECT' WHERE id = 'a5610000-0000-4000-8000-000000000002';

-- Case 1: Anna says no, her stage is kept: one decide row, the deal open and unchanged, the words on the row.
DO $$
DECLARE
  v_before public.deals;
  v_after public.deals;
  v_out JSONB;
BEGIN
  SELECT * INTO v_before FROM public.deals WHERE company_id = 'c5610000-0000-4000-8000-000000000001' AND closed_at IS NULL;
  IF v_before.id IS NULL THEN
    RAISE EXCEPTION 'setup: no open deal for the booked company';
  END IF;
  v_out := public.crm_deal_reply_no_keep_stage('org_crm_keep', 'a5610000-0000-4000-8000-000000000001',
    'We decided not to go ahead.', 'e5610000-0000-4000-8000-000000000001');
  IF v_out->>'outcome' <> 'decide' OR NOT (v_out->>'needs_decision')::BOOLEAN
     OR (v_out->>'deal_id')::UUID <> v_before.id THEN
    RAISE EXCEPTION 'case 1: answer wrong: %', v_out;
  END IF;
  SELECT * INTO v_after FROM public.deals WHERE id = v_before.id;
  IF v_after.closed_at IS NOT NULL OR v_after.stage <> v_before.stage
     OR v_after.primary_contact_id IS DISTINCT FROM v_before.primary_contact_id
     OR v_after.owner_user_id IS DISTINCT FROM v_before.owner_user_id THEN
    RAISE EXCEPTION 'case 1: the deal changed: % -> %', ROW_TO_JSON(v_before), ROW_TO_JSON(v_after);
  END IF;
  IF (SELECT pipeline_stage FROM public.contacts WHERE id = 'a5610000-0000-4000-8000-000000000001') <> 'APPOINTMENT_SCHEDULED' THEN
    RAISE EXCEPTION 'case 1: the person''s stage changed';
  END IF;
  IF (SELECT COUNT(*) FROM public.deal_activities WHERE deal_id = v_before.id AND activity_type = 'reply_no'
        AND (metadata->>'needs_decision')::BOOLEAN AND (metadata->>'stage_kept')::BOOLEAN
        AND metadata->>'reply_excerpt' = 'We decided not to go ahead.') <> 1 THEN
    RAISE EXCEPTION 'case 1: expected one decide row with the words';
  END IF;
  -- A second delivery writes no second row and answers the same.
  v_out := public.crm_deal_reply_no_keep_stage('org_crm_keep', 'a5610000-0000-4000-8000-000000000001',
    'We decided not to go ahead.', NULL);
  IF v_out->>'outcome' <> 'decide'
     OR (SELECT COUNT(*) FROM public.deal_activities WHERE deal_id = v_before.id AND activity_type = 'reply_no') <> 1 THEN
    RAISE EXCEPTION 'case 1: second call not idempotent: %', v_out;
  END IF;
END $$;

-- Case 2: a colleague neither on the deal nor in its play: the outside row, no decision.
DO $$
DECLARE
  v_out JSONB;
BEGIN
  v_out := public.crm_deal_reply_no_keep_stage('org_crm_keep', 'b5610000-0000-4000-8000-000000000001', 'No.', NULL);
  IF v_out->>'outcome' <> 'outside' OR (v_out->>'needs_decision')::BOOLEAN THEN
    RAISE EXCEPTION 'case 2: answer wrong: %', v_out;
  END IF;
END $$;

-- Case 3: no open deal at the company, an unknown person, another workspace: none, nothing written.
DO $$
DECLARE
  v_rows BIGINT := (SELECT COUNT(*) FROM public.deal_activities);
BEGIN
  IF public.crm_deal_reply_no_keep_stage('org_crm_keep', 'a5610000-0000-4000-8000-000000000002', 'No.', NULL)->>'outcome' <> 'none'
     OR public.crm_deal_reply_no_keep_stage('org_crm_keep', 'f5610000-0000-4000-8000-000000000009', 'No.', NULL)->>'outcome' <> 'none'
     OR public.crm_deal_reply_no_keep_stage('org_other', 'a5610000-0000-4000-8000-000000000001', 'No.', NULL)->>'outcome' <> 'none' THEN
    RAISE EXCEPTION 'case 3: expected none';
  END IF;
  IF (SELECT COUNT(*) FROM public.deal_activities) <> v_rows THEN
    RAISE EXCEPTION 'case 3: a row was written';
  END IF;
END $$;

-- Case 4: required arguments.
DO $$
BEGIN
  BEGIN
    PERFORM public.crm_deal_reply_no_keep_stage(NULL, 'a5610000-0000-4000-8000-000000000001', 'No.', NULL);
    RAISE EXCEPTION 'case 4: a missing workspace was accepted';
  EXCEPTION WHEN SQLSTATE '22023' THEN
    NULL;
  END;
END $$;

-- Rollback drops it.
\ir ../migrations/next-release/rollback/561_crm-reply-no-keep-stage.rollback.sql
DO $$
BEGIN
  IF EXISTS (SELECT 1 FROM pg_proc WHERE proname = 'crm_deal_reply_no_keep_stage') THEN
    RAISE EXCEPTION 'the rollback must drop crm_deal_reply_no_keep_stage';
  END IF;
END $$;

ROLLBACK;
