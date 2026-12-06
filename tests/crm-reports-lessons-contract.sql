\set ON_ERROR_STOP on

-- 469, 470 (CRM DB-11): daily rollup, lessons, and the deal, pipeline and workspace reports (C33, C34, C35, C69).
-- Done when (A to Z plan 10.4): report numbers equal a hand count on sim data (the counts are written out next to
-- each check). Run with tests/run-crm-records-contract.sh. Everything rolls back.
BEGIN;

-- Stage's tasks table has due_date and completed_at (release_1.0.0/38); the core fixture does not.
ALTER TABLE public.tasks ADD COLUMN IF NOT EXISTS due_date TIMESTAMPTZ, ADD COLUMN IF NOT EXISTS completed_at TIMESTAMPTZ;

CREATE FUNCTION pg_temp.refused(p_sql TEXT, p_state TEXT, p_detail TEXT) RETURNS TEXT
LANGUAGE plpgsql AS $$
DECLARE
  v_state TEXT;
  v_detail TEXT;
BEGIN
  BEGIN
    EXECUTE p_sql;
  EXCEPTION WHEN OTHERS THEN
    GET STACKED DIAGNOSTICS v_state = RETURNED_SQLSTATE, v_detail = PG_EXCEPTION_DETAIL;
    IF v_state <> p_state OR COALESCE(v_detail, '') <> COALESCE(p_detail, '') THEN
      RAISE EXCEPTION 'expected % % for [%], got % %', p_state, p_detail, LEFT(p_sql, 160), v_state, v_detail;
    END IF;
    RETURN '';
  END;
  RAISE EXCEPTION 'expected % % for [%], got no error', p_state, p_detail, LEFT(p_sql, 160);
END;
$$;

CREATE FUNCTION pg_temp.eq(p_got ANYELEMENT, p_want ANYELEMENT, p_what TEXT) RETURNS VOID
LANGUAGE plpgsql AS $$
BEGIN
  IF p_got IS DISTINCT FROM p_want THEN
    RAISE EXCEPTION '%: got %, want %', p_what, p_got, p_want;
  END IF;
END;
$$;

INSERT INTO public.organization (id, name) VALUES ('org_crm_rep_a', 'Reports A'), ('org_crm_rep_b', 'Reports B');
INSERT INTO public."user" (id, email) VALUES ('u_rep_1', 'One'), ('u_rep_2', 'Two');
INSERT INTO public.companies (id, organization_id, name)
SELECT ('c4690000-0000-4000-8000-0000000000' || LPAD(n::TEXT, 2, '0'))::UUID, 'org_crm_rep_a', 'Company ' || n
FROM GENERATE_SERIES(1, 30) n;
INSERT INTO public.offers (id, organization_id, name) VALUES
  ('f4690000-0000-4000-8000-000000000001', 'org_crm_rep_a', 'Offer One'),
  ('f4690000-0000-4000-8000-000000000002', 'org_crm_rep_a', 'Offer Two');

CREATE TEMP TABLE ids (k TEXT PRIMARY KEY, id UUID);

-- The sim pipeline "Sales": stages lead 10%, meeting booked 30%, negotiation 60%.
-- Open: D1 lead EUR 1000 (u1, closes 2027-01), D2 lead EUR 500 (u2), D3 negotiation USD 2000 (u1, closes 2027-01),
--       D4 meeting booked EUR no amount (u2).
-- Closed (all EUR): W1 won 3000 u1 play price, Offer One, 30 days, via meeting booked; W2 won 1000 u2 play
--       product_fit, Offer One and Offer Two, 10 days; L1 lost 500 u1 play price, competitor Acme, Offer Two;
--       L2 lost 700 u2 manual competitor, competitor " Acme", via meeting booked and negotiation; L3 lost no amount
--       u1 signal timing.
DO $$
DECLARE
  v_p UUID;
  r RECORD;
