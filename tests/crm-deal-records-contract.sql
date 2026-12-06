\set ON_ERROR_STOP on

-- 467, 468 (CRM DB-10): deal records at close (C31), stage medians and deal health (C32). Done when (A to Z plan
-- 10.4): three sim deals show three states with their facts. Run with tests/run-crm-records-contract.sh.
-- Everything rolls back.
BEGIN;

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

INSERT INTO public.organization (id, name) VALUES ('org_crm_rec_a', 'Records A'), ('org_crm_rec_b', 'Records B');
INSERT INTO public."user" (id, email) VALUES ('u_rec_owner', 'Owner'), ('u_rec_other', 'Other');
INSERT INTO public.companies (id, organization_id, name)
SELECT ('c4670000-0000-4000-8000-0000000000' || LPAD(n::TEXT, 2, '0'))::UUID, 'org_crm_rec_a', 'Company ' || n
FROM GENERATE_SERIES(1, 20) n;
INSERT INTO public.companies (id, organization_id, name) VALUES ('c4670000-0000-4000-8000-000000000099', 'org_crm_rec_b', 'B co');
INSERT INTO public.contacts (id, organization_id, name) VALUES
  ('a4670000-0000-4000-8000-000000000001', 'org_crm_rec_a', 'Mia Main'),
  ('a4670000-0000-4000-8000-000000000002', 'org_crm_rec_a', 'Carl Champion');
INSERT INTO public.company_contacts (organization_id, company_id, contact_id) VALUES
  ('org_crm_rec_a', 'c4670000-0000-4000-8000-000000000001', 'a4670000-0000-4000-8000-000000000001'),
  ('org_crm_rec_a', 'c4670000-0000-4000-8000-000000000001', 'a4670000-0000-4000-8000-000000000002');

CREATE TEMP TABLE ids (k TEXT PRIMARY KEY, id UUID);

-- 1. A deal closed as Lost gets its record with the facts; a summary job is queued.
DO $$
DECLARE
  v_x UUID := 'd4670000-0000-4000-8000-000000000001';
  r public.deal_records;
