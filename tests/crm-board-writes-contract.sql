\set ON_ERROR_STOP on

-- 473 (CRM DB-7b): the board's writes. update_crm_deal takes pipeline_stage_id; crm_board_columns counts and sums per
-- column and currency; set_crm_deal_lines, set_crm_deal_people, set_crm_deal_labels replace a set with one activity.
-- Run with tests/run-crm-board-contract.sh. Everything rolls back.
BEGIN;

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
      RAISE EXCEPTION 'expected % % for [%], got % % %', p_state, p_detail, LEFT(p_sql, 160), v_state, v_detail,
        SQLERRM;
    END IF;
    RETURN COALESCE(v_hint, '');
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

INSERT INTO public.organization (id, name) VALUES ('org_crm_board_a', 'Board A'), ('org_crm_board_b', 'Board B');
INSERT INTO public."user" (id, email) VALUES ('u_board', 'Owner'), ('u_board_2', 'Second'), ('u_board_out', 'Out');
INSERT INTO public.user_organizations (user_id, organization_id) VALUES
  ('u_board', 'org_crm_board_a'), ('u_board_2', 'org_crm_board_a'), ('u_board_out', 'org_crm_board_b');
INSERT INTO public.companies (id, organization_id, name)
SELECT ('c4730000-0000-4000-8000-0000000000' || LPAD(n::TEXT, 2, '0'))::UUID, 'org_crm_board_a', 'Company ' || n
FROM GENERATE_SERIES(1, 12) n;
INSERT INTO public.companies (id, organization_id, name) VALUES ('c4730000-0000-4000-8000-000000000099', 'org_crm_board_b', 'B co');
INSERT INTO public.contacts (id, organization_id, name) VALUES
  ('a4730000-0000-4000-8000-000000000001', 'org_crm_board_a', 'Mia Main'),
  ('a4730000-0000-4000-8000-000000000002', 'org_crm_board_a', 'Carl Champion'),
  ('a4730000-0000-4000-8000-000000000003', 'org_crm_board_a', 'Dora Decider'),
  ('a4730000-0000-4000-8000-000000000099', 'org_crm_board_b', 'Other Workspace');
INSERT INTO public.company_contacts (organization_id, company_id, contact_id) VALUES
  ('org_crm_board_a', 'c4730000-0000-4000-8000-000000000001', 'a4730000-0000-4000-8000-000000000001');
INSERT INTO public.campaigns (id, organization_id, name) VALUES
  ('e4730000-0000-4000-8000-000000000001', 'org_crm_board_a', 'Play one');
INSERT INTO public.offers (id, organization_id, name, price, currency) VALUES
  ('f4730000-0000-4000-8000-000000000001', 'org_crm_board_a', 'Licence', 400, 'EUR'),
  ('f4730000-0000-4000-8000-000000000002', 'org_crm_board_a', 'Setup USD', 900, 'USD'),
  ('f4730000-0000-4000-8000-000000000099', 'org_crm_board_b', 'B offer', 10, 'EUR');
INSERT INTO public.deal_labels (id, organization_id, name, is_active) VALUES
  ('b4730000-0000-4000-8000-000000000001', 'org_crm_board_a', 'Hot', TRUE),
  ('b4730000-0000-4000-8000-000000000002', 'org_crm_board_a', 'Partner', TRUE),
  ('b4730000-0000-4000-8000-000000000003', 'org_crm_board_a', 'Old', FALSE),
  ('b4730000-0000-4000-8000-000000000099', 'org_crm_board_b', 'B label', TRUE);

CREATE TEMP TABLE ids (k TEXT PRIMARY KEY, id UUID);

-- 0. A pipeline with two lead stages, a presentation and a negotiation stage; the default pipeline beside it.
DO $$
DECLARE
  v public.pipelines;
  v_b UUID;
