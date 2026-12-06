\set ON_ERROR_STOP on

-- 465 (CRM DB-8): customers (C14, C15). Done when (A to Z plan 10.4): a Won deal marks the customer; the scope
-- function excludes it from a new-business play. Run with tests/run-crm-pipelines-contract.sh. Everything rolls back.
BEGIN;

ALTER TABLE public.campaigns ADD COLUMN IF NOT EXISTS status TEXT NOT NULL DEFAULT 'draft';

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

INSERT INTO public.organization (id, name) VALUES ('org_crm_cust_a', 'Cust A'), ('org_crm_cust_b', 'Cust B');
INSERT INTO public."user" (id) VALUES ('user_cust_a'), ('user_cust_b');
INSERT INTO public.user_organizations (user_id, organization_id) VALUES
  ('user_cust_a', 'org_crm_cust_a'), ('user_cust_b', 'org_crm_cust_b');
INSERT INTO public.companies (id, organization_id, name) VALUES
  ('c4650000-0000-4000-8000-000000000001', 'org_crm_cust_a', 'Won Co'),
  ('c4650000-0000-4000-8000-000000000002', 'org_crm_cust_a', 'Imported Co'),
  ('c4650000-0000-4000-8000-000000000003', 'org_crm_cust_a', 'Prospect Co'),
  ('c4650000-0000-4000-8000-000000000004', 'org_crm_cust_a', 'Old Win Co'),
  ('c4650000-0000-4000-8000-000000000009', 'org_crm_cust_b', 'B Co');
INSERT INTO public.offers (id, organization_id, name, price, currency, billing, renewal_months) VALUES
  ('f4650000-0000-4000-8000-000000000001', 'org_crm_cust_a', 'Licence', 1000, 'EUR', 'recurring', 12),
  ('f4650000-0000-4000-8000-000000000002', 'org_crm_cust_a', 'Setup', 500, 'EUR', 'one_off', NULL),
  ('f4650000-0000-4000-8000-000000000009', 'org_crm_cust_b', 'B offer', 1, 'EUR', 'one_off', NULL);

CREATE TEMP TABLE ids (k TEXT PRIMARY KEY, id UUID);

-- 1. A new company is not a customer; the columns are there.
DO $$
DECLARE
  v RECORD;
BEGIN
  SELECT is_customer, customer_since, customer_source, customer_ended_at INTO v
  FROM public.companies WHERE id = 'c4650000-0000-4000-8000-000000000003';
  IF v.is_customer OR v.customer_since IS NOT NULL OR v.customer_source IS NOT NULL OR v.customer_ended_at IS NOT NULL THEN
    RAISE EXCEPTION '1: %', ROW_TO_JSON(v);
  END IF;
END $$;

-- 2. A deal with two offer lines and a free line is Won: the company is a customer since today, source won_deal,
--    and owns the two offers; the recurring one renews in 12 months.
DO $$
DECLARE
  v public.deals;
  v_company RECORD;
  v_offers TEXT[];
BEGIN
  v := public.create_crm_deal('org_crm_cust_a', 'c4650000-0000-4000-8000-000000000001', NULL, NULL, NULL, NULL,
    'NEGOTIATION', NULL, 'EUR', NULL);
  INSERT INTO ids VALUES ('d1', v.id);
  INSERT INTO public.deal_lines (organization_id, deal_id, offer_id, name, quantity, unit_price, position) VALUES
    ('org_crm_cust_a', v.id, 'f4650000-0000-4000-8000-000000000001', 'Licence', 1, 1000, 0),
    ('org_crm_cust_a', v.id, 'f4650000-0000-4000-8000-000000000002', 'Setup', 1, 500, 1),
    ('org_crm_cust_a', v.id, NULL, 'Training day', 1, 200, 2);
  UPDATE public.deals SET stage = 'WON', close_reason_code = 'price' WHERE id = v.id;

  SELECT is_customer, customer_since, customer_source, customer_ended_at INTO v_company
  FROM public.companies WHERE id = 'c4650000-0000-4000-8000-000000000001';
  IF NOT v_company.is_customer OR v_company.customer_since <> CURRENT_DATE OR v_company.customer_source <> 'won_deal'
     OR v_company.customer_ended_at IS NOT NULL THEN
    RAISE EXCEPTION '2: company %', ROW_TO_JSON(v_company);
  END IF;
  SELECT ARRAY_AGG(o.name || ':' || COALESCE((co.renewal_date - co.since)::TEXT, '-') || ':' || co.source
                   || ':' || (co.deal_id = v.id)::TEXT ORDER BY o.name) INTO v_offers
  FROM public.company_offers co JOIN public.offers o ON o.id = co.offer_id
  WHERE co.company_id = 'c4650000-0000-4000-8000-000000000001';
  IF v_offers[2] <> 'Setup:-:won_deal:true' OR v_offers[1] NOT LIKE 'Licence:3__:won_deal:true' THEN
    RAISE EXCEPTION '2: offers %', v_offers;
  END IF;
  IF (SELECT renewal_date FROM public.company_offers WHERE offer_id = 'f4650000-0000-4000-8000-000000000001')
     <> (CURRENT_DATE + INTERVAL '12 months')::DATE THEN
    RAISE EXCEPTION '2: renewal date';
  END IF;