BEGIN
  INSERT INTO public.deals (id, organization_id, company_id, name, stage, owner_user_id, primary_contact_id, amount,
                            currency, source_kind)
  VALUES (v_x, 'org_crm_rec_a', 'c4670000-0000-4000-8000-000000000001', 'Deal X', 'LEAD', 'u_rec_owner',
          'a4670000-0000-4000-8000-000000000001', 1000, 'EUR', 'play');
  INSERT INTO public.deal_people (deal_id, organization_id, contact_id, role)
  VALUES (v_x, 'org_crm_rec_a', 'a4670000-0000-4000-8000-000000000002', 'champion');
  INSERT INTO public.deal_lines (organization_id, deal_id, name, quantity, unit_price, position)
  VALUES ('org_crm_rec_a', v_x, 'Licence', 2, 500, 0);
  INSERT INTO public.contact_notes (contact_id, organization_id, user_id, content) VALUES
    ('a4670000-0000-4000-8000-000000000001', 'org_crm_rec_a', 'u_rec_owner', 'Owner note'),
    ('a4670000-0000-4000-8000-000000000001', 'org_crm_rec_a', 'u_rec_other', 'Other note');
  INSERT INTO public.deal_activities (deal_id, organization_id, activity_type, title, metadata)
  VALUES (v_x, 'org_crm_rec_a', 'email_in', 'Email reply received',
          '{"classification": "REAL_PERSON", "sub_intent": "INTERESTED", "sentiment": "POSITIVE"}');
  INSERT INTO public.deal_files (organization_id, deal_id, file_name, mime_type, size_bytes, storage_path, kind, sent_on)
  VALUES ('org_crm_rec_a', v_x, 'proposal.pdf', 'application/pdf', 10,
          'deal-files/org_crm_rec_a/' || v_x || '/proposal.pdf', 'proposal', '2026-11-20');
  UPDATE public.deals SET stage = 'MEETING_BOOKED' WHERE id = v_x;
  -- Spread the timeline: created 20 days ago, meeting booked 12 days ago.
  UPDATE public.deal_activities SET created_at = NOW() - INTERVAL '20 days' WHERE deal_id = v_x AND activity_type = 'deal_created';
  UPDATE public.deal_activities SET created_at = NOW() - INTERVAL '12 days' WHERE deal_id = v_x AND activity_type = 'stage_change';
  UPDATE public.deals SET created_at = NOW() - INTERVAL '20 days' WHERE id = v_x;
  PERFORM pg_temp.eq((SELECT COUNT(*) FROM public.deal_records), 0::BIGINT, '1 no record while open');

  UPDATE public.deals SET stage = 'LOST', close_reason_code = 'competitor', close_competitor = 'Acme',
                          close_reason_text = 'Went with Acme' WHERE id = v_x;
  SELECT * INTO r FROM public.deal_records WHERE deal_id = v_x;
  PERFORM pg_temp.eq(r.outcome, 'lost', '1 outcome');
  PERFORM pg_temp.eq(r.organization_id, 'org_crm_rec_a', '1 workspace');
  PERFORM pg_temp.eq(r.close_reason_code, 'competitor', '1 reason');
  PERFORM pg_temp.eq(r.close_reason_text, 'Went with Acme', '1 reason text');
  PERFORM pg_temp.eq(r.competitor, 'Acme', '1 competitor');
  PERFORM pg_temp.eq(r.amount, 1000::NUMERIC, '1 amount');
  PERFORM pg_temp.eq(r.currency, 'EUR', '1 currency');
  PERFORM pg_temp.eq(r.cycle_days, 20, '1 cycle days');
  PERFORM pg_temp.eq(r.source_kind, 'play', '1 source');
  PERFORM pg_temp.eq(r.owner_user_id, 'u_rec_owner', '1 owner');
  PERFORM pg_temp.eq(r.lines, '[{"name": "Licence", "offer_id": null, "quantity": 2.000, "unit_price": 500.00, "discount_percent": 0.00}]'::JSONB, '1 lines');
  PERFORM pg_temp.eq(JSONB_ARRAY_LENGTH(r.stage_path), 2, '1 two open stages');
  PERFORM pg_temp.eq(r.stage_path->0->>'meaning', 'lead', '1 first stage');
  PERFORM pg_temp.eq((r.stage_path->0->>'days')::NUMERIC, 8.0, '1 days in lead');
  PERFORM pg_temp.eq(r.stage_path->1->>'meaning', 'meeting_booked', '1 second stage');
  PERFORM pg_temp.eq((r.stage_path->1->>'days')::NUMERIC, 12.0, '1 days in meeting booked');
  PERFORM pg_temp.eq(r.stage_path->1->>'stage_id',
    public.crm_pipeline_stage_for_meaning((SELECT pipeline_id FROM public.deals WHERE id = v_x), 'meeting_booked')::TEXT, '1 stage id');
  PERFORM pg_temp.eq(r.people, JSONB_BUILD_ARRAY(
    JSONB_BUILD_OBJECT('contact_id', 'a4670000-0000-4000-8000-000000000001', 'name', 'Mia Main', 'role', 'other'),
    JSONB_BUILD_OBJECT('contact_id', 'a4670000-0000-4000-8000-000000000002', 'name', 'Carl Champion', 'role', 'champion')), '1 people');
  PERFORM pg_temp.eq(JSONB_ARRAY_LENGTH(r.last_replies), 1, '1 one reply');
  PERFORM pg_temp.eq(r.last_replies->0->>'class', 'INTERESTED', '1 reply class');
  PERFORM pg_temp.eq(r.last_replies->0->>'sentiment', 'POSITIVE', '1 reply sentiment');
  PERFORM pg_temp.eq(JSONB_ARRAY_LENGTH(r.notes), 1, '1 the owner''s note only');
  PERFORM pg_temp.eq(r.notes->0->>'content', 'Owner note', '1 note');
  PERFORM pg_temp.eq(r.files, '[{"name": "proposal.pdf", "kind": "proposal", "sent_on": "2026-11-20"}]'::JSONB, '1 files');
  PERFORM pg_temp.eq(r.summary, NULL::TEXT, '1 no summary yet');
  PERFORM pg_temp.eq((SELECT COUNT(*) FROM public.crm_jobs WHERE kind = 'deal_record_summary'
                       AND dedupe_key = 'deal_record_summary:' || v_x AND payload->>'deal_id' = v_x::TEXT), 1::BIGINT, '1 summary job');
END $$;

-- 2. M-10 stores the summary; refusals.
DO $$
DECLARE
  v_x UUID := 'd4670000-0000-4000-8000-000000000001';
  r public.deal_records;