BEGIN
  INSERT INTO ids VALUES ('default', public.ensure_crm_default_pipeline('org_crm_board_a'));
  v := public.create_crm_pipeline('org_crm_board_a', 'u_board', 'Big deals', 'new_business',
    '[{"name":"Qualify","meaning":"lead"},{"name":"Discovery","meaning":"lead"},
      {"name":"Demo","meaning":"presentation"},{"name":"Terms","meaning":"negotiation"}]');
  INSERT INTO ids VALUES ('big', v.id);
  INSERT INTO ids SELECT 'big_' || s.position, s.id FROM public.pipeline_stages s WHERE s.pipeline_id = v.id;
  INSERT INTO ids SELECT 'def_lead', s.id FROM public.pipeline_stages s
    WHERE s.pipeline_id = (SELECT id FROM ids WHERE k = 'default') AND s.meaning = 'lead' ORDER BY s.position LIMIT 1;
  v_b := public.ensure_crm_default_pipeline('org_crm_board_b');
  INSERT INTO ids SELECT 'b_lead', s.id FROM public.pipeline_stages s WHERE s.pipeline_id = v_b ORDER BY s.position LIMIT 1;
  INSERT INTO ids VALUES ('b_pipeline', v_b);

  INSERT INTO public.deals (id, organization_id, company_id, name, stage, owner_user_id, primary_contact_id, amount,
                            currency, pipeline_id, source_kind)
  VALUES ('d4730000-0000-4000-8000-000000000001', 'org_crm_board_a', 'c4730000-0000-4000-8000-000000000001',
          'Deal one', 'LEAD', 'u_board', 'a4730000-0000-4000-8000-000000000001', 1000, 'EUR', v.id, 'manual');
  PERFORM pg_temp.eq((SELECT pipeline_stage_id FROM public.deals WHERE id = 'd4730000-0000-4000-8000-000000000001'),
                     (SELECT id FROM ids WHERE k = 'big_0'), '0 starts at the first lead stage');
END $$;

-- 1. A move between two stages of one meaning: deals.stage stays, the stage id moves, the time is stamped, no
--    stage_change row (reports read meanings).
DO $$
DECLARE
  d public.deals;
  v_rows BIGINT;
BEGIN
  UPDATE public.deals SET stage_updated_at = NOW() - INTERVAL '3 days' WHERE id = 'd4730000-0000-4000-8000-000000000001';
  SELECT COUNT(*) INTO v_rows FROM public.deal_activities WHERE deal_id = 'd4730000-0000-4000-8000-000000000001';
  d := public.update_crm_deal('d4730000-0000-4000-8000-000000000001', 'org_crm_board_a', 'u_board',
                              JSONB_BUILD_OBJECT('pipeline_stage_id', (SELECT id FROM ids WHERE k = 'big_1')));
  PERFORM pg_temp.eq(d.stage, 'LEAD', '1 stage');
  PERFORM pg_temp.eq(d.pipeline_stage_id, (SELECT id FROM ids WHERE k = 'big_1'), '1 stage id');
  PERFORM pg_temp.eq(d.stage_updated_at, NOW(), '1 stamped');
  PERFORM pg_temp.eq((SELECT COUNT(*) FROM public.deal_activities WHERE deal_id = d.id), v_rows, '1 no activity row');
END $$;

-- 2. A move to another meaning: deals.stage follows, one stage_change row with the stage ids.
DO $$
DECLARE
  d public.deals;
  a RECORD;
BEGIN
  d := public.update_crm_deal('d4730000-0000-4000-8000-000000000001', 'org_crm_board_a', 'u_board',
                              JSONB_BUILD_OBJECT('pipeline_stage_id', (SELECT id FROM ids WHERE k = 'big_2')));
  PERFORM pg_temp.eq(d.stage, 'PRESENTATION', '2 stage');
  PERFORM pg_temp.eq(d.pipeline_stage_id, (SELECT id FROM ids WHERE k = 'big_2'), '2 stage id');
  SELECT COUNT(*) AS n, MAX(metadata->>'from_stage_id') AS f, MAX(metadata->>'to_stage_id') AS t,
         MAX(actor_user_id) AS who
  INTO a
  FROM public.deal_activities
  WHERE deal_id = d.id AND activity_type = 'stage_change' AND metadata->>'from' = 'LEAD'
    AND metadata->>'to' = 'PRESENTATION';
  PERFORM pg_temp.eq(a.n, 1::BIGINT, '2 one stage_change');
  PERFORM pg_temp.eq(a.f, (SELECT id FROM ids WHERE k = 'big_1')::TEXT, '2 from stage id');
  PERFORM pg_temp.eq(a.t, (SELECT id FROM ids WHERE k = 'big_2')::TEXT, '2 to stage id');
  PERFORM pg_temp.eq(a.who, 'u_board', '2 actor');
END $$;

-- 3. Refusals of the move.
DO $$
DECLARE
  v_hint TEXT;
  v_sql TEXT := 'SELECT public.update_crm_deal(''d4730000-0000-4000-8000-000000000001'', ''org_crm_board_a'', ''u_board'', ';