BEGIN
  v_p := (public.create_crm_pipeline('org_crm_rep_a', 'u_rep_1', 'Sim sales', 'new_business',
    '[{"name":"Lead","meaning":"lead","probability":10},{"name":"Meeting","meaning":"meeting_booked","probability":30},{"name":"Negotiation","meaning":"negotiation","probability":60}]')).id;
  INSERT INTO ids VALUES ('p', v_p);
  PERFORM public.ensure_crm_close_reasons('org_crm_rep_a');
  FOR r IN SELECT * FROM (VALUES
      ('D1', 1, 1000::NUMERIC, 'EUR', 'u_rep_1', 'play'),
      ('D2', 2, 500, 'EUR', 'u_rep_2', 'play'),
      ('D3', 3, 2000, 'USD', 'u_rep_1', 'play'),
      ('D4', 4, NULL, 'EUR', 'u_rep_2', 'manual'),
      ('W1', 5, 3000, 'EUR', 'u_rep_1', 'play'),
      ('W2', 6, 1000, 'EUR', 'u_rep_2', 'play'),
      ('L1', 7, 500, 'EUR', 'u_rep_1', 'play'),
      ('L2', 8, 700, 'EUR', 'u_rep_2', 'manual'),
      ('L3', 9, NULL, 'EUR', 'u_rep_1', 'signal')
    ) AS t(k, n, amount, currency, owner, source)
  LOOP
    INSERT INTO ids VALUES (r.k, ('d4690000-0000-4000-8000-0000000000' || LPAD(r.n::TEXT, 2, '0'))::UUID);
    INSERT INTO public.deals (id, organization_id, company_id, name, stage, pipeline_id, amount, currency, owner_user_id, source_kind)
    VALUES ((SELECT id FROM ids WHERE k = r.k), 'org_crm_rep_a',
            ('c4690000-0000-4000-8000-0000000000' || LPAD(r.n::TEXT, 2, '0'))::UUID, r.k, 'LEAD', v_p, r.amount,
            r.currency, r.owner, r.source);
  END LOOP;
  UPDATE public.deals SET expected_close_date = '2027-01-15' WHERE id = (SELECT id FROM ids WHERE k = 'D1');
  UPDATE public.deals SET stage = 'NEGOTIATION', expected_close_date = '2027-01-20' WHERE id = (SELECT id FROM ids WHERE k = 'D3');
  UPDATE public.deals SET stage = 'MEETING_BOOKED' WHERE id IN (SELECT id FROM ids WHERE k IN ('D4', 'W1', 'L2'));
  UPDATE public.deals SET stage = 'NEGOTIATION' WHERE id = (SELECT id FROM ids WHERE k = 'L2');
  UPDATE public.deals SET created_at = NOW() - INTERVAL '30 days' WHERE id = (SELECT id FROM ids WHERE k = 'W1');
  UPDATE public.deals SET created_at = NOW() - INTERVAL '10 days' WHERE id = (SELECT id FROM ids WHERE k = 'W2');
  INSERT INTO public.deal_lines (organization_id, deal_id, offer_id, name, unit_price, position) VALUES
    ('org_crm_rep_a', (SELECT id FROM ids WHERE k = 'W1'), 'f4690000-0000-4000-8000-000000000001', 'One', 3000, 0),
    ('org_crm_rep_a', (SELECT id FROM ids WHERE k = 'W2'), 'f4690000-0000-4000-8000-000000000001', 'One', 500, 0),
    ('org_crm_rep_a', (SELECT id FROM ids WHERE k = 'W2'), 'f4690000-0000-4000-8000-000000000002', 'Two', 500, 1),
    ('org_crm_rep_a', (SELECT id FROM ids WHERE k = 'L1'), 'f4690000-0000-4000-8000-000000000002', 'Two', 500, 0);
  UPDATE public.deals SET stage = 'WON', close_reason_code = 'price' WHERE id = (SELECT id FROM ids WHERE k = 'W1');
  UPDATE public.deals SET stage = 'WON', close_reason_code = 'product_fit' WHERE id = (SELECT id FROM ids WHERE k = 'W2');
  UPDATE public.deals SET stage = 'LOST', close_reason_code = 'price', close_competitor = 'Acme' WHERE id = (SELECT id FROM ids WHERE k = 'L1');
  UPDATE public.deals SET stage = 'LOST', close_reason_code = 'competitor', close_competitor = ' Acme' WHERE id = (SELECT id FROM ids WHERE k = 'L2');
  UPDATE public.deals SET stage = 'LOST', close_reason_code = 'timing' WHERE id = (SELECT id FROM ids WHERE k = 'L3');
  PERFORM pg_temp.eq((SELECT COUNT(*) FROM public.deal_records WHERE pipeline_id = v_p), 5::BIGINT, 'setup five records');

  -- Medians: five records each with lead 0.0 days.
  PERFORM public.refresh_crm_stage_stats('org_crm_rep_a', v_p);
  -- D1 has been in lead 3 days (stuck: over the 0.0 median of 5), D2 untouched for 10 days, D2 one overdue task.
  UPDATE public.deals SET stage_updated_at = NOW() - INTERVAL '3 days' WHERE id = (SELECT id FROM ids WHERE k = 'D1');
  UPDATE public.deals SET last_activity_at = NOW() - INTERVAL '10 days', overdue_tasks = 1 WHERE id = (SELECT id FROM ids WHERE k = 'D2');
  INSERT INTO public.tasks (organization_id, title, status, deal_id, assigned_to_user_id, task_type, due_date) VALUES
    ('org_crm_rep_a', 'done', 'completed', (SELECT id FROM ids WHERE k = 'D1'), 'u_rep_1', 'call', NOW() - INTERVAL '1 day'),
    ('org_crm_rep_a', 'late', 'pending', (SELECT id FROM ids WHERE k = 'D2'), 'u_rep_2', 'call', NOW() - INTERVAL '1 day'),
    ('org_crm_rep_a', 'later', 'pending', (SELECT id FROM ids WHERE k = 'D2'), 'u_rep_2', 'call', NOW() + INTERVAL '1 day'),
    ('org_crm_rep_a', 'meeting', 'pending', (SELECT id FROM ids WHERE k = 'D1'), 'u_rep_1', 'meeting', NOW() + INTERVAL '2 days');
