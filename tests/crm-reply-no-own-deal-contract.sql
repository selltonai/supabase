\set ON_ERROR_STOP on

-- 457 (CRM DB-2): a no only closes its own deal (C1, C2, C8). One case per branch of the rule.
-- Run with tests/run-crm-core-contract.sh. Everything below rolls back.
BEGIN;

INSERT INTO public.organization (id, name) VALUES ('org_crm_no_a', 'No A'), ('org_crm_no_b', 'No B');

-- Seven companies, each with its own play so the deal is attributed to it.
INSERT INTO public.companies (id, organization_id, name)
SELECT ('c4570000-0000-4000-8000-00000000000' || n)::UUID, 'org_crm_no_a', 'Company ' || n FROM generate_series(1, 7) n;
INSERT INTO public.campaigns (id, organization_id, name)
SELECT ('e4570000-0000-4000-8000-00000000000' || n)::UUID, 'org_crm_no_a', 'Play ' || n FROM generate_series(1, 7) n;
INSERT INTO public.campaigns (id, organization_id, name)
VALUES ('e4570000-0000-4000-8000-000000000099', 'org_crm_no_a', 'Another play');
INSERT INTO public.campaign_companies (campaign_id, company_id, organization_id)
SELECT ('e4570000-0000-4000-8000-00000000000' || n)::UUID, ('c4570000-0000-4000-8000-00000000000' || n)::UUID, 'org_crm_no_a'
FROM generate_series(1, 7) n;

-- People: a<n> is the person whose reply made the deal; the others come later. All linked to their company.
INSERT INTO public.contacts (id, organization_id, name) VALUES
  ('a4570000-0000-4000-8000-000000000001', 'org_crm_no_a', 'Anna One'),
  ('a4570000-0000-4000-8000-000000000002', 'org_crm_no_a', 'Anna Two'),
  ('b4570000-0000-4000-8000-000000000002', 'org_crm_no_a', 'Ben Outside'),
  ('a4570000-0000-4000-8000-000000000003', 'org_crm_no_a', 'Anna Three'),
  ('a4570000-0000-4000-8000-000000000004', 'org_crm_no_a', 'Anna Four'),
  ('b4570000-0000-4000-8000-000000000004', 'org_crm_no_a', 'Carl Same Play'),
  ('a4570000-0000-4000-8000-000000000005', 'org_crm_no_a', 'Anna Five'),
  ('b4570000-0000-4000-8000-000000000005', 'org_crm_no_a', 'Dora Deal Task'),
  ('a4570000-0000-4000-8000-000000000006', 'org_crm_no_a', 'Anna Six'),
  ('b4570000-0000-4000-8000-000000000006', 'org_crm_no_a', 'Fred Active'),
  ('a4570000-0000-4000-8000-000000000007', 'org_crm_no_a', 'Anna Seven');
INSERT INTO public.company_contacts (organization_id, company_id, contact_id)
SELECT 'org_crm_no_a', ('c4570000-0000-4000-8000-00000000000' || RIGHT(id::TEXT, 1))::UUID, id FROM public.contacts
WHERE organization_id = 'org_crm_no_a';

-- Each a<n> replies positively: the projection opens one deal per company at LEAD, attributed to its play.
UPDATE public.contacts SET pipeline_stage = 'LEAD', stage_updated_at = NOW()
WHERE id::TEXT LIKE 'a4570000%';
UPDATE public.contacts SET pipeline_stage = 'LEAD', stage_updated_at = NOW()
WHERE id = 'b4570000-0000-4000-8000-000000000006';

DO $$
BEGIN
  IF (SELECT COUNT(*) FROM public.deals WHERE organization_id = 'org_crm_no_a' AND stage = 'LEAD'
        AND source_campaign_id IS NOT NULL AND closed_at IS NULL) <> 7 THEN
    RAISE EXCEPTION 'setup: expected 7 open LEAD deals attributed to their play';
  END IF;
END $$;

-- The deal people of 2, 4 and 5 are made inactive (a stage that maps to no deal stage), so only the rule decides.
UPDATE public.contacts SET pipeline_stage = 'PROSPECT'
WHERE id IN ('a4570000-0000-4000-8000-000000000002', 'a4570000-0000-4000-8000-000000000004', 'a4570000-0000-4000-8000-000000000005');

-- Case 1, deal person at Lead, nobody else active: the deal closes as a reply close; the details put the words on it.
UPDATE public.contacts SET pipeline_stage = 'NOT_INTERESTED', stage_updated_at = NOW()
WHERE id = 'a4570000-0000-4000-8000-000000000001';
DO $$
DECLARE
  v_deal public.deals;
  v_out JSONB;