BEGIN
  r := public.set_crm_deal_record_summary('org_crm_rec_a', v_x, '  Lost to Acme on price after a meeting.  ', 'deepseek');
  PERFORM pg_temp.eq(r.summary, 'Lost to Acme on price after a meeting.', '2 summary trimmed');
  PERFORM pg_temp.eq(r.summary_model, 'deepseek', '2 model');
  PERFORM pg_temp.eq(r.summary_at IS NOT NULL, TRUE, '2 summary_at');
  PERFORM pg_temp.refused(FORMAT($q$SELECT public.set_crm_deal_record_summary('org_crm_rec_a', %L, '  ', 'm')$q$, v_x), '22023', 'summary_invalid');
  PERFORM pg_temp.refused(FORMAT($q$SELECT public.set_crm_deal_record_summary('org_crm_rec_a', %L, %L, 'm')$q$, v_x, REPEAT('s', 1201)), '22023', 'summary_invalid');
  PERFORM pg_temp.refused(FORMAT($q$SELECT public.set_crm_deal_record_summary('org_crm_rec_b', %L, 'x', 'm')$q$, v_x), 'P0002', 'record_not_found');
END $$;

-- 3. An edit of a close fact rewrites the record and clears the summary; the waiting job is not doubled.
DO $$
DECLARE
  v_x UUID := 'd4670000-0000-4000-8000-000000000001';
BEGIN
  UPDATE public.deals SET name = 'Deal X renamed' WHERE id = v_x;
  PERFORM pg_temp.eq((SELECT summary FROM public.deal_records WHERE deal_id = v_x), 'Lost to Acme on price after a meeting.', '3 a name change keeps it');
  UPDATE public.deals SET close_competitor = 'Beta' WHERE id = v_x;
  PERFORM pg_temp.eq((SELECT competitor FROM public.deal_records WHERE deal_id = v_x), 'Beta', '3 competitor rewritten');
  PERFORM pg_temp.eq((SELECT summary FROM public.deal_records WHERE deal_id = v_x), NULL::TEXT, '3 summary cleared');
  PERFORM pg_temp.eq((SELECT COUNT(*) FROM public.crm_jobs WHERE dedupe_key = 'deal_record_summary:' || v_x), 1::BIGINT, '3 one job');
END $$;

-- 4. A reopen deletes the record; a second close writes it again with the new outcome.
DO $$
DECLARE
  v_x UUID := 'd4670000-0000-4000-8000-000000000001';
BEGIN
  UPDATE public.deals SET stage = 'NEGOTIATION', close_reason_code = NULL, close_competitor = NULL, close_reason_text = NULL
  WHERE id = v_x;
  PERFORM pg_temp.eq((SELECT COUNT(*) FROM public.deal_records WHERE deal_id = v_x), 0::BIGINT, '4 reopen deletes');
  UPDATE public.deals SET stage = 'WON', close_reason_code = 'price' WHERE id = v_x;
  PERFORM pg_temp.eq((SELECT outcome FROM public.deal_records WHERE deal_id = v_x), 'won', '4 won now');
  PERFORM pg_temp.eq((SELECT competitor FROM public.deal_records WHERE deal_id = v_x), NULL::TEXT, '4 no competitor');
  PERFORM pg_temp.eq((SELECT stage_path->-1->>'meaning' FROM public.deal_records WHERE deal_id = v_x), 'negotiation', '4 path has the reopened stage');
END $$;

-- 5. An imported closed deal gets its record without a summary job; refusals of write_crm_deal_record.
DO $$
DECLARE
  v_imp UUID := 'd4670000-0000-4000-8000-000000000002';
  v_open UUID := 'd4670000-0000-4000-8000-000000000003';