END $$;

-- 1. The pipeline report against the hand count.
DO $$
DECLARE
  v_p UUID := (SELECT id FROM ids WHERE k = 'p');
  v JSONB;
  h JSONB;
BEGIN
  v := public.crm_pipeline_report('org_crm_rep_a', v_p, CURRENT_DATE - 1, CURRENT_DATE + 1);
  h := v->'history';
  -- 2 won, 3 lost, 2 / 5 = 0.400; won cycles 30 and 10 = 20.0; won value EUR 3000 + 1000 = 4000, average 2000.
  PERFORM pg_temp.eq(h->'won', '2'::JSONB, '1 won');
  PERFORM pg_temp.eq(h->'lost', '3'::JSONB, '1 lost');
  PERFORM pg_temp.eq((h->>'win_rate')::NUMERIC, 0.400, '1 win rate');
  PERFORM pg_temp.eq((h->>'avg_cycle_days_won')::NUMERIC, 20.0, '1 cycle');
  PERFORM pg_temp.eq(h->'won_value', '[{"currency": "EUR", "value": 4000, "avg": 2000.00}]'::JSONB, '1 won value');
  -- Loss reasons: competitor 1, price 1, timing 1 (count, then code). Win reasons: price 1, product_fit 1.
  PERFORM pg_temp.eq((SELECT JSONB_AGG(x->>'code') FROM JSONB_ARRAY_ELEMENTS(h->'loss_reasons') x), '["competitor", "price", "timing"]'::JSONB, '1 loss reasons');
  PERFORM pg_temp.eq(h->'loss_reasons'->1->>'label', 'Price', '1 reason label');
  PERFORM pg_temp.eq((SELECT JSONB_AGG(x->>'code') FROM JSONB_ARRAY_ELEMENTS(h->'win_reasons') x), '["price", "product_fit"]'::JSONB, '1 win reasons');
  -- Acme twice (" Acme" trimmed).
  PERFORM pg_temp.eq(h->'competitors', '[{"name": "Acme", "count": 2}]'::JSONB, '1 competitors');
  -- Owners: u1 W1, L1, L3 = 1 won 2 lost; u2 W2, L2 = 1 won 1 lost. Sources: play W1 W2 L1; manual L2; signal L3.
  PERFORM pg_temp.eq(h->'by_owner', '[{"key": "u_rep_1", "won": 1, "lost": 2}, {"key": "u_rep_2", "won": 1, "lost": 1}]'::JSONB, '1 by owner');
  PERFORM pg_temp.eq(h->'by_source', '[{"key": "manual", "won": 0, "lost": 1}, {"key": "play", "won": 2, "lost": 1}, {"key": "signal", "won": 0, "lost": 1}]'::JSONB, '1 by source');
  -- Offers: One in W1, W2 = 2 won; Two in W2, L1 = 1 won 1 lost.
  PERFORM pg_temp.eq(h->'by_offer', '[{"offer_id": "f4690000-0000-4000-8000-000000000001", "name": "Offer One", "won": 2, "lost": 0}, {"offer_id": "f4690000-0000-4000-8000-000000000002", "name": "Offer Two", "won": 1, "lost": 1}]'::JSONB, '1 by offer');
  -- Conversion: lead reached by 5, moved on 3 (W1, W2, L2); meeting reached 2 (W1, L2), moved on 2; negotiation 1, 0.
  PERFORM pg_temp.eq((SELECT JSONB_AGG(JSONB_BUILD_ARRAY(x->'reached', x->'moved_on')) FROM JSONB_ARRAY_ELEMENTS(h->'conversion') x),
    '[[5, 3], [2, 2], [1, 0]]'::JSONB, '1 conversion');

  -- Open, live: lead EUR 2 deals 1500 weighted 150.00; meeting EUR 1 deal 0; negotiation USD 1 deal 2000 weighted 1200.00.
  PERFORM pg_temp.eq((SELECT JSONB_AGG(JSONB_BUILD_ARRAY(x->'currency', x->'count', x->'value', x->'weighted_value')) FROM JSONB_ARRAY_ELEMENTS(v->'open'->'by_stage') x),
    '[["EUR", 2, 1500, 150.00], ["EUR", 1, 0, 0.00], ["USD", 1, 2000, 1200.00]]'::JSONB, '1 open by stage');
  -- Forecast 2027-01: EUR 1 deal 1000 weighted 100.00; USD 1 deal 2000 weighted 1200.00.
  PERFORM pg_temp.eq(v->'open'->'forecast',
    '[{"month": "2027-01", "currency": "EUR", "count": 1, "value": 1000, "weighted_value": 100.00}, {"month": "2027-01", "currency": "USD", "count": 1, "value": 2000, "weighted_value": 1200.00}]'::JSONB, '1 forecast');
  -- Stuck: D1 only (3.0 days against 0.0 of 5).
  PERFORM pg_temp.eq(v->'open'->'stuck'->'count', '1'::JSONB, '1 stuck count');
  PERFORM pg_temp.eq(v->'open'->'stuck'->'deals'->0->>'deal_id', (SELECT id FROM ids WHERE k = 'D1')::TEXT, '1 stuck deal');
  -- Owners: u1 open D1, D3, 1 task done, 0 overdue; u2 open D2, D4, 0 done, 1 overdue.
  PERFORM pg_temp.eq(v->'owners', '[{"owner_user_id": "u_rep_1", "open_deals": 2, "tasks_done": 1, "tasks_overdue": 0}, {"owner_user_id": "u_rep_2", "open_deals": 2, "tasks_done": 0, "tasks_overdue": 1}]'::JSONB, '1 owners');
  -- Untouched: D2 first (10.0 days).
  PERFORM pg_temp.eq(v->'untouched'->0->>'deal_id', (SELECT id FROM ids WHERE k = 'D2')::TEXT, '1 untouched first');
  PERFORM pg_temp.eq((v->'untouched'->0->>'days_since_activity')::NUMERIC, 10.0, '1 untouched days');
  PERFORM pg_temp.eq(JSONB_ARRAY_LENGTH(v->'untouched'), 4, '1 four open deals');
  PERFORM pg_temp.eq(v->'trend', '[]'::JSONB, '1 no rollup yet');

  -- A period with no close: zero, no win rate.
  v := public.crm_pipeline_report('org_crm_rep_a', v_p, CURRENT_DATE - 30, CURRENT_DATE - 20);
  PERFORM pg_temp.eq(v->'history'->'won', '0'::JSONB, '1 empty period');
  PERFORM pg_temp.eq(v->'history'->'win_rate', 'null'::JSONB, '1 empty win rate');

  PERFORM pg_temp.refused(FORMAT($q$SELECT public.crm_pipeline_report('org_crm_rep_b', %L, CURRENT_DATE, CURRENT_DATE)$q$, v_p), 'P0002', 'pipeline_not_found');
  PERFORM pg_temp.refused(FORMAT($q$SELECT public.crm_pipeline_report('org_crm_rep_a', %L, CURRENT_DATE, CURRENT_DATE - 1)$q$, v_p), '22023', 'input_invalid');