BEGIN
  SELECT * INTO v_deal FROM public.deals WHERE company_id = 'c4570000-0000-4000-8000-000000000001';
  IF v_deal.stage <> 'LOST' OR v_deal.closed_by <> 'reply' OR v_deal.close_reason_code <> 'reply_not_interested'
     OR v_deal.close_contact_id <> 'a4570000-0000-4000-8000-000000000001' OR v_deal.close_reason_id IS NULL THEN
    RAISE EXCEPTION 'case 1: reply close wrong: %', ROW_TO_JSON(v_deal);
  END IF;
  v_out := public.crm_deal_reply_no_details('org_crm_no_a', 'a4570000-0000-4000-8000-000000000001',
    'Thanks, but we are not interested this year.', 'e4570000-0000-4000-8000-000000000001');
  IF v_out->>'outcome' <> 'closed' OR (v_out->>'needs_decision')::BOOLEAN THEN
    RAISE EXCEPTION 'case 1: details answer wrong: %', v_out;
  END IF;
  IF (SELECT close_reason_text FROM public.deals WHERE id = v_deal.id) <> 'Thanks, but we are not interested this year.' THEN
    RAISE EXCEPTION 'case 1: reply text not on the close';
  END IF;
  IF NOT EXISTS (SELECT 1 FROM public.deal_activities WHERE deal_id = v_deal.id AND activity_type = 'stage_change'
                 AND metadata->>'closed_by' = 'reply' AND metadata->>'reply_excerpt' IS NOT NULL) THEN
    RAISE EXCEPTION 'case 1: stage_change row lacks the reply close';
  END IF;
  -- Idempotent.
  v_out := public.crm_deal_reply_no_details('org_crm_no_a', 'a4570000-0000-4000-8000-000000000001',
    'Thanks, but we are not interested this year.', NULL);
  IF v_out->>'outcome' <> 'closed' THEN RAISE EXCEPTION 'case 1: second details call changed the answer'; END IF;
END $$;

-- Case 2, a person outside the deal and outside its play (in another play) says no, nobody else active:
-- the deal stays open and unchanged, one reply_no row {outside_deal}, no decision.
INSERT INTO public.campaign_contacts (campaign_id, contact_id, organization_id)
VALUES ('e4570000-0000-4000-8000-000000000099', 'b4570000-0000-4000-8000-000000000002', 'org_crm_no_a');
UPDATE public.contacts SET pipeline_stage = 'NOT_INTERESTED', stage_updated_at = NOW()
WHERE id = 'b4570000-0000-4000-8000-000000000002';
DO $$
DECLARE
  v_deal public.deals;
  v_out JSONB;
BEGIN
  SELECT * INTO v_deal FROM public.deals WHERE company_id = 'c4570000-0000-4000-8000-000000000002';
  IF v_deal.stage <> 'LEAD' OR v_deal.closed_at IS NOT NULL OR v_deal.primary_contact_id <> 'a4570000-0000-4000-8000-000000000002' THEN
    RAISE EXCEPTION 'case 2: an outside no changed the deal: %', ROW_TO_JSON(v_deal);
  END IF;
  IF NOT EXISTS (SELECT 1 FROM public.deal_activities WHERE deal_id = v_deal.id AND activity_type = 'reply_no'
                 AND (metadata->>'outside_deal')::BOOLEAN AND title = 'Ben Outside said no') THEN
    RAISE EXCEPTION 'case 2: no outside reply_no row';
  END IF;
  v_out := public.crm_deal_reply_no_details('org_crm_no_a', 'b4570000-0000-4000-8000-000000000002', 'Not for us.',
    'e4570000-0000-4000-8000-000000000099');
  IF v_out->>'outcome' <> 'outside' OR (v_out->>'needs_decision')::BOOLEAN THEN
    RAISE EXCEPTION 'case 2: details answer wrong: %', v_out;
  END IF;
END $$;

-- Case 3, the deal person at Meeting booked says no: the deal stays open; reply_no {needs_decision}; details say decide.
UPDATE public.contacts SET pipeline_stage = 'APPOINTMENT_SCHEDULED', stage_updated_at = NOW()
WHERE id = 'a4570000-0000-4000-8000-000000000003';
UPDATE public.contacts SET pipeline_stage = 'NOT_INTERESTED', stage_updated_at = NOW()
WHERE id = 'a4570000-0000-4000-8000-000000000003';
DO $$
DECLARE
  v_deal public.deals;
  v_out JSONB;
