\set ON_ERROR_STOP on

-- 478: update_crm_deal writes one expected_close_change row when the expected close date changes, and
-- crm_deal_report (470) lists it. Also pins that value_changes already carries the currencies after a line sum
-- (349's amount_change row), so 470 needs no change for it. Run with tests/run-crm-expected-close-contract.sh.
-- Everything rolls back.
BEGIN;

-- Stage columns 470 reads and the core fixture lacks (as the reports suite adds them in its transaction).
ALTER TABLE public.tasks ADD COLUMN IF NOT EXISTS due_date TIMESTAMPTZ, ADD COLUMN IF NOT EXISTS completed_at TIMESTAMPTZ;

CREATE FUNCTION pg_temp.eq(p_got ANYELEMENT, p_want ANYELEMENT, p_what TEXT) RETURNS VOID
LANGUAGE plpgsql AS $$
BEGIN
  IF p_got IS DISTINCT FROM p_want THEN
    RAISE EXCEPTION '%: got %, want %', p_what, p_got, p_want;
  END IF;
END;
$$;

INSERT INTO public.organization (id, name) VALUES ('org_crm_ec_a', 'Expected close A');
INSERT INTO public."user" (id, email) VALUES ('u_ec', 'Owner');
INSERT INTO public.user_organizations (user_id, organization_id) VALUES ('u_ec', 'org_crm_ec_a');
INSERT INTO public.companies (id, organization_id, name) VALUES
  ('c4780000-0000-4000-8000-000000000001', 'org_crm_ec_a', 'Co 1');
INSERT INTO public.deals (id, organization_id, company_id, name, stage, owner_user_id, amount, currency, source_kind)
VALUES ('d4780000-0000-4000-8000-000000000001', 'org_crm_ec_a', 'c4780000-0000-4000-8000-000000000001', 'Deal one',
        'LEAD', 'u_ec', 1000, 'EUR', 'manual');
-- An old updated_at and last_activity_at (NOW() is one value in this transaction), past 349's trigger.
ALTER TABLE public.deals DISABLE TRIGGER trg_prepare_crm_deal_update;
UPDATE public.deals SET updated_at = TIMESTAMPTZ '2026-11-01 00:00:00+00', last_activity_at = TIMESTAMPTZ '2026-11-01 00:00:00+00'
WHERE id = 'd4780000-0000-4000-8000-000000000001';
ALTER TABLE public.deals ENABLE TRIGGER trg_prepare_crm_deal_update;

-- 1. Set: one row {from: null, to: date}, actor the user; last_activity_at unchanged (not a touch); updated_at as
--    every update_crm_deal write moves it (unchanged by 478).
DO $$
DECLARE
  d public.deals;
  a RECORD;
  n INTEGER;
BEGIN
  d := public.update_crm_deal('d4780000-0000-4000-8000-000000000001', 'org_crm_ec_a', 'u_ec',
                              '{"expected_close_date": "2026-12-31"}');
  PERFORM pg_temp.eq(d.expected_close_date, DATE '2026-12-31', '1 date set');
  SELECT COUNT(*) INTO n FROM public.deal_activities WHERE deal_id = d.id AND activity_type = 'expected_close_change';
  PERFORM pg_temp.eq(n, 1, '1 one row');
  SELECT * INTO a FROM public.deal_activities WHERE deal_id = d.id AND activity_type = 'expected_close_change';
  PERFORM pg_temp.eq(a.metadata, '{"from": null, "to": "2026-12-31"}'::JSONB, '1 metadata from null to the date');
  PERFORM pg_temp.eq(a.title, 'Expected close date changed', '1 title');
  PERFORM pg_temp.eq(a.actor, 'user', '1 actor');
  PERFORM pg_temp.eq(a.actor_user_id, 'u_ec', '1 actor user');
  PERFORM pg_temp.eq(a.bumps_last_activity, FALSE, '1 not a touch');
  PERFORM pg_temp.eq(d.last_activity_at, TIMESTAMPTZ '2026-11-01 00:00:00+00', '1 last_activity_at unchanged');
  PERFORM pg_temp.eq(d.updated_at, NOW(), '1 updated_at moves as every update_crm_deal write does');
END $$;

-- 2. The same date again, or a change of another field, writes no row; a move and a clear write one each.
DO $$
DECLARE
  d public.deals;
  n INTEGER;
BEGIN
  d := public.update_crm_deal('d4780000-0000-4000-8000-000000000001', 'org_crm_ec_a', 'u_ec',
                              '{"expected_close_date": "2026-12-31", "name": "Deal one renamed"}');
  SELECT COUNT(*) INTO n FROM public.deal_activities WHERE deal_id = d.id AND activity_type = 'expected_close_change';
  PERFORM pg_temp.eq(n, 1, '2 same date, no new row');
  d := public.update_crm_deal('d4780000-0000-4000-8000-000000000001', 'org_crm_ec_a', 'u_ec', '{"name": "Deal one"}');
  SELECT COUNT(*) INTO n FROM public.deal_activities WHERE deal_id = d.id AND activity_type = 'expected_close_change';
  PERFORM pg_temp.eq(n, 1, '2 another field, no row');
  d := public.update_crm_deal('d4780000-0000-4000-8000-000000000001', 'org_crm_ec_a', NULL,
                              '{"expected_close_date": "2027-01-15"}');
  d := public.update_crm_deal('d4780000-0000-4000-8000-000000000001', 'org_crm_ec_a', 'u_ec',
                              '{"expected_close_date": null}');
  PERFORM pg_temp.eq(d.expected_close_date, NULL::DATE, '2 cleared');
  SELECT COUNT(*) INTO n FROM public.deal_activities WHERE deal_id = d.id AND activity_type = 'expected_close_change';
  PERFORM pg_temp.eq(n, 3, '2 a move and a clear');
  PERFORM pg_temp.eq((SELECT a.actor_user_id FROM public.deal_activities a WHERE a.deal_id = d.id AND a.activity_type = 'expected_close_change'
                        AND a.metadata->>'to' = '2027-01-15'), NULL::TEXT, '2 no actor user (actor as 349''s rows: user)');
  PERFORM pg_temp.eq((SELECT a.metadata FROM public.deal_activities a WHERE a.deal_id = d.id AND a.activity_type = 'expected_close_change'
                        AND a.metadata->>'to' IS NULL), '{"from": "2027-01-15", "to": null}'::JSONB, '2 the clear');
END $$;

-- 3. The five-argument form (473's wrapper with a reason) goes through the same body.
DO $$
DECLARE
  d public.deals;
  n INTEGER;
BEGIN
  d := public.update_crm_deal('d4780000-0000-4000-8000-000000000001', 'org_crm_ec_a', 'u_ec',
                              '{"stage": "MEETING_REQUESTED", "expected_close_date": "2027-02-01"}', 'pushed by the buyer');
  SELECT COUNT(*) INTO n FROM public.deal_activities WHERE deal_id = d.id AND activity_type = 'expected_close_change';
  PERFORM pg_temp.eq(n, 4, '3 the wrapper writes the row too');
END $$;

-- 4. crm_deal_report: expected_close_changes lists the rows; value_changes carries the currencies after
--    a line sum (349's amount_change row) and after a currency change.
DO $$
DECLARE
  r JSONB;
BEGIN
  PERFORM public.set_crm_deal_lines('org_crm_ec_a', 'd4780000-0000-4000-8000-000000000001', 'u_ec',
                                    '[{"name": "Licence", "quantity": 2, "unit_price": 700}]');
  PERFORM public.update_crm_deal('d4780000-0000-4000-8000-000000000001', 'org_crm_ec_a', 'u_ec', '{"currency": "USD"}');
  r := public.crm_deal_report('org_crm_ec_a', 'd4780000-0000-4000-8000-000000000001');
  PERFORM pg_temp.eq(JSONB_ARRAY_LENGTH(r->'expected_close_changes'), 4, '4 four expected close rows');
  -- Every row has the same created_at in this transaction (ties fall to random ids), so content, not order.
  PERFORM pg_temp.eq((r->'expected_close_changes') @> '[{"metadata": {"from": "2027-01-15", "to": null}},
                                                        {"metadata": {"from": null, "to": "2027-02-01"}}]'::JSONB,
                     TRUE, '4 the clear and the wrapper row are listed');
  PERFORM pg_temp.eq(JSONB_ARRAY_LENGTH(r->'value_changes'), 2, '4 line sum and currency change');
  PERFORM pg_temp.eq((r->'value_changes') @> '[{"from_amount": 1000, "to_amount": 1400, "from_currency": "EUR", "to_currency": "EUR"},
                                               {"from_currency": "EUR", "to_currency": "USD"}]'::JSONB,
                     TRUE, '4 the line sum row and the currency change carry both currencies');
END $$;

ROLLBACK;
\echo 'crm-expected-close-activity-contract passed'
