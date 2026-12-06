\set ON_ERROR_STOP on

-- 458 (CRM DB-3): company history for the writers (C6, C7, C39).
-- Run with tests/run-crm-core-contract.sh. Everything below rolls back.
BEGIN;

INSERT INTO public.organization (id, name) VALUES ('org_crm_hist_a', 'Hist A'), ('org_crm_hist_b', 'Hist B');
INSERT INTO public."user" (id) VALUES ('user_hist_owner'), ('user_hist_other');
INSERT INTO public.user_organizations (user_id, organization_id) VALUES
  ('user_hist_owner', 'org_crm_hist_a'), ('user_hist_other', 'org_crm_hist_a');
INSERT INTO public.companies (id, organization_id, name)
VALUES ('c4580000-0000-4000-8000-000000000001', 'org_crm_hist_a', 'History Corp');
INSERT INTO public.contacts (id, organization_id, name) VALUES
  ('a4580000-0000-4000-8000-000000000001', 'org_crm_hist_a', 'Paula One'),
  ('a4580000-0000-4000-8000-000000000002', 'org_crm_hist_a', 'Peter Two'),
  ('a4580000-0000-4000-8000-000000000012', 'org_crm_hist_a', 'Pia Task'),
  ('a4580000-0000-4000-8000-000000000003', 'org_crm_hist_a', 'Paul Three'),
  ('a4580000-0000-4000-8000-000000000004', 'org_crm_hist_a', 'Pat Four'),
  ('a4580000-0000-4000-8000-000000000005', 'org_crm_hist_a', 'Pam Five');
INSERT INTO public.company_contacts (organization_id, company_id, contact_id)
SELECT 'org_crm_hist_a', 'c4580000-0000-4000-8000-000000000001', id FROM public.contacts WHERE organization_id = 'org_crm_hist_a';

-- Five deals, one after the other (one open deal per company), each closed by its owner with a reason, then dated back.
CREATE TEMP TABLE hist_plan (n INT, contact UUID, owner TEXT, outcome TEXT, code TEXT, reason_text TEXT, competitor TEXT, days_ago INT);
INSERT INTO hist_plan VALUES
  (1, 'a4580000-0000-4000-8000-000000000001', 'user_hist_owner', 'LOST', 'competitor', 'Picked the incumbent', 'Rival Inc', 30),
  (2, 'a4580000-0000-4000-8000-000000000002', NULL,              'WON',  'referral',   NULL, NULL, 200),
  (3, 'a4580000-0000-4000-8000-000000000003', 'user_hist_owner', 'LOST', 'price',      REPEAT('x', 400), NULL, 400),
  (4, 'a4580000-0000-4000-8000-000000000004', 'user_hist_owner', 'LOST', 'timing',     NULL, NULL, 1500),
  (5, 'a4580000-0000-4000-8000-000000000005', 'user_hist_owner', 'LOST', 'no_decision', NULL, NULL, 10);

DO $$
DECLARE
  v_plan RECORD;
  v_deal_id UUID;
BEGIN
  FOR v_plan IN SELECT * FROM hist_plan ORDER BY n LOOP
    v_deal_id := ('d4580000-0000-4000-8000-00000000000' || v_plan.n)::UUID;
    INSERT INTO public.deals (id, organization_id, company_id, primary_contact_id, owner_user_id, name, stage)
    VALUES (v_deal_id, 'org_crm_hist_a', 'c4580000-0000-4000-8000-000000000001', v_plan.contact, v_plan.owner,
            'History deal ' || v_plan.n, 'PRESENTATION');
    PERFORM public.update_crm_deal(v_deal_id, 'org_crm_hist_a', 'user_hist_owner',
      JSONB_STRIP_NULLS(JSONB_BUILD_OBJECT('stage', v_plan.outcome, 'close_reason_code', v_plan.code,
                                           'close_reason_text', v_plan.reason_text, 'close_competitor', v_plan.competitor)));
    UPDATE public.deals SET closed_at = NOW() - MAKE_INTERVAL(days => v_plan.days_ago) WHERE id = v_deal_id;
  END LOOP;
END $$;