BEGIN
  v_hint := pg_temp.refused(v_sql || QUOTE_LITERAL(JSONB_BUILD_OBJECT('pipeline_stage_id',
              (SELECT id FROM ids WHERE k = 'def_lead'))::TEXT) || '::JSONB)', '23514', 'stage_other_pipeline');
  PERFORM pg_temp.eq(v_hint::JSONB->>'pipeline_id', (SELECT id FROM ids WHERE k = 'big')::TEXT, '3 hint pipeline');
  PERFORM pg_temp.eq(v_hint::JSONB->>'stage_id', (SELECT id FROM ids WHERE k = 'def_lead')::TEXT, '3 hint stage');
  PERFORM pg_temp.refused(v_sql || QUOTE_LITERAL(JSONB_BUILD_OBJECT('pipeline_stage_id',
            (SELECT id FROM ids WHERE k = 'b_lead'))::TEXT) || '::JSONB)', '23514', 'stage_other_pipeline');
  PERFORM pg_temp.refused(v_sql || '''{"pipeline_stage_id": "00000000-0000-4000-8000-000000000000"}''::JSONB)',
                          '23514', 'stage_other_pipeline');
  PERFORM pg_temp.refused(v_sql || '''{"pipeline_stage_id": "not a stage"}''::JSONB)', '22023', 'pipeline_stage_invalid');
  PERFORM pg_temp.refused(v_sql || '''{"pipeline_stage_id": 7}''::JSONB)', '22023', 'pipeline_stage_invalid');
  PERFORM pg_temp.refused(v_sql || '''{"pipeline_stage_id": null}''::JSONB)', '22023', 'pipeline_stage_invalid');
  PERFORM pg_temp.refused(v_sql || QUOTE_LITERAL(JSONB_BUILD_OBJECT('pipeline_stage_id',
            (SELECT id FROM ids WHERE k = 'big_3'), 'stage', 'NEGOTIATION')::TEXT) || '::JSONB)',
            '22023', 'stage_and_pipeline_stage');
  PERFORM pg_temp.eq((SELECT stage FROM public.deals WHERE id = 'd4730000-0000-4000-8000-000000000001'),
                     'PRESENTATION', '3 unchanged');
END $$;

-- 4. Old calls answer as before: a stage by meaning, a close with a reason; a closed deal moved to a stage reopens
--    there; the five-argument form takes the key too.
DO $$
DECLARE
  d public.deals;
BEGIN
  d := public.update_crm_deal('d4730000-0000-4000-8000-000000000001', 'org_crm_board_a', 'u_board',
                              '{"stage": "NEGOTIATION"}');
  PERFORM pg_temp.eq(d.pipeline_stage_id, (SELECT id FROM ids WHERE k = 'big_3'), '4 old way picks the stage');
  PERFORM public.ensure_crm_close_reasons('org_crm_board_a');
  d := public.update_crm_deal('d4730000-0000-4000-8000-000000000001', 'org_crm_board_a', 'u_board',
                              JSONB_BUILD_OBJECT('stage', 'LOST', 'close_reason_code',
                                (SELECT code FROM public.close_reasons WHERE organization_id = 'org_crm_board_a'
                                   AND outcome = 'lost' AND is_active AND NOT is_system ORDER BY code LIMIT 1)));
  PERFORM pg_temp.eq(d.stage, 'LOST', '4 lost');
  PERFORM pg_temp.eq(d.closed_at IS NOT NULL, TRUE, '4 closed');
  d := public.update_crm_deal('d4730000-0000-4000-8000-000000000001', 'org_crm_board_a', 'u_board',
                              JSONB_BUILD_OBJECT('pipeline_stage_id', (SELECT id FROM ids WHERE k = 'big_1')),
                              'Came back');
  PERFORM pg_temp.eq(d.stage, 'LEAD', '4 reopened');
  PERFORM pg_temp.eq(d.pipeline_stage_id, (SELECT id FROM ids WHERE k = 'big_1'), '4 reopened at the stage');
  PERFORM pg_temp.eq(d.closed_at, NULL::TIMESTAMPTZ, '4 open again');
  PERFORM pg_temp.eq((SELECT metadata->>'to_stage_id' FROM public.deal_activities
                      WHERE deal_id = d.id AND activity_type = 'stage_change' AND metadata->>'from' = 'LOST'),
                     (SELECT id FROM ids WHERE k = 'big_1')::TEXT, '4 reopen row has the stage id');
END $$;

-- 5. crm_board_columns: one row per column and currency, with the board's filters.
DO $$
DECLARE
  v_big UUID := (SELECT id FROM ids WHERE k = 'big');
  r RECORD;
