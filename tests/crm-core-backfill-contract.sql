\set ON_ERROR_STOP on

-- 461 (CRM DB-5): the core backfill. Deals written before 460 (simulated with its trigger off and the columns nullable,
-- in this transaction only) get their pipeline, stage, source and people. Run with tests/run-crm-core-contract.sh.
-- Everything below rolls back.
BEGIN;

INSERT INTO public.organization (id, name) VALUES ('org_crm_core_a', 'Core A'), ('org_crm_core_b', 'Core B');
INSERT INTO public."user" (id) VALUES ('user_core_a');
INSERT INTO public.user_organizations (user_id, organization_id) VALUES ('user_core_a', 'org_crm_core_a');
INSERT INTO public.contacts (id, organization_id, name) VALUES
  ('a4590000-0000-4000-8000-000000000002', 'org_crm_core_a', 'Bo Two');
INSERT INTO public.companies (id, organization_id, name)
VALUES ('c4590000-0000-4000-8000-000000000009', 'org_crm_core_b', 'Core B Co');
-- A deal of another workspace, made the new way, to prove it is not touched.
INSERT INTO public.deals (organization_id, company_id, name, stage, updated_at)
VALUES ('org_crm_core_b', 'c4590000-0000-4000-8000-000000000009', 'B deal', 'LEAD', NOW() - INTERVAL '5 days');

-- 0. The migration ran the backfill and made both columns required.
DO $$
BEGIN
  IF EXISTS (SELECT 1 FROM information_schema.columns WHERE table_name = 'deals' AND column_name IN ('pipeline_id', 'source_kind')
             AND is_nullable = 'YES') THEN
    RAISE EXCEPTION '0: pipeline_id or source_kind still nullable after 461';
  END IF;
END $$;

-- 1. The backfill: deals written before 460 (simulated with its trigger off and the columns nullable, in this
--    transaction only) get their pipeline, stage, source and people; counts equal; stage and updated_at unchanged;
--    a closed deal keeps the stage it was closed from; a second run changes nothing; another workspace untouched.
ALTER TABLE public.deals ALTER COLUMN pipeline_id DROP NOT NULL, ALTER COLUMN source_kind DROP NOT NULL;
ALTER TABLE public.deals DISABLE TRIGGER trg_crm_deal_pipeline_sync;
INSERT INTO public.companies (id, organization_id, name) VALUES
  ('c4610000-0000-4000-8000-000000000001', 'org_crm_core_a', 'Old Open'),
  ('c4610000-0000-4000-8000-000000000002', 'org_crm_core_a', 'Old Lost'),
  ('c4610000-0000-4000-8000-000000000003', 'org_crm_core_a', 'Old Manual');
-- Bo has no pipeline stage, so this link projects nothing.
INSERT INTO public.company_contacts (organization_id, company_id, contact_id)
VALUES ('org_crm_core_a', 'c4610000-0000-4000-8000-000000000001', 'a4590000-0000-4000-8000-000000000002');
INSERT INTO public.deals (id, organization_id, company_id, primary_contact_id, name, stage, creation_source, updated_at) VALUES
  ('d4610000-0000-4000-8000-000000000001', 'org_crm_core_a', 'c4610000-0000-4000-8000-000000000001', 'a4590000-0000-4000-8000-000000000002', 'Old open', 'MEETING_BOOKED', 'automatic', NOW() - INTERVAL '90 days'),
  ('d4610000-0000-4000-8000-000000000002', 'org_crm_core_a', 'c4610000-0000-4000-8000-000000000002', NULL, 'Old lost', 'PRESENTATION', 'automatic', NOW() - INTERVAL '80 days'),
  ('d4610000-0000-4000-8000-000000000003', 'org_crm_core_a', 'c4610000-0000-4000-8000-000000000003', NULL, 'Old manual', 'LEAD', 'manual', NOW() - INTERVAL '70 days');
UPDATE public.deals SET stage = 'LOST' WHERE id = 'd4610000-0000-4000-8000-000000000002';
SELECT set_config('app.crm_keep_updated_at', 'on', TRUE);
UPDATE public.deals SET pipeline_id = NULL, pipeline_stage_id = NULL, source_kind = NULL
WHERE id::TEXT LIKE 'd4610000%';
SELECT set_config('app.crm_keep_updated_at', '', TRUE);
DELETE FROM public.deal_people WHERE deal_id::TEXT LIKE 'd4610000%';
ALTER TABLE public.deals ENABLE TRIGGER trg_crm_deal_pipeline_sync;
DELETE FROM public.crm_backfill_progress;