END $$;

-- 2. The daily rollup of today against the hand count, then the trend and the workspace cards.
DO $$
DECLARE
  v_p UUID := (SELECT id FROM ids WHERE k = 'p');
  v_day DATE := (NOW() AT TIME ZONE 'UTC')::DATE;
  v_lead TEXT;
  s RECORD;
  v_cards JSONB;
  c JSONB;
BEGIN
  v_lead := public.crm_pipeline_stage_for_meaning(v_p, 'lead')::TEXT;

  -- Cards before any rollup: open numbers live.
  v_cards := public.crm_workspace_cards('org_crm_rep_a');
  SELECT x INTO c FROM JSONB_ARRAY_ELEMENTS(v_cards) x WHERE x->>'pipeline_id' = v_p::TEXT;
  PERFORM pg_temp.eq(c->>'open_as_of', 'live', '2 live before a rollup');
  PERFORM pg_temp.eq(c->'open', '[{"currency": "EUR", "count": 3, "value": 1500}, {"currency": "USD", "count": 1, "value": 2000}]'::JSONB, '2 live open');

  PERFORM pg_temp.eq(public.refresh_crm_pipeline_stats('org_crm_rep_a', v_p, v_day) > 0, TRUE, '2 rows written');
  -- Total EUR: open D1 D2 D4 = 3, 1500; entered 8 (eight EUR deals created today); won 2, 4000; lost 3, 500 + 700 = 1200.
  SELECT * INTO s FROM public.pipeline_daily_stats WHERE pipeline_id = v_p AND day = v_day AND stage_key = 'total' AND currency = 'EUR';
  PERFORM pg_temp.eq(ARRAY[s.open_count, s.entered, s."left", s.won_count, s.lost_count], ARRAY[3, 8, 0, 2, 3], '2 total EUR counts');
  PERFORM pg_temp.eq(ARRAY[s.open_value, s.won_value, s.lost_value], ARRAY[1500, 4000, 1200]::NUMERIC[], '2 total EUR values');
  -- Total USD: D3 open 2000, entered 1.
  SELECT * INTO s FROM public.pipeline_daily_stats WHERE pipeline_id = v_p AND day = v_day AND stage_key = 'total' AND currency = 'USD';
  PERFORM pg_temp.eq(ARRAY[s.open_count, s.entered, s.won_count, s.lost_count], ARRAY[1, 1, 0, 0], '2 total USD');
  -- Lead EUR: open D1 D2 = 2, 1500; entered 8 (created at lead); left 6 (D4, W1, W2, L1, L2, L3 moved on or closed).
  SELECT * INTO s FROM public.pipeline_daily_stats WHERE pipeline_id = v_p AND day = v_day AND stage_key = v_lead AND currency = 'EUR';
  PERFORM pg_temp.eq(ARRAY[s.open_count, s.entered, s."left"], ARRAY[2, 8, 6], '2 lead EUR');
  -- Won EUR row: 2, 4000. Lost EUR row: 3, 1200.
  PERFORM pg_temp.eq((SELECT ARRAY[won_count::NUMERIC, won_value] FROM public.pipeline_daily_stats WHERE pipeline_id = v_p AND day = v_day AND stage_key = 'won'), ARRAY[2, 4000]::NUMERIC[], '2 won row');
  PERFORM pg_temp.eq((SELECT ARRAY[lost_count::NUMERIC, lost_value] FROM public.pipeline_daily_stats WHERE pipeline_id = v_p AND day = v_day AND stage_key = 'lost'), ARRAY[3, 1200]::NUMERIC[], '2 lost row');
  -- A second refresh rewrites the day (no doubles).
  PERFORM public.refresh_crm_pipeline_stats('org_crm_rep_a', v_p, v_day);
  PERFORM pg_temp.eq((SELECT entered FROM public.pipeline_daily_stats WHERE pipeline_id = v_p AND day = v_day AND stage_key = 'total' AND currency = 'EUR'), 8, '2 refresh is idempotent');

  PERFORM pg_temp.eq(JSONB_ARRAY_LENGTH(public.crm_pipeline_report('org_crm_rep_a', v_p, v_day, v_day)->'trend'), 2, '2 trend EUR and USD');

  -- Cards after the rollup: the day; quarter 2 won 3 lost 0.400; stuck 1 (D1); overdue tasks 1 (D2).
  v_cards := public.crm_workspace_cards('org_crm_rep_a');
  SELECT x INTO c FROM JSONB_ARRAY_ELEMENTS(v_cards) x WHERE x->>'pipeline_id' = v_p::TEXT;
  PERFORM pg_temp.eq(c->>'open_as_of', v_day::TEXT, '2 rollup day');
  PERFORM pg_temp.eq(c->'open', '[{"currency": "EUR", "count": 3, "value": 1500}, {"currency": "USD", "count": 1, "value": 2000}]'::JSONB, '2 open from rollup');
  PERFORM pg_temp.eq(c->'quarter', '{"won": 2, "lost": 3, "win_rate": 0.400}'::JSONB, '2 quarter');
  PERFORM pg_temp.eq(c->'stuck', '1'::JSONB, '2 stuck');
  PERFORM pg_temp.eq(c->'overdue_tasks', '1'::JSONB, '2 overdue tasks');
  PERFORM pg_temp.eq(JSONB_ARRAY_LENGTH(v_cards), 2, '2 the default pipeline and Sales');
  PERFORM pg_temp.eq(public.crm_workspace_cards('org_crm_rep_b'), '[]'::JSONB, '2 B has none');
  PERFORM pg_temp.refused(FORMAT($q$SELECT public.refresh_crm_pipeline_stats('org_crm_rep_b', %L, CURRENT_DATE)$q$, v_p), 'P0002', 'pipeline_not_found');