END $$;

-- 3. A second Won deal of the same company with the same offer: no second open row, since unchanged.
DO $$
DECLARE
  v public.deals;
BEGIN
  v := public.create_crm_deal('org_crm_cust_a', 'c4650000-0000-4000-8000-000000000001', NULL, NULL, NULL, 'More seats',
    'LEAD', NULL, 'EUR', NULL);
  INSERT INTO public.deal_lines (organization_id, deal_id, offer_id, name, quantity, unit_price, position) VALUES
    ('org_crm_cust_a', v.id, 'f4650000-0000-4000-8000-000000000001', 'Licence', 5, 1000, 0);
  UPDATE public.companies SET customer_since = CURRENT_DATE - 30 WHERE id = 'c4650000-0000-4000-8000-000000000001';
  UPDATE public.deals SET stage = 'WON', close_reason_code = 'price' WHERE id = v.id;
  IF (SELECT COUNT(*) FROM public.company_offers WHERE company_id = 'c4650000-0000-4000-8000-000000000001') <> 2 THEN
    RAISE EXCEPTION '3: a second open row of one offer';
  END IF;
  IF (SELECT customer_since FROM public.companies WHERE id = 'c4650000-0000-4000-8000-000000000001') <> CURRENT_DATE - 30 THEN
    RAISE EXCEPTION '3: since moved';
  END IF;
END $$;

-- 4. A Won deal that came from an import marks the customer with source import.
INSERT INTO public.deals (organization_id, company_id, name, stage, closed_at, close_reason_code, source_kind)
VALUES ('org_crm_cust_a', 'c4650000-0000-4000-8000-000000000002', 'Imported win', 'WON', NOW(), 'imported', 'import');
DO $$
BEGIN
  IF (SELECT customer_source FROM public.companies WHERE id = 'c4650000-0000-4000-8000-000000000002') <> 'import' THEN
    RAISE EXCEPTION '4: source';
  END IF;
END $$;

-- 5. By hand: off ends it and keeps the owned offers; on again is manual from today; the same value changes nothing.
DO $$
DECLARE
  v JSONB;
BEGIN
  v := public.set_crm_company_customer('org_crm_cust_a', 'c4650000-0000-4000-8000-000000000001', 'user_cust_a', FALSE);
  IF (v->>'is_customer')::BOOLEAN OR (v->>'customer_ended_at')::DATE <> CURRENT_DATE OR NOT (v->>'changed')::BOOLEAN THEN
    RAISE EXCEPTION '5 off: %', v;
  END IF;
  IF (SELECT COUNT(*) FROM public.company_offers WHERE company_id = 'c4650000-0000-4000-8000-000000000001' AND ended_at IS NULL) <> 2 THEN
    RAISE EXCEPTION '5: owned offers were ended';
  END IF;
  v := public.set_crm_company_customer('org_crm_cust_a', 'c4650000-0000-4000-8000-000000000001', NULL, FALSE);
  IF (v->>'changed')::BOOLEAN THEN RAISE EXCEPTION '5 again: %', v; END IF;
  v := public.set_crm_company_customer('org_crm_cust_a', 'c4650000-0000-4000-8000-000000000003', 'user_cust_a', TRUE, 'onboarding');
  IF NOT (v->>'is_customer')::BOOLEAN OR v->>'customer_source' <> 'onboarding' OR (v->>'customer_since')::DATE <> CURRENT_DATE THEN
    RAISE EXCEPTION '5 on: %', v;
  END IF;
  v := public.set_crm_company_customer('org_crm_cust_a', 'c4650000-0000-4000-8000-000000000001', 'user_cust_a', TRUE);
  IF v->>'customer_source' <> 'manual' OR v->>'customer_ended_at' IS NOT NULL THEN RAISE EXCEPTION '5 manual: %', v; END IF;