BEGIN
  INSERT INTO public.deals (id, organization_id, company_id, name, stage, closed_at, source_kind, amount, currency, created_at)
  VALUES (v_imp, 'org_crm_rec_a', 'c4670000-0000-4000-8000-000000000002', 'Imported', 'WON', NOW() - INTERVAL '3 days',
          'import', 50, 'USD', NOW() - INTERVAL '40 days');
  PERFORM pg_temp.eq((SELECT outcome FROM public.deal_records WHERE deal_id = v_imp), 'won', '5 imported record');
  PERFORM pg_temp.eq((SELECT cycle_days FROM public.deal_records WHERE deal_id = v_imp), 37, '5 imported cycle');
  PERFORM pg_temp.eq((SELECT stage_path FROM public.deal_records WHERE deal_id = v_imp), '[]'::JSONB, '5 no path without a change');
  PERFORM pg_temp.eq((SELECT COUNT(*) FROM public.crm_jobs WHERE dedupe_key = 'deal_record_summary:' || v_imp), 0::BIGINT, '5 no job for an import');

  INSERT INTO public.deals (id, organization_id, company_id, name, stage)
  VALUES (v_open, 'org_crm_rec_a', 'c4670000-0000-4000-8000-000000000003', 'Open', 'LEAD');
  PERFORM pg_temp.refused(FORMAT($q$SELECT public.write_crm_deal_record('org_crm_rec_a', %L)$q$, v_open), '23514', 'deal_open');
  PERFORM pg_temp.refused(FORMAT($q$SELECT public.write_crm_deal_record('org_crm_rec_b', %L)$q$, v_imp), 'P0002', 'deal_not_found');
  PERFORM pg_temp.eq((SELECT COUNT(*) FROM public.deal_records WHERE organization_id = 'org_crm_rec_b'), 0::BIGINT, '5 B has none');
END $$;

-- 6. Stage medians: five records in the last year give lead 14.0 of 5; one older record is left out; a stage
--    with no sample has no median.
DO $$
DECLARE
  v_p UUID;
  v_lead UUID;
  v_meet UUID;
  n INTEGER;
  v_deal UUID;
BEGIN
  v_p := (public.create_crm_pipeline('org_crm_rec_a', 'u_rec_owner', 'Stats', 'new_business',
    '[{"name":"Lead","meaning":"lead"},{"name":"Meeting","meaning":"meeting_booked"}]')).id;
  INSERT INTO ids VALUES ('stats', v_p);
  v_lead := public.crm_pipeline_stage_for_meaning(v_p, 'lead');
  v_meet := public.crm_pipeline_stage_for_meaning(v_p, 'meeting_booked');
  FOR n IN 1..6 LOOP
    v_deal := ('d4670000-0000-4000-8000-0000000001' || LPAD(n::TEXT, 2, '0'))::UUID;
    INSERT INTO public.deals (id, organization_id, company_id, name, stage, pipeline_id, pipeline_stage_id)
    VALUES (v_deal, 'org_crm_rec_a', ('c4670000-0000-4000-8000-0000000000' || LPAD((n + 3)::TEXT, 2, '0'))::UUID,
            'Stats ' || n, 'LEAD', v_p, v_lead);
    UPDATE public.deals SET stage = 'LOST', close_reason_code = 'timing' WHERE id = v_deal;
    UPDATE public.deal_records
    SET stage_path = JSONB_BUILD_ARRAY(JSONB_BUILD_OBJECT('meaning', 'lead', 'stage_id', v_lead, 'days', CASE WHEN n = 6 THEN 100 ELSE 8 + 2 * n END)),
        closed_at = CASE WHEN n = 6 THEN NOW() - INTERVAL '400 days' ELSE closed_at END
    WHERE deal_id = v_deal;
  END LOOP;

  PERFORM pg_temp.eq(public.refresh_crm_stage_stats('org_crm_rec_a', v_p), 2, '6 two stages written');
  PERFORM pg_temp.eq((SELECT median_days FROM public.pipeline_stage_stats WHERE pipeline_stage_id = v_lead), 14.0::NUMERIC, '6 lead median');
  PERFORM pg_temp.eq((SELECT sample_size FROM public.pipeline_stage_stats WHERE pipeline_stage_id = v_lead), 5, '6 lead sample');
  PERFORM pg_temp.eq((SELECT median_days FROM public.pipeline_stage_stats WHERE pipeline_stage_id = v_meet), NULL::NUMERIC, '6 meeting no median');
  PERFORM pg_temp.eq((SELECT sample_size FROM public.pipeline_stage_stats WHERE pipeline_stage_id = v_meet), 0, '6 meeting sample 0');
  -- A second refresh updates in place.
  PERFORM pg_temp.eq(public.refresh_crm_stage_stats('org_crm_rec_a', v_p), 2, '6 refresh again');
  PERFORM pg_temp.eq((SELECT COUNT(*) FROM public.pipeline_stage_stats WHERE pipeline_id = v_p), 2::BIGINT, '6 still two rows');
  PERFORM pg_temp.refused(FORMAT($q$SELECT public.refresh_crm_stage_stats('org_crm_rec_b', %L)$q$, v_p), 'P0002', 'pipeline_not_found');
  PERFORM pg_temp.refused(FORMAT($q$SELECT public.refresh_crm_stage_stats('org_crm_rec_a', %L, NOW(), 0)$q$, v_p), '22023', 'input_invalid');