DO $$
DECLARE
  v_before BIGINT := (SELECT COUNT(*) FROM public.deals);
  v_out JSONB;
  v_open public.deals;
  v_lost public.deals;
  v_manual public.deals;
  v_b_updated TIMESTAMPTZ := (SELECT MAX(updated_at) FROM public.deals WHERE organization_id = 'org_crm_core_b');
BEGIN
  v_out := public.crm_backfill_core('org_crm_core_a', 2);
  IF (SELECT COUNT(*) FROM public.deals) <> v_before THEN RAISE EXCEPTION '8: deal count changed'; END IF;
  IF (v_out->>'deals_updated')::INT <> 3 THEN RAISE EXCEPTION '8: expected 3 deals updated: %', v_out; END IF;
  SELECT * INTO v_open FROM public.deals WHERE id = 'd4610000-0000-4000-8000-000000000001';
  SELECT * INTO v_lost FROM public.deals WHERE id = 'd4610000-0000-4000-8000-000000000002';
  SELECT * INTO v_manual FROM public.deals WHERE id = 'd4610000-0000-4000-8000-000000000003';
  IF v_open.pipeline_id IS NULL OR v_open.stage <> 'MEETING_BOOKED'
     OR (SELECT meaning FROM public.pipeline_stages WHERE id = v_open.pipeline_stage_id) <> 'meeting_booked'
     OR v_open.source_kind <> 'play' OR v_open.updated_at > NOW() - INTERVAL '89 days' THEN
    RAISE EXCEPTION '8: open deal wrong: %', ROW_TO_JSON(v_open);
  END IF;
  IF v_lost.stage <> 'LOST' OR (SELECT meaning FROM public.pipeline_stages WHERE id = v_lost.pipeline_stage_id) <> 'presentation' THEN
    RAISE EXCEPTION '8: lost deal did not keep the stage it was closed from: %', ROW_TO_JSON(v_lost);
  END IF;
  IF v_manual.source_kind <> 'manual' THEN RAISE EXCEPTION '8: manual deal source wrong'; END IF;
  IF NOT EXISTS (SELECT 1 FROM public.deal_people WHERE deal_id = v_open.id AND contact_id = 'a4590000-0000-4000-8000-000000000002') THEN
    RAISE EXCEPTION '8: backfill made no deal_people row';
  END IF;
  IF EXISTS (SELECT 1 FROM public.deal_activities WHERE deal_id::TEXT LIKE 'd4610000%' AND activity_type = 'stage_change'
             AND created_at > NOW() - INTERVAL '1 second' AND metadata->>'to' <> 'LOST') THEN
    RAISE EXCEPTION '8: the backfill wrote a stage change';
  END IF;
  -- A second run changes nothing.
  v_out := public.crm_backfill_core('org_crm_core_a', 2);
  IF NOT COALESCE((v_out->>'already_done')::BOOLEAN, FALSE) THEN RAISE EXCEPTION '8: second run did work: %', v_out; END IF;
  -- Another workspace untouched; an unknown workspace refused.
  IF (SELECT MAX(updated_at) FROM public.deals WHERE organization_id = 'org_crm_core_b') IS DISTINCT FROM v_b_updated THEN
    RAISE EXCEPTION '8: another workspace was touched';
  END IF;
  BEGIN
    PERFORM public.crm_backfill_core('org_does_not_exist');
    RAISE EXCEPTION '8: unknown workspace accepted';
  EXCEPTION WHEN no_data_found THEN NULL;
  END;
END $$;


-- 9. Grants.
DO $$
BEGIN
  IF has_table_privilege('authenticated', 'public.crm_backfill_progress', 'SELECT')
     OR has_function_privilege('authenticated', 'public.crm_backfill_core(text,integer)', 'EXECUTE')
     OR has_function_privilege('anon', 'public.crm_backfill_core_all(integer)', 'EXECUTE') THEN
    RAISE EXCEPTION '9: a client role reaches the backfill';
  END IF;
  IF NOT (SELECT relrowsecurity FROM pg_class WHERE relname = 'crm_backfill_progress') THEN
    RAISE EXCEPTION '9: crm_backfill_progress has row level security off';
  END IF;
END $$;

SELECT 'crm core backfill contract passed' AS result;

ROLLBACK;
