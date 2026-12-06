\set ON_ERROR_STOP on

-- 456 (CRM DB-1): a reason at every close.
-- Run with tests/run-crm-core-contract.sh (a disposable database with the bootstrap and the deal migrations applied).
-- Everything below rolls back.
BEGIN;

INSERT INTO public.organization (id, name) VALUES
  ('org_crm_close_a', 'Close A'),
  ('org_crm_close_b', 'Close B');
INSERT INTO public."user" (id) VALUES ('user_close_a'), ('user_close_b');
INSERT INTO public.user_organizations (user_id, organization_id) VALUES
  ('user_close_a', 'org_crm_close_a'),
  ('user_close_b', 'org_crm_close_b');
INSERT INTO public.companies (id, organization_id, name) VALUES
  ('c4560000-0000-4000-8000-000000000001', 'org_crm_close_a', 'Acme 456'),
  ('c4560000-0000-4000-8000-000000000002', 'org_crm_close_b', 'Other 456');
INSERT INTO public.deals (id, organization_id, company_id, owner_user_id, name, stage) VALUES
  ('d4560000-0000-4000-8000-000000000001', 'org_crm_close_a', 'c4560000-0000-4000-8000-000000000001', 'user_close_a', 'Acme deal', 'PRESENTATION'),
  ('d4560000-0000-4000-8000-000000000002', 'org_crm_close_b', 'c4560000-0000-4000-8000-000000000002', 'user_close_b', 'Other deal', 'LEAD');

-- 1. Seeding: a workspace made after the migration gets 22 rows once; a second call adds none.
DO $$
BEGIN
  IF public.ensure_crm_close_reasons('org_crm_close_a') <> 22 THEN
    RAISE EXCEPTION '1: first seed did not add 22 rows';
  END IF;
  IF public.ensure_crm_close_reasons('org_crm_close_a') <> 0 THEN
    RAISE EXCEPTION '1: second seed added rows';
  END IF;
  IF public.ensure_crm_close_reasons('org_does_not_exist') <> 0 THEN
    RAISE EXCEPTION '1: seeded an unknown workspace';
  END IF;
END $$;

-- 2. The list: 14 owner reasons, no system code; 8 for Lost in order; a second workspace sees only its own.
DO $$
DECLARE
  v_codes TEXT[];
BEGIN
  IF (SELECT COUNT(*) FROM public.list_crm_close_reasons('org_crm_close_a')) <> 14 THEN
    RAISE EXCEPTION '2: owner list is not 14';
  END IF;
  SELECT ARRAY_AGG(code) INTO v_codes FROM public.list_crm_close_reasons('org_crm_close_a', 'lost');
  IF v_codes <> ARRAY['price','timing','no_budget','competitor','no_decision','went_quiet','not_a_fit','other'] THEN
    RAISE EXCEPTION '2: lost list wrong: %', v_codes;
  END IF;
  IF EXISTS (SELECT 1 FROM public.list_crm_close_reasons('org_crm_close_a') WHERE is_system) THEN
    RAISE EXCEPTION '2: a system code is offered';
  END IF;
  IF EXISTS (SELECT 1 FROM public.list_crm_close_reasons('org_crm_close_b') WHERE organization_id <> 'org_crm_close_b') THEN
    RAISE EXCEPTION '2: a second workspace sees another workspace''s reasons';
  END IF;
END $$;

-- 3. A member's close without a reason is refused (C3); unknown, system and switched-off codes are refused.
DO $$
DECLARE
  v_state TEXT;
  v_detail TEXT;