BEGIN
  SELECT * INTO v_deal FROM public.deals WHERE company_id = 'c4570000-0000-4000-8000-000000000003';
  IF v_deal.stage <> 'MEETING_BOOKED' OR v_deal.closed_at IS NOT NULL THEN
    RAISE EXCEPTION 'case 3: automation closed a deal at Meeting booked: %', ROW_TO_JSON(v_deal);
  END IF;
  v_out := public.crm_deal_reply_no_details('org_crm_no_a', 'a4570000-0000-4000-8000-000000000003', 'We decided against it.');
  IF v_out->>'outcome' <> 'decide' OR NOT (v_out->>'needs_decision')::BOOLEAN OR v_out->>'deal_id' <> v_deal.id::TEXT THEN
    RAISE EXCEPTION 'case 3: details answer wrong: %', v_out;
  END IF;
  IF NOT EXISTS (SELECT 1 FROM public.deal_activities WHERE deal_id = v_deal.id AND activity_type = 'reply_no'
                 AND (metadata->>'needs_decision')::BOOLEAN AND metadata->>'reply_excerpt' = 'We decided against it.') THEN
    RAISE EXCEPTION 'case 3: reply_no row lacks needs_decision or the excerpt';
  END IF;
END $$;

-- Case 4, a person of the deal's own play (a task of that play), not a deal person, nobody else active: closes.
INSERT INTO public.tasks (organization_id, contact_id, campaign_id, task_type, title)
VALUES ('org_crm_no_a', 'b4570000-0000-4000-8000-000000000004', 'e4570000-0000-4000-8000-000000000004', 'review_draft', 'Email 1');
UPDATE public.contacts SET pipeline_stage = 'CLOSED_LOST', stage_updated_at = NOW()
WHERE id = 'b4570000-0000-4000-8000-000000000004';
DO $$
BEGIN
  -- 2026-12-06 (Borce OK): plan F2, a no hands the deal to the next person on it; never an outside contact.
  -- Anna Four (stage PROSPECT, no final no) is still on the deal, so the play person's no keeps it open with her.
  IF (SELECT stage FROM public.deals WHERE company_id = 'c4570000-0000-4000-8000-000000000004') <> 'LEAD'
     OR (SELECT closed_at FROM public.deals WHERE company_id = 'c4570000-0000-4000-8000-000000000004') IS NOT NULL
     OR (SELECT primary_contact_id FROM public.deals WHERE company_id = 'c4570000-0000-4000-8000-000000000004')
        <> 'a4570000-0000-4000-8000-000000000004' THEN
    RAISE EXCEPTION 'case 4: a no in the deal''s own play closed the deal while a deal person is left';
  END IF;
  -- 2026-12-06 (Borce OK): plan F2, a no hands the deal to the next person on it; never an outside contact.
  IF (SELECT close_reason_code FROM public.deals WHERE company_id = 'c4570000-0000-4000-8000-000000000004') IS NOT NULL THEN
    RAISE EXCEPTION 'case 4: an open deal carries a close reason';
  END IF;
END $$;

-- Case 5, a deal person through a task of the deal, nobody else active: closes.
INSERT INTO public.tasks (organization_id, contact_id, deal_id, task_type, title)
SELECT 'org_crm_no_a', 'b4570000-0000-4000-8000-000000000005', d.id, 'nurture_reminder', 'Follow-up'
FROM public.deals d WHERE d.company_id = 'c4570000-0000-4000-8000-000000000005';
DO $$
BEGIN
  IF NOT public.crm_deal_has_contact(
      (SELECT id FROM public.deals WHERE company_id = 'c4570000-0000-4000-8000-000000000005'),
      'b4570000-0000-4000-8000-000000000005') THEN
    RAISE EXCEPTION 'case 5: a person on a task of the deal is not a deal person';
  END IF;
  IF public.crm_deal_has_contact(
      (SELECT id FROM public.deals WHERE company_id = 'c4570000-0000-4000-8000-000000000002'),
      'b4570000-0000-4000-8000-000000000002') THEN
    RAISE EXCEPTION 'case 5: an outside person counts as a deal person';
  END IF;