END $$;

-- 3. The deal report of D1 against the hand count.
DO $$
DECLARE
  v_d1 UUID := (SELECT id FROM ids WHERE k = 'D1');
  v JSONB;
BEGIN
  INSERT INTO public.deal_activities (deal_id, organization_id, activity_type, title, metadata) VALUES
    (v_d1, 'org_crm_rep_a', 'email_out', 'Email sent', '{}'),
    (v_d1, 'org_crm_rep_a', 'email_out', 'Email sent', '{}'),
    (v_d1, 'org_crm_rep_a', 'linkedin_out', 'Message sent', '{}'),
    (v_d1, 'org_crm_rep_a', 'email_in', 'Reply', '{"sentiment": "POSITIVE"}'),
    (v_d1, 'org_crm_rep_a', 'linkedin_in', 'Reply', '{"sentiment": "NEGATIVE"}'),
    (v_d1, 'org_crm_rep_a', 'email_in', 'Reply', '{"sentiment": "positive"}'),
    (v_d1, 'org_crm_rep_a', 'call_connected', 'Call', '{}'),
    (v_d1, 'org_crm_rep_a', 'signal', 'Funding round', '{}');
  UPDATE public.deals SET amount = 1200 WHERE id = v_d1;
  v := public.crm_deal_report('org_crm_rep_a', v_d1);
  -- Emails out 2, LinkedIn out 1, calls 1, meetings 1 (the meeting task), emails in 2, LinkedIn in 1.
  PERFORM pg_temp.eq(v->'touches', '{"emails_out": 2, "linkedin_out": 1, "calls": 1, "meetings": 1, "emails_in": 2, "linkedin_in": 1}'::JSONB, '3 touches');
  -- Replies 3: positive 2, negative 1.
  PERFORM pg_temp.eq(v->'replies', '{"count": 3, "by_sentiment": {"positive": 2, "negative": 1}}'::JSONB, '3 replies');
  -- Tasks: done 1, open 1 (the meeting), overdue 0, cancelled 0.
  PERFORM pg_temp.eq(v->'tasks', '{"done": 1, "open": 1, "overdue": 0, "cancelled": 0}'::JSONB, '3 tasks');
  PERFORM pg_temp.eq(v->'signals'->'count', '1'::JSONB, '3 signals');
  PERFORM pg_temp.eq(v->'signals'->'recent'->0->>'title', 'Funding round', '3 signal title');
  PERFORM pg_temp.eq(JSONB_ARRAY_LENGTH(v->'value_changes'), 1, '3 one value change');
  PERFORM pg_temp.eq((v->'value_changes'->0->>'to_amount')::NUMERIC, 1200::NUMERIC, '3 value change to');
  -- Stage path: lead, with the lead median 0.0 of 5.
  PERFORM pg_temp.eq(v->'stage_path'->0->>'meaning', 'lead', '3 path');
  PERFORM pg_temp.eq((v->'stage_path'->0->>'stage_median_days')::NUMERIC, 0.0, '3 path median');
  PERFORM pg_temp.eq(v->'health'->>'state', 'at_risk', '3 health (3 days over a 0.0 median is over 2 times)');
  PERFORM pg_temp.eq(v->'record', 'null'::JSONB, '3 open: no record');
  -- A closed deal has its record and no health.
  v := public.crm_deal_report('org_crm_rep_a', (SELECT id FROM ids WHERE k = 'W1'));
  PERFORM pg_temp.eq(v->'record'->>'outcome', 'won', '3 record');
  PERFORM pg_temp.eq(v->'health', 'null'::JSONB, '3 closed: no health');
  PERFORM pg_temp.eq(JSONB_ARRAY_LENGTH(v->'stage_path'), 2, '3 W1 path lead, meeting');
  PERFORM pg_temp.refused(FORMAT($q$SELECT public.crm_deal_report('org_crm_rep_b', %L)$q$, v_d1), 'P0002', 'deal_not_found');