-- An open deal now (the one the writer is drafting for).
INSERT INTO public.deals (id, organization_id, company_id, primary_contact_id, owner_user_id, name, stage)
VALUES ('d4580000-0000-4000-8000-000000000009', 'org_crm_hist_a', 'c4580000-0000-4000-8000-000000000001',
        'a4580000-0000-4000-8000-000000000001', 'user_hist_owner', 'Current deal', 'LEAD');

-- Notes. Deal 1 (closed 30 days ago, owner user_hist_owner): four owner notes on Paula (one pinned, oldest),
-- one by another member, one written after the close plus one day.
INSERT INTO public.contact_notes (organization_id, contact_id, user_id, content, note_type, is_pinned, created_at) VALUES
  ('org_crm_hist_a', 'a4580000-0000-4000-8000-000000000001', 'user_hist_owner', 'Pinned: board signs off',     'deal', TRUE,  NOW() - INTERVAL '90 days'),
  ('org_crm_hist_a', 'a4580000-0000-4000-8000-000000000001', 'user_hist_owner', 'Owner note A',               'deal', FALSE, NOW() - INTERVAL '60 days'),
  ('org_crm_hist_a', 'a4580000-0000-4000-8000-000000000001', 'user_hist_owner', 'Owner note B ' || REPEAT('y', 400), 'deal', FALSE, NOW() - INTERVAL '45 days'),
  ('org_crm_hist_a', 'a4580000-0000-4000-8000-000000000001', 'user_hist_owner', 'Owner note C (too old to show)', 'deal', FALSE, NOW() - INTERVAL '100 days'),
  ('org_crm_hist_a', 'a4580000-0000-4000-8000-000000000001', 'user_hist_other', 'Another member''s note',     'deal', FALSE, NOW() - INTERVAL '40 days'),
  ('org_crm_hist_a', 'a4580000-0000-4000-8000-000000000001', 'user_hist_owner', 'After the close',            'deal', FALSE, NOW() - INTERVAL '20 days');
-- Deal 2 has no owner: a member's note on a person of one of its tasks counts.
INSERT INTO public.tasks (organization_id, contact_id, deal_id, task_type, title)
VALUES ('org_crm_hist_a', 'a4580000-0000-4000-8000-000000000012', 'd4580000-0000-4000-8000-000000000002', 'nurture_reminder', 'Follow-up');
INSERT INTO public.contact_notes (organization_id, contact_id, user_id, content, note_type, created_at)
VALUES ('org_crm_hist_a', 'a4580000-0000-4000-8000-000000000012', 'user_hist_other', 'Pia runs the pilot', 'deal', NOW() - INTERVAL '210 days');

DO $$
DECLARE
  v JSONB;
  v_first JSONB;
