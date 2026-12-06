\set ON_ERROR_STOP on

-- 472: an import link (app.crm_link_quiet = on) never opens a deal; every other link projects as in 350.
-- Run with tests/run-crm-quiet-link-contract.sh. Everything below rolls back.
BEGIN;

INSERT INTO public.organization (id, name) VALUES ('org_crm_quiet', 'Quiet');
INSERT INTO public.companies (id, organization_id, name) VALUES
  ('c4720000-0000-4000-8000-000000000001', 'org_crm_quiet', 'Old Co'),
  ('c4720000-0000-4000-8000-000000000002', 'org_crm_quiet', 'Imported Co'),
  ('c4720000-0000-4000-8000-000000000003', 'org_crm_quiet', 'Hand Co');
INSERT INTO public.contacts (id, organization_id, name, pipeline_stage, stage_updated_at)
VALUES ('a4720000-0000-4000-8000-000000000001', 'org_crm_quiet', 'Lena Lead', 'LEAD', NOW() - INTERVAL '2 days');

-- 1. A link as today (no switch): the person's stage projects a deal on Old Co.
INSERT INTO public.company_contacts (organization_id, company_id, contact_id, created_at)
VALUES ('org_crm_quiet', 'c4720000-0000-4000-8000-000000000001', 'a4720000-0000-4000-8000-000000000001', NOW() - INTERVAL '2 days');
DO $$
BEGIN
  IF (SELECT COUNT(*) FROM public.deals WHERE company_id = 'c4720000-0000-4000-8000-000000000001' AND closed_at IS NULL) <> 1 THEN
    RAISE EXCEPTION '1: a normal link did not project a deal';
  END IF;
END $$;

-- 2. An import link (the switch on, as crm_link_company_contacts sets it): no deal on the imported company.
SELECT set_config('app.crm_link_quiet', 'on', TRUE);
INSERT INTO public.company_contacts (organization_id, company_id, contact_id, created_at)
VALUES ('org_crm_quiet', 'c4720000-0000-4000-8000-000000000002', 'a4720000-0000-4000-8000-000000000001', NOW() - INTERVAL '1 day');
DO $$
BEGIN
  IF EXISTS (SELECT 1 FROM public.deals WHERE company_id = 'c4720000-0000-4000-8000-000000000002') THEN
    RAISE EXCEPTION '2: an import link opened a deal';
  END IF;
  IF EXISTS (SELECT 1 FROM public.crm_deal_projection_failures WHERE organization_id = 'org_crm_quiet') THEN
    RAISE EXCEPTION '2: the quiet link logged a projection failure';
  END IF;
  IF (SELECT COUNT(*) FROM public.company_contacts WHERE contact_id = 'a4720000-0000-4000-8000-000000000001') <> 2 THEN
    RAISE EXCEPTION '2: the quiet link was not written';
  END IF;
END $$;

-- 3. The switch off again: a later link projects as in 350 (the newest link is the person's company).
SELECT set_config('app.crm_link_quiet', '', TRUE);
INSERT INTO public.company_contacts (organization_id, company_id, contact_id)
VALUES ('org_crm_quiet', 'c4720000-0000-4000-8000-000000000003', 'a4720000-0000-4000-8000-000000000001');
DO $$
BEGIN
  IF (SELECT COUNT(*) FROM public.deals WHERE company_id = 'c4720000-0000-4000-8000-000000000003' AND closed_at IS NULL) <> 1 THEN
    RAISE EXCEPTION '3: a link without the switch did not project as before';
  END IF;
END $$;

-- 4. The contact stage trigger is not touched by the switch: a stage change still moves the open deal.
SELECT set_config('app.crm_link_quiet', 'on', TRUE);
UPDATE public.contacts SET pipeline_stage = 'APPOINTMENT_REQUESTED', stage_updated_at = NOW()
WHERE id = 'a4720000-0000-4000-8000-000000000001';
DO $$
BEGIN
  IF NOT EXISTS (SELECT 1 FROM public.deals WHERE organization_id = 'org_crm_quiet' AND stage = 'MEETING_REQUESTED') THEN
    RAISE EXCEPTION '4: the switch silenced the contact stage projection';
  END IF;
  IF has_function_privilege('authenticated', 'public.sync_crm_deal_from_company_contact()', 'EXECUTE') THEN
    RAISE EXCEPTION '4: authenticated can execute the trigger function';
  END IF;
END $$;

SELECT 'crm quiet company link contract passed' AS result;

ROLLBACK;