END $$;

-- 4. Lessons: lines with their deals, the hidden line kept hidden on a rebuild and absent for writers.
DO $$
DECLARE
  v_p UUID := (SELECT id FROM ids WHERE k = 'p');
  l public.pipeline_lessons;
  v_read JSONB;
  v_line_b UUID;
  v_lines JSONB;
BEGIN
  v_lines := JSONB_BUILD_ARRAY(
    JSONB_BUILD_OBJECT('line', 'Won deals bought Offer One: 2 of 5.', 'deal_ids', (SELECT JSONB_AGG(id) FROM ids WHERE k IN ('W1', 'W2', 'L1'))),
    JSONB_BUILD_OBJECT('line', 'Lost on price or competitor: 3 of 5.', 'deal_ids', (SELECT JSONB_AGG(id) FROM ids WHERE k IN ('L1', 'L2', 'L3'))));
  l := public.save_crm_pipeline_lessons('org_crm_rep_a', v_p, 5, NOW(), NULL, v_lines);
  PERFORM pg_temp.eq(l.closed_deals, 5, '4 closed deals');
  PERFORM pg_temp.eq((SELECT COUNT(*) FROM public.pipeline_lesson_lines WHERE lesson_id = l.id), 2::BIGINT, '4 two lines');
  PERFORM pg_temp.eq((SELECT deal_count FROM public.pipeline_lesson_lines WHERE lesson_id = l.id AND position = 0), 3, '4 deal count');

  v_line_b := (SELECT id FROM public.pipeline_lesson_lines WHERE lesson_id = l.id AND position = 1);
  PERFORM public.set_crm_lesson_line_hidden('org_crm_rep_a', v_line_b, 'u_rep_1', TRUE);
  v_read := public.crm_pipeline_lessons('org_crm_rep_a', ARRAY[v_p]);
  PERFORM pg_temp.eq(JSONB_ARRAY_LENGTH(v_read->0->'lines'), 1, '4 writers do not get the hidden line');
  v_read := public.crm_pipeline_lessons('org_crm_rep_a', ARRAY[v_p], TRUE, TRUE);
  PERFORM pg_temp.eq(JSONB_ARRAY_LENGTH(v_read->0->'lines'), 2, '4 the Knowledge Brain sees both');

  -- A rebuild with the same line (other case and spaces) keeps it hidden, by the same user.
  v_lines := JSONB_BUILD_ARRAY(
    JSONB_BUILD_OBJECT('line', '  LOST ON PRICE OR COMPETITOR: 3 of 5.  ', 'deal_ids', (SELECT JSONB_AGG(id) FROM ids WHERE k IN ('L1', 'L2', 'L3'))));
  l := public.save_crm_pipeline_lessons('org_crm_rep_a', v_p, 5, NOW(), NULL, v_lines);
  PERFORM pg_temp.eq((SELECT ARRAY[hidden::TEXT, hidden_by_user_id] FROM public.pipeline_lesson_lines WHERE lesson_id = l.id), ARRAY['true', 'u_rep_1'], '4 still hidden');
  PERFORM pg_temp.eq((SELECT COUNT(*) FROM public.pipeline_lessons WHERE organization_id = 'org_crm_rep_a'), 1::BIGINT, '4 one lesson row');
  PERFORM pg_temp.eq(public.crm_pipeline_lessons('org_crm_rep_a', ARRAY[v_p])->0->'lines', '[]'::JSONB, '4 writers get no line');

  -- The workspace summary (pipeline NULL), read with the pipeline's.
  PERFORM public.save_crm_pipeline_lessons('org_crm_rep_a', NULL, 5, NOW(), NULL,
    JSONB_BUILD_ARRAY(JSONB_BUILD_OBJECT('line', 'Offer One wins in Sales.', 'deal_ids', (SELECT JSONB_AGG(id) FROM ids WHERE k IN ('W1', 'W2', 'L1')))));
  v_read := public.crm_pipeline_lessons('org_crm_rep_a', ARRAY[v_p]);
  PERFORM pg_temp.eq(JSONB_ARRAY_LENGTH(v_read), 2, '4 summary and pipeline');
  PERFORM pg_temp.eq(v_read->0->'pipeline_id', 'null'::JSONB, '4 summary first');
  PERFORM pg_temp.eq(JSONB_ARRAY_LENGTH(public.crm_pipeline_lessons('org_crm_rep_a', ARRAY[v_p], FALSE)), 1, '4 without the summary');

  -- Refusals.
  PERFORM pg_temp.refused(FORMAT($q$SELECT public.save_crm_pipeline_lessons('org_crm_rep_a', %L, 5, NOW(), NULL, %L)$q$, v_p,
    JSONB_BUILD_ARRAY(JSONB_BUILD_OBJECT('line', 'Two deals', 'deal_ids', (SELECT JSONB_AGG(id) FROM ids WHERE k IN ('W1', 'W2')))))::TEXT, '22023', 'line_too_few_deals');
  PERFORM pg_temp.refused(FORMAT($q$SELECT public.save_crm_pipeline_lessons('org_crm_rep_a', %L, 5, NOW(), NULL, %L)$q$, v_p,
    JSONB_BUILD_ARRAY(JSONB_BUILD_OBJECT('line', 'An open deal', 'deal_ids', (SELECT JSONB_AGG(id) FROM ids WHERE k IN ('W1', 'W2', 'D1')))))::TEXT, '22023', 'deal_not_in_scope');
  PERFORM pg_temp.refused(FORMAT($q$SELECT public.save_crm_pipeline_lessons('org_crm_rep_a', %L, 5, NOW(), NULL, '[{"line": ""}]')$q$, v_p), '22023', 'lines_invalid');
  PERFORM pg_temp.refused(FORMAT($q$SELECT public.save_crm_pipeline_lessons('org_crm_rep_b', %L, 5, NOW(), NULL, '[]')$q$, v_p), 'P0002', 'pipeline_not_found');
  PERFORM pg_temp.refused(FORMAT($q$SELECT public.set_crm_lesson_line_hidden('org_crm_rep_b', %L, 'u_rep_1', FALSE)$q$, v_line_b), 'P0002', 'line_not_found');
  PERFORM pg_temp.eq(public.crm_pipeline_lessons('org_crm_rep_b', ARRAY[v_p]), '[]'::JSONB, '4 B reads none');