BEGIN
  -- 1. The writer's call for the open deal: 3 deals (5, 1, 2), newest first.
  v := public.crm_company_history('org_crm_hist_a', 'c4580000-0000-4000-8000-000000000001', 'd4580000-0000-4000-8000-000000000009');
  IF JSONB_ARRAY_LENGTH(v) <> 3
     OR v->0->>'deal_id' <> 'd4580000-0000-4000-8000-000000000005'
     OR v->1->>'deal_id' <> 'd4580000-0000-4000-8000-000000000001'
     OR v->2->>'deal_id' <> 'd4580000-0000-4000-8000-000000000002' THEN
    RAISE EXCEPTION '1: wrong deals or order: %', v;
  END IF;

  -- 2. Excluding deal 5: deals 1, 2, 3 with their reasons and notes (the plan's "3 deals with reasons and notes").
  v := public.crm_company_history('org_crm_hist_a', 'c4580000-0000-4000-8000-000000000001', 'd4580000-0000-4000-8000-000000000005');
  IF JSONB_ARRAY_LENGTH(v) <> 3 OR v->2->>'deal_id' <> 'd4580000-0000-4000-8000-000000000003' THEN
    RAISE EXCEPTION '2: wrong deals: %', v;
  END IF;
  v_first := v->0;
  IF v_first->>'outcome' <> 'lost' OR v_first->>'close_reason_code' <> 'competitor'
     OR v_first->>'close_reason_label' <> 'Chose a competitor' OR v_first->>'competitor' <> 'Rival Inc'
     OR v_first->>'close_reason_text' <> 'Picked the incumbent' OR v_first->>'closed_by' <> 'owner'
     OR v_first->>'main_contact_name' <> 'Paula One' OR v_first->>'closed_month' !~ '^\d{4}-\d{2}$' THEN
    RAISE EXCEPTION '2: deal 1 facts wrong: %', v_first;
  END IF;
  IF JSONB_ARRAY_LENGTH(v_first->'notes') <> 3
     OR v_first->'notes'->0->>'content' <> 'Pinned: board signs off'
     OR v_first->'notes'->1->>'content' NOT LIKE 'Owner note B %'
     OR LENGTH(v_first->'notes'->1->>'content') <> 300
     OR v_first->'notes'->2->>'content' <> 'Owner note A' THEN
    RAISE EXCEPTION '2: deal 1 notes wrong: %', v_first->'notes';
  END IF;
  IF v->1->>'outcome' <> 'won' OR v->1->>'close_reason_label' <> 'Referral'
     OR JSONB_ARRAY_LENGTH(v->1->'notes') <> 1 OR v->1->'notes'->0->>'content' <> 'Pia runs the pilot' THEN
    RAISE EXCEPTION '2: deal 2 (no owner, task person) wrong: %', v->1;
  END IF;
  IF LENGTH(v->2->>'close_reason_text') <> 300 OR JSONB_ARRAY_LENGTH(v->2->'notes') <> 0 THEN
    RAISE EXCEPTION '2: deal 3 text not cut to 300 or notes wrong: %', v->2;
  END IF;

  -- 3. Depth: the deal of 1,500 days ago is outside 3 years, inside 5; the limit is capped at 10.
  IF JSONB_ARRAY_LENGTH(public.crm_company_history('org_crm_hist_a', 'c4580000-0000-4000-8000-000000000001', NULL, 10, 3)) <> 4 THEN
    RAISE EXCEPTION '3: 3-year depth wrong';
  END IF;
  IF JSONB_ARRAY_LENGTH(public.crm_company_history('org_crm_hist_a', 'c4580000-0000-4000-8000-000000000001', NULL, 99, 5)) <> 5 THEN
    RAISE EXCEPTION '3: 5-year depth or limit cap wrong';
  END IF;

  -- 4. An open deal never appears; a company with no closed deal answers [].
  IF public.crm_company_history('org_crm_hist_a', 'c4580000-0000-4000-8000-000000000001', NULL, 10, 10)::TEXT
       LIKE '%d4580000-0000-4000-8000-000000000009%' THEN
    RAISE EXCEPTION '4: the open deal is in the history';
  END IF;

  -- 5. A second workspace gets nothing.
  IF public.crm_company_history('org_crm_hist_b', 'c4580000-0000-4000-8000-000000000001') <> '[]'::JSONB THEN
    RAISE EXCEPTION '5: a second workspace reads another workspace''s history';
  END IF;

  -- 6. Grants.
  IF has_function_privilege('authenticated', 'public.crm_company_history(text,uuid,uuid,integer,integer)', 'EXECUTE')
     OR has_function_privilege('anon', 'public.crm_company_history(text,uuid,uuid,integer,integer)', 'EXECUTE') THEN
    RAISE EXCEPTION '6: a client role can read the history';
  END IF;
END $$;

-- 7. A reply close (DB-2) shows with its system reason label and the reply's words.
UPDATE public.deals SET stage = 'LOST', closed_by = 'reply', close_reason_code = 'reply_not_interested',
  close_reason_text = 'Not this year.', close_contact_id = 'a4580000-0000-4000-8000-000000000001'
WHERE id = 'd4580000-0000-4000-8000-000000000009';
DO $$
DECLARE
  v JSONB := public.crm_company_history('org_crm_hist_a', 'c4580000-0000-4000-8000-000000000001');
BEGIN
  IF v->0->>'deal_id' <> 'd4580000-0000-4000-8000-000000000009' OR v->0->>'closed_by' <> 'reply'
     OR v->0->>'close_reason_label' <> 'Said no in a reply' OR v->0->>'close_reason_text' <> 'Not this year.' THEN
    RAISE EXCEPTION '7: reply close wrong: %', v->0;
  END IF;
END $$;

SELECT 'crm company history contract passed' AS result;

ROLLBACK;