BEGIN
  INSERT INTO public.deals (id, organization_id, company_id, name, stage, owner_user_id, amount, currency, pipeline_id,
                            pipeline_stage_id, source_campaign_id, source_kind)
  VALUES
    ('d4730000-0000-4000-8000-000000000002', 'org_crm_board_a', 'c4730000-0000-4000-8000-000000000002', 'Alpha 100%',
     'LEAD', 'u_board', 200, 'EUR', v_big, (SELECT id FROM ids WHERE k = 'big_1'), 'e4730000-0000-4000-8000-000000000001', 'play'),
    ('d4730000-0000-4000-8000-000000000003', 'org_crm_board_a', 'c4730000-0000-4000-8000-000000000003', 'Beta',
     'LEAD', 'u_board_2', 50, 'USD', v_big, (SELECT id FROM ids WHERE k = 'big_1'), NULL, 'manual'),
    ('d4730000-0000-4000-8000-000000000004', 'org_crm_board_a', 'c4730000-0000-4000-8000-000000000004', 'Gamma',
     'LEAD', 'u_board_2', NULL, 'USD', v_big, (SELECT id FROM ids WHERE k = 'big_1'), NULL, 'manual'),
    ('d4730000-0000-4000-8000-000000000005', 'org_crm_board_a', 'c4730000-0000-4000-8000-000000000005', 'Delta',
     'PRESENTATION', 'u_board', 300, 'EUR', v_big, NULL, NULL, 'manual'),
    ('d4730000-0000-4000-8000-000000000006', 'org_crm_board_a', 'c4730000-0000-4000-8000-000000000006', 'Won one',
     'LEAD', 'u_board', 700, 'EUR', v_big, NULL, NULL, 'manual'),
    ('d4730000-0000-4000-8000-000000000007', 'org_crm_board_a', 'c4730000-0000-4000-8000-000000000007', 'Default deal',
     'LEAD', 'u_board', 5, 'EUR', NULL, NULL, NULL, 'manual');
  UPDATE public.deals SET stage = 'WON', close_reason_code = (SELECT code FROM public.close_reasons
    WHERE organization_id = 'org_crm_board_a' AND outcome = 'won' AND is_active AND NOT is_system ORDER BY code LIMIT 1)
  WHERE id = 'd4730000-0000-4000-8000-000000000006';

  -- Deal one is at big_1 (LEAD, 1000 EUR).
  CREATE TEMP TABLE cols AS SELECT * FROM public.crm_board_columns('org_crm_board_a', v_big);
  PERFORM pg_temp.eq((SELECT COUNT(*) FROM cols), 4::BIGINT, '5 rows');
  SELECT * INTO r FROM cols WHERE column_key = (SELECT id FROM ids WHERE k = 'big_1')::TEXT AND currency = 'EUR';
  PERFORM pg_temp.eq(r.deal_count, 2, '5 big_1 EUR count');
  PERFORM pg_temp.eq(r.amount_sum, 1200::NUMERIC, '5 big_1 EUR sum');
  SELECT * INTO r FROM cols WHERE column_key = (SELECT id FROM ids WHERE k = 'big_1')::TEXT AND currency = 'USD';
  PERFORM pg_temp.eq(r.deal_count, 2, '5 big_1 USD count (one without amount)');
  PERFORM pg_temp.eq(r.amount_sum, 50::NUMERIC, '5 big_1 USD sum');
  SELECT * INTO r FROM cols WHERE column_key = (SELECT id FROM ids WHERE k = 'big_2')::TEXT;
  PERFORM pg_temp.eq(r.deal_count, 1, '5 big_2 count');
  SELECT * INTO r FROM cols WHERE column_key = 'WON';
  PERFORM pg_temp.eq((r.deal_count, r.amount_sum), (1, 700::NUMERIC), '5 won');
  DROP TABLE cols;

  PERFORM pg_temp.eq((SELECT SUM(deal_count) FROM public.crm_board_columns('org_crm_board_a', v_big, 'u_board_2')),
                     2::BIGINT, '5 owner');
  PERFORM pg_temp.eq((SELECT SUM(deal_count) FROM public.crm_board_columns('org_crm_board_a', v_big, NULL,
                        'e4730000-0000-4000-8000-000000000001')), 1::BIGINT, '5 play');
  PERFORM pg_temp.eq((SELECT SUM(deal_count) FROM public.crm_board_columns('org_crm_board_a', v_big, NULL, NULL,
                        '100%')), 1::BIGINT, '5 search with %');
  PERFORM pg_temp.eq((SELECT SUM(deal_count) FROM public.crm_board_columns('org_crm_board_a', v_big, NULL, NULL,
                        '%')), 1::BIGINT, '5 a bare % is literal');
  PERFORM pg_temp.eq((SELECT SUM(deal_count) FROM public.crm_board_columns('org_crm_board_a', v_big, NULL, NULL,
                        'ALPHA')), 1::BIGINT, '5 search ignores case');
  PERFORM pg_temp.eq((SELECT SUM(deal_count) FROM public.crm_board_columns('org_crm_board_a', v_big, NULL, NULL,
                        NULL, 'open')), 5::BIGINT, '5 open');
  PERFORM pg_temp.eq((SELECT SUM(deal_count) FROM public.crm_board_columns('org_crm_board_a', v_big, NULL, NULL,
                        NULL, 'closed')), 1::BIGINT, '5 closed');
  PERFORM pg_temp.eq((SELECT SUM(deal_count) FROM public.crm_board_columns('org_crm_board_a',
                        (SELECT id FROM ids WHERE k = 'default'))), 1::BIGINT, '5 the default pipeline alone');
  PERFORM pg_temp.refused(FORMAT('SELECT * FROM public.crm_board_columns(%L, %L, NULL, NULL, NULL, %L)',
                          'org_crm_board_a', v_big, 'won'), '22023', 'status_invalid');
  PERFORM pg_temp.refused(FORMAT('SELECT * FROM public.crm_board_columns(%L, %L)', 'org_crm_board_b', v_big),
                          'P0002', 'pipeline_not_found');