END $$;

-- 7. Health: on track, slowing, at risk, each with its facts (the done check of DB-10).
DO $$
DECLARE
  v_p UUID := (SELECT id FROM ids WHERE k = 'stats');
  v_lead UUID;
  h RECORD;
BEGIN
  v_lead := public.crm_pipeline_stage_for_meaning(v_p, 'lead');
  INSERT INTO public.deals (id, organization_id, company_id, name, stage, pipeline_id, pipeline_stage_id) VALUES
    ('d4670000-0000-4000-8000-000000000201', 'org_crm_rec_a', 'c4670000-0000-4000-8000-000000000011', 'On track', 'LEAD', v_p, v_lead),
    ('d4670000-0000-4000-8000-000000000202', 'org_crm_rec_a', 'c4670000-0000-4000-8000-000000000012', 'Slow stage', 'LEAD', v_p, v_lead),
    ('d4670000-0000-4000-8000-000000000203', 'org_crm_rec_a', 'c4670000-0000-4000-8000-000000000013', 'Negative', 'LEAD', v_p, v_lead),
    ('d4670000-0000-4000-8000-000000000204', 'org_crm_rec_a', 'c4670000-0000-4000-8000-000000000014', 'Quiet 20 days', 'LEAD', v_p, v_lead),
    ('d4670000-0000-4000-8000-000000000205', 'org_crm_rec_a', 'c4670000-0000-4000-8000-000000000015', 'Stage 2x', 'LEAD', v_p, v_lead),
    ('d4670000-0000-4000-8000-000000000206', 'org_crm_rec_a', 'c4670000-0000-4000-8000-000000000016', 'Overdue', 'LEAD', v_p, v_lead),
    ('d4670000-0000-4000-8000-000000000207', 'org_crm_rec_a', 'c4670000-0000-4000-8000-000000000017', 'Thin sample', 'LEAD', NULL, NULL);
  UPDATE public.deals SET stage_updated_at = NOW() - INTERVAL '5 days', last_inbound_at = NOW() - INTERVAL '3 days',
                          last_reply_sentiment = 'POSITIVE', people_engaged = 2
  WHERE id::TEXT LIKE 'd4670000-0000-4000-8000-0000000002%';
  UPDATE public.deals SET stage_updated_at = NOW() - INTERVAL '20 days' WHERE id = 'd4670000-0000-4000-8000-000000000202';
  UPDATE public.deals SET last_reply_sentiment = 'NEGATIVE' WHERE id = 'd4670000-0000-4000-8000-000000000203';
  UPDATE public.deals SET last_inbound_at = NULL, created_at = NOW() - INTERVAL '20 days' WHERE id = 'd4670000-0000-4000-8000-000000000204';
  UPDATE public.deals SET stage_updated_at = NOW() - INTERVAL '30 days' WHERE id = 'd4670000-0000-4000-8000-000000000205';
  UPDATE public.deals SET overdue_tasks = 1 WHERE id = 'd4670000-0000-4000-8000-000000000206';
  UPDATE public.deals SET stage_updated_at = NOW() - INTERVAL '100 days' WHERE id = 'd4670000-0000-4000-8000-000000000207';

  CREATE TEMP TABLE health AS
  SELECT * FROM public.crm_deal_health('org_crm_rec_a', ARRAY[
    'd4670000-0000-4000-8000-000000000201', 'd4670000-0000-4000-8000-000000000202', 'd4670000-0000-4000-8000-000000000203',
    'd4670000-0000-4000-8000-000000000204', 'd4670000-0000-4000-8000-000000000205', 'd4670000-0000-4000-8000-000000000206',
    'd4670000-0000-4000-8000-000000000207', 'd4670000-0000-4000-8000-000000000101', 'd4670000-0000-4000-8000-000000000003'
  ]::UUID[]);

  PERFORM pg_temp.eq((SELECT COUNT(*) FROM health), 8::BIGINT, '7 eight open deals (the closed one gives no row)');
  SELECT * INTO h FROM health WHERE deal_id = 'd4670000-0000-4000-8000-000000000201';
  PERFORM pg_temp.eq(h.state, 'on_track', '7 on track');
  PERFORM pg_temp.eq(h.facts, JSONB_BUILD_OBJECT('days_in_stage', 5.0, 'stage_median_days', 14.0, 'stage_sample_size', 5,
    'days_since_two_way', 3.0, 'two_way_from', 'reply', 'days_since_outbound', NULL, 'last_reply_sentiment', 'positive',
    'overdue_tasks', 0, 'people_engaged', 2, 'reasons', '[]'::JSONB), '7 on track facts');
  SELECT * INTO h FROM health WHERE deal_id = 'd4670000-0000-4000-8000-000000000202';
  PERFORM pg_temp.eq(h.state, 'slowing', '7 slow stage');
  PERFORM pg_temp.eq(h.facts->'reasons', '["stage_over_median"]'::JSONB, '7 slow stage reason');
  SELECT * INTO h FROM health WHERE deal_id = 'd4670000-0000-4000-8000-000000000203';
  PERFORM pg_temp.eq(h.state, 'at_risk', '7 negative reply');
  PERFORM pg_temp.eq(h.facts->'reasons', '["last_reply_negative"]'::JSONB, '7 negative reason');
  SELECT * INTO h FROM health WHERE deal_id = 'd4670000-0000-4000-8000-000000000204';
  PERFORM pg_temp.eq(h.state, 'slowing', '7 quiet 20 days');
  PERFORM pg_temp.eq(h.facts->'reasons', '["no_two_way_14_days"]'::JSONB, '7 quiet reason');
  PERFORM pg_temp.eq(h.facts->>'two_way_from', 'created', '7 counted from creation');
  SELECT * INTO h FROM health WHERE deal_id = 'd4670000-0000-4000-8000-000000000205';
  PERFORM pg_temp.eq(h.state, 'at_risk', '7 stage 2x');
  PERFORM pg_temp.eq(h.facts->'reasons', '["stage_over_2x_median"]'::JSONB, '7 stage 2x reason');
  SELECT * INTO h FROM health WHERE deal_id = 'd4670000-0000-4000-8000-000000000206';
  PERFORM pg_temp.eq(h.state, 'slowing', '7 overdue');
  PERFORM pg_temp.eq(h.facts->'reasons', '["overdue_tasks"]'::JSONB, '7 overdue reason');
  SELECT * INTO h FROM health WHERE deal_id = 'd4670000-0000-4000-8000-000000000207';
  PERFORM pg_temp.eq(h.state, 'on_track', '7 no median under 5 samples');
  PERFORM pg_temp.eq(h.facts->'stage_median_days', 'null'::JSONB, '7 median not given');

  PERFORM pg_temp.eq((SELECT COUNT(*) FROM public.crm_deal_health('org_crm_rec_b', ARRAY['d4670000-0000-4000-8000-000000000201']::UUID[])), 0::BIGINT, '7 B sees none');
  PERFORM pg_temp.refused($q$SELECT * FROM public.crm_deal_health('org_crm_rec_a', NULL)$q$, '22023', 'input_invalid');