END $$;
UPDATE public.contacts SET pipeline_stage = 'NOT_INTERESTED', stage_updated_at = NOW()
WHERE id = 'b4570000-0000-4000-8000-000000000005';
DO $$
BEGIN
  -- 2026-12-06 (Borce OK): plan F2, a no hands the deal to the next person on it; never an outside contact.
  -- Anna Five (stage PROSPECT, no final no) is still on the deal: it stays open with her as the main person.
  IF (SELECT stage FROM public.deals WHERE company_id = 'c4570000-0000-4000-8000-000000000005') <> 'LEAD'
     OR (SELECT primary_contact_id FROM public.deals WHERE company_id = 'c4570000-0000-4000-8000-000000000005')
        <> 'a4570000-0000-4000-8000-000000000005' THEN
    RAISE EXCEPTION 'case 5: a no closed the deal while a deal person is left';
  END IF;
END $$;

-- Case 6, the main person says no at Lead while another person is active: stays open, main person swapped, a row.
UPDATE public.contacts SET pipeline_stage = 'NOT_INTERESTED', stage_updated_at = NOW()
WHERE id = 'a4570000-0000-4000-8000-000000000006';
DO $$
DECLARE
  v_deal public.deals;
BEGIN
  SELECT * INTO v_deal FROM public.deals WHERE company_id = 'c4570000-0000-4000-8000-000000000006';
  -- 2026-12-06 (Borce OK): plan F2, a no hands the deal to the next person on it; never an outside contact.
  -- Fred is active at the company but not on the deal, and nobody else is on it: the deal closes Lost, no swap.
  IF v_deal.stage <> 'LOST' OR v_deal.closed_at IS NULL
     OR v_deal.primary_contact_id <> 'a4570000-0000-4000-8000-000000000006' THEN
    RAISE EXCEPTION 'case 6: deal not closed, or an outside contact became the main person: %', ROW_TO_JSON(v_deal);
  END IF;
  -- 2026-12-06 (Borce OK): plan F2, a no hands the deal to the next person on it; never an outside contact.
  IF EXISTS (SELECT 1 FROM public.deal_people WHERE deal_id = v_deal.id AND contact_id = 'b4570000-0000-4000-8000-000000000006') THEN
    RAISE EXCEPTION 'case 6: the outside contact joined the deal';
  END IF;
END $$;

-- Case 7, CLOSED_WON on a person never closes the deal as Won (C8).
UPDATE public.contacts SET pipeline_stage = 'CLOSED_WON', stage_updated_at = NOW()
WHERE id = 'a4570000-0000-4000-8000-000000000007';
DO $$
BEGIN
  IF (SELECT stage FROM public.deals WHERE company_id = 'c4570000-0000-4000-8000-000000000007') <> 'LEAD' THEN
    RAISE EXCEPTION 'case 7: CLOSED_WON on a person moved the deal';
  END IF;
END $$;

-- Case 8, forward projection is unchanged: Lead to Meeting requested still advances the deal.
UPDATE public.contacts SET pipeline_stage = 'APPOINTMENT_REQUESTED', stage_updated_at = NOW()
WHERE id = 'a4570000-0000-4000-8000-000000000007';
DO $$
BEGIN
  IF (SELECT stage FROM public.deals WHERE company_id = 'c4570000-0000-4000-8000-000000000007') <> 'MEETING_REQUESTED' THEN
    RAISE EXCEPTION 'case 8: forward projection changed';
  END IF;
  IF EXISTS (SELECT 1 FROM public.crm_deal_projection_failures WHERE organization_id = 'org_crm_no_a') THEN
    RAISE EXCEPTION 'case 8: the projection logged a failure: %',
      (SELECT error_message FROM public.crm_deal_projection_failures WHERE organization_id = 'org_crm_no_a' LIMIT 1);
  END IF;
END $$;

-- Case 9, workspace isolation and grants.
DO $$
DECLARE
  v_out JSONB;
BEGIN
  v_out := public.crm_deal_reply_no_details('org_crm_no_b', 'a4570000-0000-4000-8000-000000000003', 'x');
  IF v_out->>'outcome' <> 'none' OR v_out->>'deal_id' IS NOT NULL THEN
    RAISE EXCEPTION 'case 9: a second workspace reached another workspace''s deal: %', v_out;
  END IF;
  IF has_function_privilege('authenticated', 'public.crm_deal_reply_no_details(text,uuid,text,uuid)', 'EXECUTE')
     OR has_function_privilege('anon', 'public.crm_deal_has_contact(uuid,uuid)', 'EXECUTE')
     OR has_function_privilege('authenticated', 'public.project_contact_to_crm_deal(uuid)', 'EXECUTE') THEN
    RAISE EXCEPTION 'case 9: a client role can execute a DB-2 function';
  END IF;
END $$;

SELECT 'crm reply no own deal contract passed' AS result;

ROLLBACK;