END $$;

-- 6. set_crm_deal_lines: the set is replaced, the amount summed once, one lines_change row; the same set again
--    changes nothing; an empty set keeps the amount; refusals name the row.
DO $$
DECLARE
  v JSONB;
  v_deal UUID := 'd4730000-0000-4000-8000-000000000002';
  v_amount_rows BIGINT;
  v_sql TEXT := 'SELECT public.set_crm_deal_lines(''org_crm_board_a'', ''d4730000-0000-4000-8000-000000000002'', ''u_board'', ';
BEGIN
  v := public.set_crm_deal_lines('org_crm_board_a', v_deal, 'u_board', '[
    {"offer_id": "f4730000-0000-4000-8000-000000000001", "quantity": 2},
    {"name": "Training", "quantity": 1.5, "unit_price": 100, "discount_percent": 10},
    {"offer_id": "f4730000-0000-4000-8000-000000000002", "name": "Setup", "unit_price": 50}
  ]');
  PERFORM pg_temp.eq((v->>'changed')::BOOLEAN, TRUE, '6 changed');
  PERFORM pg_temp.eq((v->>'amount')::NUMERIC, 985::NUMERIC, '6 amount = 800 + 135 + 50');
  PERFORM pg_temp.eq(JSONB_ARRAY_LENGTH(v->'lines'), 3, '6 three lines');
  PERFORM pg_temp.eq(v->'lines'->0->>'name', 'Licence', '6 offer name');
  PERFORM pg_temp.eq((v->'lines'->0->>'unit_price')::NUMERIC, 400::NUMERIC, '6 offer price');
  PERFORM pg_temp.eq((v->'lines'->2->>'position')::INTEGER, 2, '6 position');
  PERFORM pg_temp.eq((SELECT amount FROM public.deals WHERE id = v_deal), 985::NUMERIC, '6 deal amount');
  PERFORM pg_temp.eq((SELECT COUNT(*) FROM public.deal_activities WHERE deal_id = v_deal AND activity_type = 'amount_change'),
                     1::BIGINT, '6 one amount_change');
  PERFORM pg_temp.eq((SELECT COUNT(*) FROM public.deal_activities WHERE deal_id = v_deal AND activity_type = 'lines_change'),
                     1::BIGINT, '6 one lines_change');
  PERFORM pg_temp.eq((SELECT metadata FROM public.deal_activities WHERE deal_id = v_deal AND activity_type = 'lines_change'),
                     '{"from_count": 0, "to_count": 3, "from_amount": 200, "to_amount": 985, "currency": "EUR"}'::JSONB,
                     '6 lines_change metadata');

  -- The same set read back (with ids) changes nothing.
  v := public.set_crm_deal_lines('org_crm_board_a', v_deal, 'u_board', v->'lines');
  PERFORM pg_temp.eq((v->>'changed')::BOOLEAN, FALSE, '6 same set');
  PERFORM pg_temp.eq((SELECT COUNT(*) FROM public.deal_activities WHERE deal_id = v_deal AND activity_type = 'lines_change'),
                     1::BIGINT, '6 still one lines_change');

  v := public.set_crm_deal_lines('org_crm_board_a', v_deal, 'u_board', '[]');
  PERFORM pg_temp.eq((v->>'changed')::BOOLEAN, TRUE, '6 emptied');
  PERFORM pg_temp.eq((SELECT COUNT(*) FROM public.deal_lines WHERE deal_id = v_deal), 0::BIGINT, '6 no lines');
  PERFORM pg_temp.eq((SELECT amount FROM public.deals WHERE id = v_deal), 985::NUMERIC, '6 amount stays as it was');

  SELECT COUNT(*) INTO v_amount_rows FROM public.deal_activities WHERE deal_id = v_deal;
  PERFORM pg_temp.eq(pg_temp.refused(v_sql || '''[{"name": "A", "unit_price": 1}, {"name": "B", "unit_price": 1, "quantity": 0}]'')',
                     '22023', 'lines_invalid')::JSONB, '{"index": 1, "field": "quantity"}'::JSONB, '6 the bad row is named');
  PERFORM pg_temp.eq(pg_temp.refused(v_sql || '''[{"name": "B", "unit_price": 1, "quantity": 0}]'')',
                     '22023', 'lines_invalid')::JSONB, '{"index": 0, "field": "quantity"}'::JSONB, '6 quantity');
  PERFORM pg_temp.eq(pg_temp.refused(v_sql || '''[{"unit_price": 1}]'')', '22023', 'lines_invalid')::JSONB,
                     '{"index": 0, "field": "name"}'::JSONB, '6 name');
  PERFORM pg_temp.eq(pg_temp.refused(v_sql || '''[{"name": "A", "unit_price": 1, "discount_percent": 101}]'')',
                     '22023', 'lines_invalid')::JSONB, '{"index": 0, "field": "discount_percent"}'::JSONB, '6 discount');
  PERFORM pg_temp.eq(pg_temp.refused(v_sql || '''[{"name": "A", "unit_price": 1, "colour": "red"}]'')',
                     '22023', 'lines_invalid')::JSONB, '{"index": 0, "field": "key"}'::JSONB, '6 unknown key');
  PERFORM pg_temp.eq(pg_temp.refused(v_sql || '''[{"offer_id": "f4730000-0000-4000-8000-000000000002"}]'')',
                     '22023', 'lines_invalid')::JSONB, '{"index": 0, "field": "unit_price"}'::JSONB,
                     '6 offer priced in another currency needs a price');
  PERFORM pg_temp.eq(pg_temp.refused(v_sql || '''[{"name": "A", "unit_price": 1},
                       {"offer_id": "f4730000-0000-4000-8000-000000000099", "unit_price": 1}]'')',
                     '23514', 'offer_other_workspace')::JSONB, '{"index": 1}'::JSONB, '6 offer of B');
  PERFORM pg_temp.eq(pg_temp.refused(v_sql || '''{"name": "A"}'')', '22023', 'lines_invalid')::JSONB,
                     '{"field": "rows"}'::JSONB, '6 not an array');
  PERFORM pg_temp.refused(v_sql || QUOTE_LITERAL((SELECT JSONB_AGG(JSONB_BUILD_OBJECT('name', 'L', 'unit_price', 1))
                            FROM GENERATE_SERIES(1, 101))::TEXT) || ')', '22023', 'lines_invalid');
  PERFORM pg_temp.eq((SELECT COUNT(*) FROM public.deal_activities WHERE deal_id = v_deal), v_amount_rows,
                     '6 a refusal writes nothing');