END $$;

-- 6. Refusals.
DO $$
BEGIN
  PERFORM pg_temp.refused($q$SELECT public.set_crm_company_customer('org_crm_cust_a', 'c4650000-0000-4000-8000-000000000003',
    NULL, TRUE, 'won_deal')$q$, '22023', 'source_invalid');
  PERFORM pg_temp.refused($q$SELECT public.set_crm_company_customer('org_crm_cust_a', 'c4650000-0000-4000-8000-000000000009',
    NULL, TRUE)$q$, 'P0002', 'company_not_found');
  PERFORM pg_temp.refused($q$SELECT public.set_crm_company_customer('org_crm_cust_a', 'c4650000-0000-4000-8000-000000000003',
    'user_cust_b', TRUE)$q$, '23514', 'actor_other_workspace');
  PERFORM pg_temp.refused($q$SELECT public.set_crm_company_customer('org_crm_cust_a', 'c4650000-0000-4000-8000-000000000003',
    NULL, NULL)$q$, '22023', 'input_missing');
  PERFORM pg_temp.refused($q$INSERT INTO public.company_offers (organization_id, company_id, offer_id)
    VALUES ('org_crm_cust_a', 'c4650000-0000-4000-8000-000000000003', 'f4650000-0000-4000-8000-000000000009')$q$,
    '23514', 'offer_other_workspace');
  PERFORM pg_temp.refused($q$INSERT INTO public.company_offers (organization_id, company_id, offer_id)
    VALUES ('org_crm_cust_a', 'c4650000-0000-4000-8000-000000000009', 'f4650000-0000-4000-8000-000000000001')$q$,
    '23514', 'company_other_workspace');
END $$;

-- 7. Scope (C15): a new-business play leaves the customers out; an upsell play keeps them.
DO $$
DECLARE
  v_up public.pipelines;
  v_out UUID[];
BEGIN
  v_up := public.create_crm_pipeline('org_crm_cust_a', NULL, 'Upsell', 'upsell', '[{"name":"Open","meaning":"lead"}]');
  INSERT INTO public.campaigns (id, organization_id, name, deal_pipeline_id) VALUES
    ('e4650000-0000-4000-8000-000000000001', 'org_crm_cust_a', 'New business play', NULL),
    ('e4650000-0000-4000-8000-000000000002', 'org_crm_cust_a', 'Upsell play', v_up.id),
    ('e4650000-0000-4000-8000-000000000009', 'org_crm_cust_b', 'B play', NULL);
  v_out := public.crm_scope_excludes_customers('org_crm_cust_a', 'e4650000-0000-4000-8000-000000000001',
    ARRAY['c4650000-0000-4000-8000-000000000001', 'c4650000-0000-4000-8000-000000000004']::UUID[]);
  IF v_out <> ARRAY['c4650000-0000-4000-8000-000000000001']::UUID[] THEN RAISE EXCEPTION '7 new business: %', v_out; END IF;
  v_out := public.crm_scope_excludes_customers('org_crm_cust_a', 'e4650000-0000-4000-8000-000000000001');
  IF CARDINALITY(v_out) <> 3 THEN RAISE EXCEPTION '7 all customers: %', v_out; END IF;
  v_out := public.crm_scope_excludes_customers('org_crm_cust_a', 'e4650000-0000-4000-8000-000000000002',
    ARRAY['c4650000-0000-4000-8000-000000000001']::UUID[]);
  IF v_out <> ARRAY[]::UUID[] THEN RAISE EXCEPTION '7 upsell: %', v_out; END IF;
  PERFORM pg_temp.refused($q$SELECT public.crm_scope_excludes_customers('org_crm_cust_a',
    'e4650000-0000-4000-8000-000000000009', NULL)$q$, 'P0002', 'campaign_not_found');
  IF public.crm_scope_excludes_customers('org_crm_cust_b', 'e4650000-0000-4000-8000-000000000009') <> ARRAY[]::UUID[] THEN
    RAISE EXCEPTION '7: another workspace sees A''s customers';
  END IF;