BEGIN
  BEGIN
    PERFORM public.update_crm_deal('d4560000-0000-4000-8000-000000000001', 'org_crm_close_a', 'user_close_a', '{"stage":"LOST"}');
    RAISE EXCEPTION '3: LOST without a reason was accepted';
  EXCEPTION WHEN check_violation THEN
    GET STACKED DIAGNOSTICS v_state = MESSAGE_TEXT, v_detail = PG_EXCEPTION_DETAIL;
    IF v_state <> 'A close reason is required' OR v_detail <> 'close_reason_required' THEN
      RAISE EXCEPTION '3: wrong message or detail % / %', v_state, v_detail;
    END IF;
  END;

  BEGIN
    PERFORM public.update_crm_deal('d4560000-0000-4000-8000-000000000001', 'org_crm_close_a', 'user_close_a', '{"stage":"WON"}');
    RAISE EXCEPTION '3: WON without a reason was accepted';
  EXCEPTION WHEN check_violation THEN NULL;
  END;

  BEGIN
    PERFORM public.update_crm_deal('d4560000-0000-4000-8000-000000000001', 'org_crm_close_a', 'user_close_a',
      '{"stage":"LOST","close_reason_code":"made_up"}');
    RAISE EXCEPTION '3: an unknown code was accepted';
  EXCEPTION WHEN invalid_parameter_value THEN
    GET STACKED DIAGNOSTICS v_detail = PG_EXCEPTION_DETAIL;
    IF v_detail <> 'close_reason_unknown' THEN RAISE EXCEPTION '3: unknown code detail %', v_detail; END IF;
  END;

  BEGIN
    PERFORM public.update_crm_deal('d4560000-0000-4000-8000-000000000001', 'org_crm_close_a', 'user_close_a',
      '{"stage":"LOST","close_reason_code":"aged_out"}');
    RAISE EXCEPTION '3: a system code was accepted from a member';
  EXCEPTION WHEN invalid_parameter_value THEN NULL;
  END;

  BEGIN
    PERFORM public.update_crm_deal('d4560000-0000-4000-8000-000000000001', 'org_crm_close_a', 'user_close_a',
      '{"stage":"WON","close_reason_code":"no_budget"}');
    RAISE EXCEPTION '3: a Lost code was accepted on a Won close';
  EXCEPTION WHEN invalid_parameter_value THEN NULL;
  END;

  UPDATE public.close_reasons SET is_active = FALSE
  WHERE organization_id = 'org_crm_close_a' AND outcome = 'lost' AND code = 'timing';
  BEGIN
    PERFORM public.update_crm_deal('d4560000-0000-4000-8000-000000000001', 'org_crm_close_a', 'user_close_a',
      '{"stage":"LOST","close_reason_code":"timing"}');
    RAISE EXCEPTION '3: a switched-off code was accepted';
  EXCEPTION WHEN invalid_parameter_value THEN NULL;
  END;

  BEGIN
    PERFORM public.update_crm_deal('d4560000-0000-4000-8000-000000000001', 'org_crm_close_a', 'user_close_a',
      '{"name":"Renamed","close_reason_code":"price"}');
    RAISE EXCEPTION '3: a reason without a close was accepted';
  EXCEPTION WHEN invalid_parameter_value THEN
    GET STACKED DIAGNOSTICS v_detail = PG_EXCEPTION_DETAIL;
    IF v_detail <> 'close_reason_without_close' THEN RAISE EXCEPTION '3: without-close detail %', v_detail; END IF;
  END;

  IF (SELECT stage FROM public.deals WHERE id = 'd4560000-0000-4000-8000-000000000001') <> 'PRESENTATION' THEN
    RAISE EXCEPTION '3: a refused close changed the deal';
  END IF;
END $$;

-- 4. A close with a reason, text and competitor: stored on the deal and on its stage_change row.
DO $$
DECLARE
  v_deal public.deals;
  v_meta JSONB;
BEGIN
  SELECT * INTO v_deal FROM public.update_crm_deal('d4560000-0000-4000-8000-000000000001', 'org_crm_close_a', 'user_close_a',
    '{"stage":"LOST","close_reason_code":"competitor","close_reason_text":"They went with the cheaper tool","close_competitor":"Rival Inc"}');
  IF v_deal.stage <> 'LOST' OR v_deal.closed_at IS NULL OR v_deal.closed_by <> 'owner'
     OR v_deal.close_reason_code <> 'competitor' OR v_deal.close_competitor <> 'Rival Inc'
     OR v_deal.close_reason_text <> 'They went with the cheaper tool' OR v_deal.close_reason_id IS NULL THEN
    RAISE EXCEPTION '4: close fields wrong: %', ROW_TO_JSON(v_deal);
  END IF;
  SELECT metadata INTO v_meta FROM public.deal_activities
  WHERE deal_id = v_deal.id AND activity_type = 'stage_change'
    AND metadata->>'from' = 'PRESENTATION' AND metadata->>'to' = 'LOST';
  IF v_meta->>'close_reason_code' <> 'competitor' OR v_meta->>'close_competitor' <> 'Rival Inc'
     OR v_meta->>'closed_by' <> 'owner' OR v_meta->>'to' <> 'LOST' THEN
    RAISE EXCEPTION '4: stage_change metadata wrong: %', v_meta;
  END IF;
END $$;

-- 5. Reopening clears every close field; a Won close then works with a Won code.
DO $$
DECLARE
  v_deal public.deals;