END $$;

-- 7. set_crm_deal_people: the main person stays, roles change, people come and go, one people_change row.
DO $$
DECLARE
  v JSONB;
  v_deal UUID := 'd4730000-0000-4000-8000-000000000001';
  v_sql TEXT := 'SELECT public.set_crm_deal_people(''org_crm_board_a'', ''d4730000-0000-4000-8000-000000000001'', ''u_board'', ';
BEGIN
  v := public.set_crm_deal_people('org_crm_board_a', v_deal, 'u_board', '[
    {"contact_id": "a4730000-0000-4000-8000-000000000002", "role": "champion"},
    {"contact_id": "a4730000-0000-4000-8000-000000000003"}
  ]');
  PERFORM pg_temp.eq((v->>'changed')::BOOLEAN, TRUE, '7 changed');
  PERFORM pg_temp.eq(JSONB_ARRAY_LENGTH(v->'people'), 3, '7 main person kept');
  PERFORM pg_temp.eq(v->'people'->0->>'contact_id', 'a4730000-0000-4000-8000-000000000001', '7 main first');
  PERFORM pg_temp.eq((v->'people'->0->>'is_main')::BOOLEAN, TRUE, '7 is_main');
  PERFORM pg_temp.eq((SELECT role || '/' || added_by FROM public.deal_people
                      WHERE deal_id = v_deal AND contact_id = 'a4730000-0000-4000-8000-000000000003'), 'other/user', '7 default role');
  PERFORM pg_temp.eq((SELECT metadata->'added' FROM public.deal_activities WHERE deal_id = v_deal AND activity_type = 'people_change'),
                     '["a4730000-0000-4000-8000-000000000002", "a4730000-0000-4000-8000-000000000003"]'::JSONB, '7 added');

  -- The main person's role, Dora's role; Carl leaves.
  v := public.set_crm_deal_people('org_crm_board_a', v_deal, 'u_board', '[
    {"contact_id": "a4730000-0000-4000-8000-000000000001", "role": "decision_maker"},
    {"contact_id": "a4730000-0000-4000-8000-000000000003", "role": "blocker"}
  ]');
  PERFORM pg_temp.eq(JSONB_ARRAY_LENGTH(v->'people'), 2, '7 Carl gone');
  PERFORM pg_temp.eq((SELECT metadata FROM public.deal_activities WHERE deal_id = v_deal AND activity_type = 'people_change'
                      AND metadata->'roles_changed' <> '[]'::JSONB),
                     '{"added": [], "removed": ["a4730000-0000-4000-8000-000000000002"], "roles_changed": [
                        {"contact_id": "a4730000-0000-4000-8000-000000000001", "from": "other", "to": "decision_maker"},
                        {"contact_id": "a4730000-0000-4000-8000-000000000003", "from": "other", "to": "blocker"}]}'::JSONB,
                     '7 second change');

  -- An empty set keeps the main person with its role; the same set again changes nothing.
  v := public.set_crm_deal_people('org_crm_board_a', v_deal, 'u_board', '[]');
  PERFORM pg_temp.eq(v->'people', '[{"contact_id": "a4730000-0000-4000-8000-000000000001", "role": "decision_maker",
                      "added_by": "system", "is_main": true}]'::JSONB, '7 main person only');
  v := public.set_crm_deal_people('org_crm_board_a', v_deal, 'u_board', '[]');
  PERFORM pg_temp.eq((v->>'changed')::BOOLEAN, FALSE, '7 nothing to change');
  PERFORM pg_temp.eq((SELECT COUNT(*) FROM public.deal_activities WHERE deal_id = v_deal AND activity_type = 'people_change'),
                     3::BIGINT, '7 three people_change rows');

  PERFORM pg_temp.eq(pg_temp.refused(v_sql || '''[{"contact_id": "a4730000-0000-4000-8000-000000000002"},
                       {"contact_id": "a4730000-0000-4000-8000-000000000002"}]'')', '22023', 'people_invalid')::JSONB,
                     '{"index": 1, "field": "contact_id"}'::JSONB, '7 twice');
  PERFORM pg_temp.eq(pg_temp.refused(v_sql || '''[{"contact_id": "a4730000-0000-4000-8000-000000000002", "role": "boss"}]'')',
                     '22023', 'people_invalid')::JSONB, '{"index": 0, "field": "role"}'::JSONB, '7 role');
  PERFORM pg_temp.eq(pg_temp.refused(v_sql || '''[{"contact_id": "a4730000-0000-4000-8000-000000000099"}]'')',
                     '23514', 'contact_other_workspace')::JSONB, '{"index": 0}'::JSONB, '7 person of B');
END $$;

-- 8. set_crm_deal_labels: added and removed with one labels_change row; a switched-off label stays but is not added.
DO $$
DECLARE
  v JSONB;
  v_deal UUID := 'd4730000-0000-4000-8000-000000000001';
  v_sql TEXT := 'SELECT public.set_crm_deal_labels(''org_crm_board_a'', ''d4730000-0000-4000-8000-000000000001'', ''u_board'', ';
BEGIN
  v := public.set_crm_deal_labels('org_crm_board_a', v_deal, 'u_board',
         '[{"label_id": "b4730000-0000-4000-8000-000000000001"}, {"label_id": "b4730000-0000-4000-8000-000000000002"}]');
  PERFORM pg_temp.eq(JSONB_ARRAY_LENGTH(v->'labels'), 2, '8 two labels');
  PERFORM pg_temp.eq(pg_temp.refused(v_sql || '''[{"label_id": "b4730000-0000-4000-8000-000000000003"}]'')',
                     '23514', 'label_inactive')::JSONB,
                     '{"index": 0, "label_id": "b4730000-0000-4000-8000-000000000003"}'::JSONB, '8 off label not added');
  PERFORM pg_temp.eq(pg_temp.refused(v_sql || '''[{"label_id": "b4730000-0000-4000-8000-000000000099"}]'')',
                     '23514', 'label_other_workspace')::JSONB, '{"index": 0}'::JSONB, '8 label of B');
  PERFORM pg_temp.eq(pg_temp.refused(v_sql || '''[{"label_id": "x"}]'')', '22023', 'labels_invalid')::JSONB,
                     '{"index": 0, "field": "label_id"}'::JSONB, '8 not an id');

  -- Switched off while on the deal: it may stay.
  UPDATE public.deal_labels SET is_active = FALSE WHERE id = 'b4730000-0000-4000-8000-000000000002';
  v := public.set_crm_deal_labels('org_crm_board_a', v_deal, 'u_board', '[{"label_id": "b4730000-0000-4000-8000-000000000002"}]');
  PERFORM pg_temp.eq(v->'labels'->0->>'label_id', 'b4730000-0000-4000-8000-000000000002', '8 off label stays');
  PERFORM pg_temp.eq((SELECT metadata FROM public.deal_activities WHERE deal_id = v_deal AND activity_type = 'labels_change'
                      AND metadata->'removed' <> '[]'::JSONB),
                     '{"added": [], "removed": ["b4730000-0000-4000-8000-000000000001"]}'::JSONB, '8 removed');
  v := public.set_crm_deal_labels('org_crm_board_a', v_deal, 'u_board', '[{"label_id": "b4730000-0000-4000-8000-000000000002"}]');
  PERFORM pg_temp.eq((v->>'changed')::BOOLEAN, FALSE, '8 same set');
  PERFORM pg_temp.eq((SELECT COUNT(*) FROM public.deal_activities WHERE deal_id = v_deal AND activity_type = 'labels_change'),
                     2::BIGINT, '8 two labels_change rows');