END $$;

-- 8. Security (house rule 4).
DO $$
BEGIN
  PERFORM pg_temp.eq((SELECT COUNT(*) FROM pg_class WHERE relname IN ('deal_records', 'pipeline_stage_stats') AND relrowsecurity), 2::BIGINT, '8 rls');
  PERFORM pg_temp.eq((SELECT COUNT(*) FROM information_schema.role_table_grants WHERE table_name IN ('deal_records', 'pipeline_stage_stats') AND grantee IN ('anon', 'authenticated')), 0::BIGINT, '8 no table grants');
  PERFORM pg_temp.eq((SELECT BOOL_AND(prosecdef) FROM pg_proc WHERE proname IN ('write_crm_deal_record', 'set_crm_deal_record_summary', 'crm_deal_stage_path', 'crm_deal_record_on_close', 'refresh_crm_stage_stats', 'crm_deal_health')), TRUE, '8 security definer');
  PERFORM pg_temp.eq((SELECT COUNT(*) FROM pg_proc WHERE proname IN ('write_crm_deal_record', 'set_crm_deal_record_summary', 'refresh_crm_stage_stats', 'crm_deal_health') AND HAS_FUNCTION_PRIVILEGE('authenticated', oid, 'EXECUTE')), 0::BIGINT, '8 no execute for authenticated');
END $$;

ROLLBACK;
\echo 'crm-deal-records contract passed.'