END $$;

-- 5. Lessons due: a pipeline on its weekday with 10 closed deals and a close since the last build; not at 9, not
--    on another day, not after a build.
DO $$
DECLARE
  v_q UUID;
  v_due_day TIMESTAMPTZ;
  v_other_day TIMESTAMPTZ;
  n INTEGER;
  v_deal UUID;
BEGIN
  v_q := (public.create_crm_pipeline('org_crm_rep_a', 'u_rep_1', 'Ten', 'new_business', '[{"name":"Lead","meaning":"lead"}]')).id;
  FOR n IN 1..10 LOOP
    v_deal := ('d4690000-0000-4000-8000-0000000001' || LPAD(n::TEXT, 2, '0'))::UUID;
    INSERT INTO public.deals (id, organization_id, company_id, name, stage, pipeline_id, currency)
    VALUES (v_deal, 'org_crm_rep_a', ('c4690000-0000-4000-8000-0000000000' || LPAD((n + 10)::TEXT, 2, '0'))::UUID,
            'Ten ' || n, 'LEAD', v_q, 'EUR');
    UPDATE public.deals SET stage = 'LOST', close_reason_code = 'timing' WHERE id = v_deal;
  END LOOP;
  -- A day of the coming week with the pipeline's weekday, at noon UTC; and the day after it.
  v_due_day := ((DATE_TRUNC('week', NOW() AT TIME ZONE 'UTC') + MAKE_INTERVAL(days => public.crm_pipeline_lessons_isodow(v_q) - 1, hours => 12 + 24 * 7)) AT TIME ZONE 'UTC');
  v_other_day := v_due_day + INTERVAL '1 day';

  PERFORM pg_temp.eq((SELECT ARRAY_AGG(pipeline_id) FROM public.crm_lessons_due('org_crm_rep_a', v_due_day) WHERE pipeline_id = v_q), ARRAY[v_q], '5 due on its day');
  PERFORM pg_temp.eq((SELECT closed_deals FROM public.crm_lessons_due('org_crm_rep_a', v_due_day) WHERE pipeline_id = v_q), 10, '5 ten closed');
  PERFORM pg_temp.eq((SELECT COUNT(*) FROM public.crm_lessons_due('org_crm_rep_a', v_other_day) WHERE pipeline_id = v_q), 0::BIGINT, '5 not the next day');
  PERFORM pg_temp.eq((SELECT COUNT(*) FROM public.crm_lessons_due('org_crm_rep_a', v_due_day) WHERE pipeline_id = (SELECT id FROM ids WHERE k = 'p')), 0::BIGINT, '5 Sales has 5 closed: never due');
  PERFORM pg_temp.eq((SELECT COUNT(*) FROM public.crm_lessons_due('org_crm_rep_b', v_due_day)), 0::BIGINT, '5 B none');

  -- After a build with the last close, not due; nine closed deals, not due.
  PERFORM public.save_crm_pipeline_lessons('org_crm_rep_a', v_q, 10,
    (SELECT MAX(closed_at) FROM public.deal_records WHERE pipeline_id = v_q), NULL, '[]');
  PERFORM pg_temp.eq((SELECT COUNT(*) FROM public.crm_lessons_due('org_crm_rep_a', v_due_day) WHERE pipeline_id = v_q), 0::BIGINT, '5 built');
  DELETE FROM public.pipeline_lessons WHERE pipeline_id = v_q;
  UPDATE public.deals SET stage = 'LEAD', close_reason_code = NULL WHERE id = 'd4690000-0000-4000-8000-000000000101';
  PERFORM pg_temp.eq((SELECT COUNT(*) FROM public.crm_lessons_due('org_crm_rep_a', v_due_day) WHERE pipeline_id = v_q), 0::BIGINT, '5 nine closed');