END $$;

-- 9. The shared refusals: actor of another workspace, deal of another workspace; no actor writes a system row.
DO $$
DECLARE
  v JSONB;
BEGIN
  PERFORM pg_temp.refused('SELECT public.set_crm_deal_labels(''org_crm_board_a'', ''d4730000-0000-4000-8000-000000000001'', ''u_board_out'', ''[]'')',
                          '23514', 'actor_other_workspace');
  PERFORM pg_temp.refused('SELECT public.set_crm_deal_lines(''org_crm_board_b'', ''d4730000-0000-4000-8000-000000000001'', NULL, ''[]'')',
                          'P0002', 'deal_not_found');
  PERFORM pg_temp.refused('SELECT public.set_crm_deal_people(''org_crm_board_a'', ''d4730000-0000-4000-8000-000000000001'', NULL, NULL)',
                          '22023', 'people_invalid');
  v := public.set_crm_deal_labels('org_crm_board_a', 'd4730000-0000-4000-8000-000000000003', NULL,
                                  '[{"label_id": "b4730000-0000-4000-8000-000000000001"}]');
  PERFORM pg_temp.eq((SELECT actor || '/' || COALESCE(actor_user_id, '-') FROM public.deal_activities
                      WHERE deal_id = 'd4730000-0000-4000-8000-000000000003' AND activity_type = 'labels_change'),
                     'system/-', '9 system row');