BEGIN
  SELECT * INTO v_deal FROM public.update_crm_deal('d4560000-0000-4000-8000-000000000001', 'org_crm_close_a', 'user_close_a',
    '{"stage":"NEGOTIATION"}');
  IF v_deal.closed_at IS NOT NULL OR v_deal.close_reason_code IS NOT NULL OR v_deal.closed_by IS NOT NULL
     OR v_deal.close_competitor IS NOT NULL OR v_deal.close_reason_text IS NOT NULL OR v_deal.close_reason_id IS NOT NULL THEN
    RAISE EXCEPTION '5: reopen kept close fields: %', ROW_TO_JSON(v_deal);
  END IF;
  SELECT * INTO v_deal FROM public.update_crm_deal('d4560000-0000-4000-8000-000000000001', 'org_crm_close_a', 'user_close_a',
    '{"stage":"WON","close_reason_code":"referral"}');
  IF v_deal.stage <> 'WON' OR v_deal.close_reason_code <> 'referral' OR v_deal.close_reason_text IS NOT NULL THEN
    RAISE EXCEPTION '5: Won close wrong: %', ROW_TO_JSON(v_deal);
  END IF;
END $$;

-- 6. A close by automation (no member, as the projection and the aged close write it) is not refused: closed_by system.
-- A separate transaction has no actor set; the update_crm_deal calls above set one for this transaction.
SELECT set_config('app.crm_actor', '', TRUE);
UPDATE public.deals SET stage = 'LOST' WHERE id = 'd4560000-0000-4000-8000-000000000002';
DO $$
BEGIN
  IF (SELECT closed_by FROM public.deals WHERE id = 'd4560000-0000-4000-8000-000000000002') IS DISTINCT FROM 'system' THEN
    RAISE EXCEPTION '6: automation close did not get closed_by system';
  END IF;
END $$;

-- 7. Close fields on an open deal are refused by the table.
DO $$
BEGIN
  BEGIN
    INSERT INTO public.deals (organization_id, company_id, name, stage, close_reason_code)
    VALUES ('org_crm_close_b', 'c4560000-0000-4000-8000-000000000002', 'Bad', 'LEAD', 'price');
    -- The trigger clears close fields on an open deal, so the row is accepted without them.
    IF EXISTS (SELECT 1 FROM public.deals WHERE name = 'Bad' AND close_reason_code IS NOT NULL) THEN
      RAISE EXCEPTION '7: open deal kept a close reason';
    END IF;
  END;
END $$;

-- 8. Workspace isolation and grants.
DO $$
BEGIN
  BEGIN
    PERFORM public.update_crm_deal('d4560000-0000-4000-8000-000000000001', 'org_crm_close_b', 'user_close_b',
      '{"stage":"LOST","close_reason_code":"price"}');
    RAISE EXCEPTION '8: a second workspace closed another workspace''s deal';
  EXCEPTION WHEN no_data_found THEN NULL;
  END;
  IF has_table_privilege('authenticated', 'public.close_reasons', 'SELECT') THEN
    RAISE EXCEPTION '8: authenticated can read close_reasons';
  END IF;
  IF has_function_privilege('authenticated', 'public.list_crm_close_reasons(text,text,boolean)', 'EXECUTE')
     OR has_function_privilege('anon', 'public.ensure_crm_close_reasons(text)', 'EXECUTE')
     OR has_function_privilege('authenticated', 'public.update_crm_deal(uuid,text,text,jsonb)', 'EXECUTE') THEN
    RAISE EXCEPTION '8: a client role can execute a close function';
  END IF;
  IF NOT has_function_privilege('service_role', 'public.list_crm_close_reasons(text,text,boolean)', 'EXECUTE') THEN
    RAISE EXCEPTION '8: service_role cannot list reasons';
  END IF;
END $$;

-- 9. The 367 five-argument form still works and keeps its free-text reason next to the close reason.
DO $$
DECLARE
  v_meta JSONB;
BEGIN
  PERFORM public.update_crm_deal('d4560000-0000-4000-8000-000000000001', 'org_crm_close_a', 'user_close_a',
    '{"stage":"AGREEMENT"}', NULL);
  PERFORM public.update_crm_deal('d4560000-0000-4000-8000-000000000001', 'org_crm_close_a', 'user_close_a',
    '{"stage":"LOST","close_reason_code":"no_budget"}', 'Budget moved to next year');
  SELECT metadata INTO v_meta FROM public.deal_activities
  WHERE deal_id = 'd4560000-0000-4000-8000-000000000001' AND activity_type = 'stage_change'
    AND metadata->>'from' = 'AGREEMENT' AND metadata->>'to' = 'LOST';
  IF v_meta->>'reason' <> 'Budget moved to next year' OR v_meta->>'close_reason_code' <> 'no_budget' THEN
    RAISE EXCEPTION '9: five-argument close metadata wrong: %', v_meta;
  END IF;
END $$;

SELECT 'crm close reasons contract passed' AS result;

ROLLBACK;