END $$;

-- 6. Security (house rule 4).
DO $$
BEGIN
  PERFORM pg_temp.eq((SELECT COUNT(*) FROM pg_class WHERE relname IN ('pipeline_daily_stats', 'pipeline_lessons', 'pipeline_lesson_lines') AND relrowsecurity), 3::BIGINT, '6 rls');
  PERFORM pg_temp.eq((SELECT COUNT(*) FROM information_schema.role_table_grants WHERE table_name IN ('pipeline_daily_stats', 'pipeline_lessons', 'pipeline_lesson_lines') AND grantee IN ('anon', 'authenticated')), 0::BIGINT, '6 no table grants');
  PERFORM pg_temp.eq((SELECT BOOL_AND(prosecdef) FROM pg_proc WHERE proname IN ('refresh_crm_pipeline_stats', 'save_crm_pipeline_lessons', 'set_crm_lesson_line_hidden', 'crm_pipeline_lessons', 'crm_lessons_due', 'crm_deal_report', 'crm_pipeline_report', 'crm_workspace_cards')), TRUE, '6 security definer');
  PERFORM pg_temp.eq((SELECT COUNT(*) FROM pg_proc WHERE proname IN ('refresh_crm_pipeline_stats', 'save_crm_pipeline_lessons', 'set_crm_lesson_line_hidden', 'crm_pipeline_lessons', 'crm_lessons_due', 'crm_deal_report', 'crm_pipeline_report', 'crm_workspace_cards') AND HAS_FUNCTION_PRIVILEGE('authenticated', oid, 'EXECUTE')), 0::BIGINT, '6 no execute for authenticated');
END $$;

ROLLBACK;
\echo 'crm-reports-lessons contract passed.'