END $$;

-- 10. Grants: the service role only.
DO $$
DECLARE
  v_fn TEXT;
BEGIN
  FOREACH v_fn IN ARRAY ARRAY[
    'public.set_crm_deal_lines(TEXT, UUID, TEXT, JSONB)', 'public.set_crm_deal_people(TEXT, UUID, TEXT, JSONB)',
    'public.set_crm_deal_labels(TEXT, UUID, TEXT, JSONB)', 'public.crm_board_columns(TEXT, UUID, TEXT, UUID, TEXT, TEXT)',
    'public.update_crm_deal(UUID, TEXT, TEXT, JSONB)'] LOOP
    PERFORM pg_temp.eq(HAS_FUNCTION_PRIVILEGE('service_role', v_fn, 'EXECUTE'), TRUE, '10 service_role ' || v_fn);
    PERFORM pg_temp.eq(HAS_FUNCTION_PRIVILEGE('authenticated', v_fn, 'EXECUTE'), FALSE, '10 authenticated ' || v_fn);
    PERFORM pg_temp.eq(HAS_FUNCTION_PRIVILEGE('anon', v_fn, 'EXECUTE'), FALSE, '10 anon ' || v_fn);
  END LOOP;
  PERFORM pg_temp.eq((SELECT COUNT(*) FROM public.crm_deal_projection_failures), 0::BIGINT, '10 no projection failure');
END $$;

ROLLBACK;
\echo 'crm-board-writes contract passed'