END $$;

-- 8. The backfill step: a Won deal from before 465 (trigger off while it is written) is marked once, idempotently.
ALTER TABLE public.deals DISABLE TRIGGER trg_crm_deal_won_customer;
INSERT INTO public.deals (id, organization_id, company_id, name, stage, closed_at, close_reason_code) VALUES
  ('d4650000-0000-4000-8000-000000000041', 'org_crm_cust_a', 'c4650000-0000-4000-8000-000000000004', 'Old win', 'WON', NOW(), 'price');
UPDATE public.deals SET closed_at = NOW() - INTERVAL '200 days' WHERE id = 'd4650000-0000-4000-8000-000000000041';
INSERT INTO public.deal_lines (organization_id, deal_id, offer_id, name, quantity, unit_price, position) VALUES
  ('org_crm_cust_a', 'd4650000-0000-4000-8000-000000000041', 'f4650000-0000-4000-8000-000000000002', 'Setup', 1, 500, 0);
ALTER TABLE public.deals ENABLE TRIGGER trg_crm_deal_won_customer;
DO $$
DECLARE
  v RECORD;
BEGIN
  IF (SELECT is_customer FROM public.companies WHERE id = 'c4650000-0000-4000-8000-000000000004') THEN
    RAISE EXCEPTION '8: marked before the backfill';
  END IF;
  PERFORM public.crm_mark_customer_from_won_deal('d4650000-0000-4000-8000-000000000041');
  PERFORM public.crm_mark_customer_from_won_deal('d4650000-0000-4000-8000-000000000041');
  SELECT is_customer, customer_since, customer_source INTO v FROM public.companies WHERE id = 'c4650000-0000-4000-8000-000000000004';
  IF NOT v.is_customer OR v.customer_since <> (NOW() - INTERVAL '200 days')::DATE OR v.customer_source <> 'won_deal' THEN
    RAISE EXCEPTION '8: %', ROW_TO_JSON(v);
  END IF;
  IF (SELECT COUNT(*) FROM public.company_offers WHERE company_id = 'c4650000-0000-4000-8000-000000000004') <> 1 THEN
    RAISE EXCEPTION '8: owned offers not one';
  END IF;
END $$;

-- 9. A deal leaving Won keeps the customer (only a person ends it, C14).
UPDATE public.deals SET stage = 'NEGOTIATION', closed_at = NULL, close_reason_code = NULL
WHERE id = (SELECT id FROM ids WHERE k = 'd1');
DO $$
BEGIN
  IF NOT (SELECT is_customer FROM public.companies WHERE id = 'c4650000-0000-4000-8000-000000000001') THEN
    RAISE EXCEPTION '9: a reopened deal ended the customer';
  END IF;
END $$;

-- 10. Security.
DO $$
DECLARE
  v_fn TEXT;
BEGIN
  IF NOT (SELECT relrowsecurity FROM pg_class WHERE oid = 'public.company_offers'::REGCLASS)
     OR HAS_TABLE_PRIVILEGE('anon', 'public.company_offers', 'SELECT')
     OR HAS_TABLE_PRIVILEGE('authenticated', 'public.company_offers', 'SELECT') THEN
    RAISE EXCEPTION '10: company_offers is reachable by a client role';
  END IF;
  FOREACH v_fn IN ARRAY ARRAY[
    'public.set_crm_company_customer(text, uuid, text, boolean, text)',
    'public.crm_scope_excludes_customers(text, uuid, uuid[])',
    'public.crm_mark_customer_from_won_deal(uuid)'
  ] LOOP
    IF HAS_FUNCTION_PRIVILEGE('anon', v_fn, 'EXECUTE') OR HAS_FUNCTION_PRIVILEGE('authenticated', v_fn, 'EXECUTE')
       OR NOT HAS_FUNCTION_PRIVILEGE('service_role', v_fn, 'EXECUTE') THEN
      RAISE EXCEPTION '10: grants of %', v_fn;
    END IF;
  END LOOP;
END $$;

ROLLBACK;
