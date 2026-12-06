\set ON_ERROR_STOP on

-- 471 (CRM DB-12): nurture preferences, quiet periods and account care per pipeline (A to Z plan section 6, C21 to
-- C23, C57 to C61; contract 6.1, section 13 item 11). Done when (A to Z plan 10.4): the defaults equal today's
-- values (Modal deal_nurture_service.py: 14, 4, 28, 180, 365). Run with tests/run-crm-pipelines-contract.sh.
-- Everything rolls back.
BEGIN;

-- The fixture's campaigns has no status; stage's is the campaign_status enum, read as text by 464's state change.
ALTER TABLE public.campaigns ADD COLUMN IF NOT EXISTS status TEXT NOT NULL DEFAULT 'draft';

-- Returns the HINT of the expected refusal ('' when none).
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
      RAISE EXCEPTION 'expected % % for [%], got % %', p_state, p_detail, LEFT(p_sql, 160), v_state, v_detail;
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

INSERT INTO public.organization (id, name) VALUES ('org_crm_np_a', 'Prefs A'), ('org_crm_np_b', 'Prefs B');
INSERT INTO public."user" (id, email) VALUES ('u_np_a', 'Ana'), ('u_np_b', 'Ben'), ('u_np_out', 'Out');
INSERT INTO public.user_organizations (user_id, organization_id, role) VALUES
  ('u_np_a', 'org_crm_np_a', 'admin'), ('u_np_b', 'org_crm_np_a', 'member'), ('u_np_out', 'org_crm_np_b', 'admin');

CREATE TEMP TABLE ids (k TEXT PRIMARY KEY, id UUID);
INSERT INTO ids SELECT 'default_a', public.ensure_crm_default_pipeline('org_crm_np_a');
INSERT INTO ids SELECT 'care', (public.create_crm_pipeline('org_crm_np_a', 'u_np_a', 'Account care', 'upsell',
  '[{"name":"Open","meaning":"lead"}]')).id;
INSERT INTO ids SELECT 'other', (public.create_crm_pipeline('org_crm_np_a', 'u_np_a', 'Other', 'renewal',
  '[{"name":"Open","meaning":"lead"}]')).id;
INSERT INTO ids SELECT 'default_b', public.ensure_crm_default_pipeline('org_crm_np_b');

-- 1. A new pipeline has its rows, with today's values.
DO $$
DECLARE
  v_care UUID := (SELECT id FROM ids WHERE k = 'care');
  n JSONB;
  a JSONB;
  q JSONB;
BEGIN
  PERFORM pg_temp.eq((SELECT COUNT(*) FROM public.pipeline_nurture_prefs WHERE organization_id = 'org_crm_np_a'), 3::BIGINT, '1 prefs rows');
  PERFORM pg_temp.eq((SELECT COUNT(*) FROM public.pipeline_account_care WHERE organization_id = 'org_crm_np_a'), 3::BIGINT, '1 care rows');
  SELECT s.nurture, s.account_care, s.quiet_periods INTO n, a, q
  FROM public.crm_pipeline_settings('org_crm_np_a', ARRAY[v_care]) s;
  PERFORM pg_temp.eq(n - 'pipeline_id' - 'created_at' - 'updated_at', JSONB_BUILD_OBJECT(
    'early_days', 14, 'slow_from_cycle', 4, 'later_days', 28, 'max_touches', NULL, 'cold_days', 180, 'close_days', 365,
    'send_days', '[1,2,3,4,5]'::JSONB, 'send_start', '09:00:00', 'send_end', '17:00:00', 'timezone_mode', 'owner',
    'email_enabled', TRUE, 'linkedin_enabled', TRUE, 'calls_enabled', FALSE, 'channel_order', 'alternate',
    'sender_mode', 'deal_owner', 'sender_user_id', NULL, 'tone', 'brand', 'tone_words', NULL, 'formality', 'auto',
    'language_mode', 'play', 'language', NULL, 'never_words', '[]'::JSONB, 'never_topics', '[]'::JSONB,
    'updated_by_user_id', NULL), '1 nurture defaults');
  PERFORM pg_temp.eq(n->>'pipeline_id', v_care::TEXT, '1 nurture pipeline');
  PERFORM pg_temp.eq(a - 'pipeline_id' - 'updated_at', JSONB_BUILD_OBJECT(
    'checkin_days', 90, 'renewal_lead_days', 60, 'upsell_rule_enabled', TRUE, 'updated_by_user_id', NULL), '1 care defaults');
  PERFORM pg_temp.eq(q, '[]'::JSONB, '1 no quiet periods');
  PERFORM pg_temp.eq(n ? 'organization_id', FALSE, '1 no organization_id in the JSON');
END $$;

-- 2. A missing row reads as the defaults (and is made again); several pipelines at once, in sort order.
DO $$
DECLARE
  v_other UUID := (SELECT id FROM ids WHERE k = 'other');
  v_rows INTEGER;
BEGIN
  DELETE FROM public.pipeline_nurture_prefs WHERE pipeline_id = v_other;
  DELETE FROM public.pipeline_account_care WHERE pipeline_id = v_other;
  SELECT COUNT(*) INTO v_rows FROM public.crm_pipeline_settings('org_crm_np_a', (SELECT ARRAY_AGG(id) FROM ids WHERE k <> 'default_b'));
  PERFORM pg_temp.eq(v_rows, 3, '2 three pipelines read');
  PERFORM pg_temp.eq((SELECT s.nurture->>'early_days' FROM public.crm_pipeline_settings('org_crm_np_a', ARRAY[v_other]) s), '14', '2 missing reads as 14');
  PERFORM pg_temp.eq((SELECT s.account_care->>'checkin_days' FROM public.crm_pipeline_settings('org_crm_np_a', ARRAY[v_other]) s), '90', '2 missing care reads as 90');
  PERFORM pg_temp.eq((SELECT COUNT(*) FROM public.pipeline_nurture_prefs WHERE pipeline_id = v_other), 1::BIGINT, '2 row made again');
  PERFORM pg_temp.refused($q$SELECT * FROM public.crm_pipeline_settings('org_crm_np_a', NULL)$q$, '22023', 'input_invalid');
END $$;

-- 3. Another workspace: reads nothing, edits nothing.
DO $$
DECLARE
  v_care UUID := (SELECT id FROM ids WHERE k = 'care');
BEGIN
  PERFORM pg_temp.eq((SELECT COUNT(*) FROM public.crm_pipeline_settings('org_crm_np_b', ARRAY[v_care])), 0::BIGINT, '3 B reads none of A');
  PERFORM pg_temp.refused(FORMAT($q$SELECT public.set_crm_pipeline_nurture_prefs('org_crm_np_b', %L, 'u_np_out', '{"early_days": 7}')$q$, v_care), 'P0002', 'pipeline_not_found');
  PERFORM pg_temp.refused(FORMAT($q$SELECT public.set_crm_pipeline_account_care('org_crm_np_b', %L, 'u_np_out', '{"checkin_days": 30}')$q$, v_care), 'P0002', 'pipeline_not_found');
  PERFORM pg_temp.refused(FORMAT($q$SELECT public.add_crm_pipeline_quiet_period('org_crm_np_b', %L, 'u_np_out', '2026-12-24', '2027-01-02')$q$, v_care), 'P0002', 'pipeline_not_found');
  PERFORM pg_temp.eq((SELECT early_days FROM public.pipeline_nurture_prefs WHERE pipeline_id = v_care), 14, '3 A unchanged');
END $$;

-- 4. Saving nurture preferences: normalised, refused with a field or constraint.
DO $$
DECLARE
  v_care UUID := (SELECT id FROM ids WHERE k = 'care');
  r public.pipeline_nurture_prefs;
  v_hint TEXT;
BEGIN
  r := public.set_crm_pipeline_nurture_prefs('org_crm_np_a', v_care, 'u_np_a', JSONB_BUILD_OBJECT(
    'early_days', 10, 'send_days', '[5,1,1,3]'::JSONB, 'send_start', '08:30', 'never_words', '[" synergy ", "Synergy", "", "leverage"]'::JSONB,
    'never_topics', '["pricing before a call"]'::JSONB, 'language_mode', 'fixed', 'language', 'DE', 'tone', 'warm',
    'tone_words', '  short and plain  ', 'calls_enabled', TRUE, 'channel_order', 'email_first', 'max_touches', 12));
  PERFORM pg_temp.eq(r.early_days, 10, '4 early_days');
  PERFORM pg_temp.eq(r.later_days, 28, '4 key left out keeps its value');
  PERFORM pg_temp.eq(r.send_days, '{1,3,5}'::SMALLINT[], '4 send_days sorted, no repeats');
  PERFORM pg_temp.eq(r.send_start, '08:30'::TIME, '4 send_start');
  PERFORM pg_temp.eq(r.never_words, '{synergy,leverage}'::TEXT[], '4 never_words cleaned');
  PERFORM pg_temp.eq(r.language, 'de', '4 language lower case');
  PERFORM pg_temp.eq(r.tone_words, 'short and plain', '4 tone_words trimmed');
  PERFORM pg_temp.eq(r.max_touches, 12, '4 max_touches');
  PERFORM pg_temp.eq(r.updated_by_user_id, 'u_np_a', '4 actor');

  -- Back to the play's language clears the fixed one; max_touches back to no cap.
  r := public.set_crm_pipeline_nurture_prefs('org_crm_np_a', v_care, NULL, '{"language_mode": "play", "max_touches": null}');
  PERFORM pg_temp.eq(r.language, NULL::TEXT, '4 language cleared');
  PERFORM pg_temp.eq(r.max_touches, NULL::INTEGER, '4 no cap again');
  PERFORM pg_temp.eq(r.updated_by_user_id, NULL::TEXT, '4 no actor');

  -- Named sender: a member only; deal_owner clears it.
  PERFORM pg_temp.refused(FORMAT($q$SELECT public.set_crm_pipeline_nurture_prefs('org_crm_np_a', %L, 'u_np_a', '{"sender_mode": "named_user"}')$q$, v_care), '22023', 'sender_not_member');
  PERFORM pg_temp.refused(FORMAT($q$SELECT public.set_crm_pipeline_nurture_prefs('org_crm_np_a', %L, 'u_np_a', '{"sender_mode": "named_user", "sender_user_id": "u_np_out"}')$q$, v_care), '22023', 'sender_not_member');
  r := public.set_crm_pipeline_nurture_prefs('org_crm_np_a', v_care, 'u_np_a', '{"sender_mode": "named_user", "sender_user_id": "u_np_b"}');
  PERFORM pg_temp.eq(r.sender_user_id, 'u_np_b', '4 named sender');
  r := public.set_crm_pipeline_nurture_prefs('org_crm_np_a', v_care, 'u_np_a', '{"sender_mode": "deal_owner"}');
  PERFORM pg_temp.eq(r.sender_user_id, NULL::TEXT, '4 sender cleared');

  -- Refusals.
  v_hint := pg_temp.refused(FORMAT($q$SELECT public.set_crm_pipeline_nurture_prefs('org_crm_np_a', %L, 'u_np_a', '{"early_days": 3, "colour": "red"}')$q$, v_care), '22023', 'changes_unsupported');
  PERFORM pg_temp.eq(v_hint::JSONB, '{"fields": ["colour"]}'::JSONB, '4 unsupported field named');
  PERFORM pg_temp.refused(FORMAT($q$SELECT public.set_crm_pipeline_nurture_prefs('org_crm_np_a', %L, 'u_np_a', '[1]')$q$, v_care), '22023', 'changes_invalid');
  v_hint := pg_temp.refused(FORMAT($q$SELECT public.set_crm_pipeline_nurture_prefs('org_crm_np_a', %L, 'u_np_a', '{"cold_days": 400}')$q$, v_care), '22023', 'value_invalid');
  PERFORM pg_temp.eq(v_hint::JSONB->>'constraint', 'pipeline_nurture_prefs_close_days_check', '4 close_days must be over cold_days');
  v_hint := pg_temp.refused(FORMAT($q$SELECT public.set_crm_pipeline_nurture_prefs('org_crm_np_a', %L, 'u_np_a', '{"early_days": 0}')$q$, v_care), '22023', 'value_invalid');
  PERFORM pg_temp.eq(v_hint::JSONB->>'constraint', 'pipeline_nurture_prefs_early_days_check', '4 early_days range');
  PERFORM pg_temp.refused(FORMAT($q$SELECT public.set_crm_pipeline_nurture_prefs('org_crm_np_a', %L, 'u_np_a', '{"early_days": "soon"}')$q$, v_care), '22023', 'value_invalid');
  PERFORM pg_temp.refused(FORMAT($q$SELECT public.set_crm_pipeline_nurture_prefs('org_crm_np_a', %L, 'u_np_a', '{"early_days": null}')$q$, v_care), '22023', 'value_invalid');
  PERFORM pg_temp.refused(FORMAT($q$SELECT public.set_crm_pipeline_nurture_prefs('org_crm_np_a', %L, 'u_np_a', '{"send_days": "{1,2}"}')$q$, v_care), '22023', 'value_invalid');
  PERFORM pg_temp.refused(FORMAT($q$SELECT public.set_crm_pipeline_nurture_prefs('org_crm_np_a', %L, 'u_np_a', '{"send_days": [0, 1]}')$q$, v_care), '22023', 'value_invalid');
  PERFORM pg_temp.refused(FORMAT($q$SELECT public.set_crm_pipeline_nurture_prefs('org_crm_np_a', %L, 'u_np_a', '{"send_days": []}')$q$, v_care), '22023', 'value_invalid');
  PERFORM pg_temp.refused(FORMAT($q$SELECT public.set_crm_pipeline_nurture_prefs('org_crm_np_a', %L, 'u_np_a', '{"send_start": "18:00"}')$q$, v_care), '22023', 'value_invalid');
  PERFORM pg_temp.refused(FORMAT($q$SELECT public.set_crm_pipeline_nurture_prefs('org_crm_np_a', %L, 'u_np_a', '{"send_end": "25:00"}')$q$, v_care), '22023', 'value_invalid');
  PERFORM pg_temp.refused(FORMAT($q$SELECT public.set_crm_pipeline_nurture_prefs('org_crm_np_a', %L, 'u_np_a', '{"language_mode": "fixed"}')$q$, v_care), '22023', 'value_invalid');
  PERFORM pg_temp.refused(FORMAT($q$SELECT public.set_crm_pipeline_nurture_prefs('org_crm_np_a', %L, 'u_np_a', '{"language_mode": "fixed", "language": "deu"}')$q$, v_care), '22023', 'value_invalid');
  PERFORM pg_temp.refused(FORMAT($q$SELECT public.set_crm_pipeline_nurture_prefs('org_crm_np_a', %L, 'u_np_a', '{"tone": "loud"}')$q$, v_care), '22023', 'value_invalid');
  PERFORM pg_temp.refused(FORMAT($q$SELECT public.set_crm_pipeline_nurture_prefs('org_crm_np_a', %L, 'u_np_a', %L)$q$, v_care,
    JSONB_BUILD_OBJECT('tone_words', REPEAT('a', 301))), '22023', 'value_invalid');
  PERFORM pg_temp.refused(FORMAT($q$SELECT public.set_crm_pipeline_nurture_prefs('org_crm_np_a', %L, 'u_np_a', %L)$q$, v_care,
    JSONB_BUILD_OBJECT('never_words', (SELECT JSONB_AGG('w' || g) FROM GENERATE_SERIES(1, 31) g))), '22023', 'value_invalid');
  PERFORM pg_temp.refused(FORMAT($q$SELECT public.set_crm_pipeline_nurture_prefs('org_crm_np_a', %L, 'u_np_a', %L)$q$, v_care,
    JSONB_BUILD_OBJECT('never_words', JSONB_BUILD_ARRAY(REPEAT('a', 61)))), '22023', 'value_invalid');
  PERFORM pg_temp.refused(FORMAT($q$SELECT public.set_crm_pipeline_nurture_prefs('org_crm_np_a', %L, 'u_np_a', %L)$q$, v_care,
    JSONB_BUILD_OBJECT('never_topics', (SELECT JSONB_AGG('t' || g) FROM GENERATE_SERIES(1, 11) g))), '22023', 'value_invalid');
  -- 30 words of 60 characters fit.
  r := public.set_crm_pipeline_nurture_prefs('org_crm_np_a', v_care, 'u_np_a',
    JSONB_BUILD_OBJECT('never_words', (SELECT JSONB_AGG(LPAD(g::TEXT, 60, 'x')) FROM GENERATE_SERIES(1, 30) g)));
  PERFORM pg_temp.eq(CARDINALITY(r.never_words), 30, '4 thirty words');
  -- Nothing of the refused calls was saved.
  PERFORM pg_temp.eq((SELECT early_days FROM public.pipeline_nurture_prefs WHERE pipeline_id = v_care), 10, '4 refusals saved nothing');
END $$;

-- 5. Account care.
DO $$
DECLARE
  v_care UUID := (SELECT id FROM ids WHERE k = 'care');
  r public.pipeline_account_care;
BEGIN
  r := public.set_crm_pipeline_account_care('org_crm_np_a', v_care, 'u_np_a', '{"checkin_days": 30, "upsell_rule_enabled": false}');
  PERFORM pg_temp.eq(r.checkin_days, 30, '5 checkin_days');
  PERFORM pg_temp.eq(r.renewal_lead_days, 60, '5 renewal kept');
  PERFORM pg_temp.eq(r.upsell_rule_enabled, FALSE, '5 upsell off');
  PERFORM pg_temp.refused(FORMAT($q$SELECT public.set_crm_pipeline_account_care('org_crm_np_a', %L, 'u_np_a', '{"checkin_days": 5}')$q$, v_care), '22023', 'value_invalid');
  PERFORM pg_temp.refused(FORMAT($q$SELECT public.set_crm_pipeline_account_care('org_crm_np_a', %L, 'u_np_a', '{"renewal_lead_days": 0}')$q$, v_care), '22023', 'value_invalid');
  PERFORM pg_temp.refused(FORMAT($q$SELECT public.set_crm_pipeline_account_care('org_crm_np_a', %L, 'u_np_a', '{"early_days": 5}')$q$, v_care), '22023', 'changes_unsupported');
END $$;

-- 6. Quiet periods.
DO $$
DECLARE
  v_care UUID := (SELECT id FROM ids WHERE k = 'care');
  q1 public.pipeline_quiet_periods;
  q2 public.pipeline_quiet_periods;
  v_list JSONB;
BEGIN
  q2 := public.add_crm_pipeline_quiet_period('org_crm_np_a', v_care, 'u_np_a', '2027-08-01', '2027-08-15', '  Summer  ');
  q1 := public.add_crm_pipeline_quiet_period('org_crm_np_a', v_care, 'u_np_a', '2026-12-24', '2027-01-02');
  PERFORM pg_temp.eq(q2.label, 'Summer', '6 label trimmed');
  PERFORM pg_temp.eq(q1.label, NULL::TEXT, '6 no label');
  SELECT s.quiet_periods INTO v_list FROM public.crm_pipeline_settings('org_crm_np_a', ARRAY[v_care]) s;
  PERFORM pg_temp.eq(JSONB_ARRAY_LENGTH(v_list), 2, '6 two periods');
  PERFORM pg_temp.eq(v_list->0->>'id', q1.id::TEXT, '6 oldest start first');
  PERFORM pg_temp.refused(FORMAT($q$SELECT public.add_crm_pipeline_quiet_period('org_crm_np_a', %L, 'u_np_a', '2027-01-02', '2027-01-01')$q$, v_care), '22023', 'dates_invalid');
  PERFORM pg_temp.refused(FORMAT($q$SELECT public.add_crm_pipeline_quiet_period('org_crm_np_a', %L, 'u_np_a', '2027-01-02', NULL)$q$, v_care), '22023', 'dates_invalid');
  PERFORM pg_temp.refused(FORMAT($q$SELECT public.add_crm_pipeline_quiet_period('org_crm_np_a', %L, 'u_np_a', '2027-01-02', '2027-01-03', %L)$q$, v_care, REPEAT('l', 81)), '22023', 'label_too_long');
  PERFORM pg_temp.refused(FORMAT($q$SELECT public.delete_crm_pipeline_quiet_period('org_crm_np_b', %L)$q$, q1.id), 'P0002', 'quiet_period_not_found');
  PERFORM pg_temp.eq(public.delete_crm_pipeline_quiet_period('org_crm_np_a', q1.id), TRUE, '6 deleted');
  PERFORM pg_temp.refused(FORMAT($q$SELECT public.delete_crm_pipeline_quiet_period('org_crm_np_a', %L)$q$, q1.id), 'P0002', 'quiet_period_not_found');
  -- At most 50.
  PERFORM public.add_crm_pipeline_quiet_period('org_crm_np_a', v_care, NULL, ('2028-01-01'::DATE + g), ('2028-01-01'::DATE + g))
  FROM GENERATE_SERIES(1, 49) g;
  PERFORM pg_temp.refused(FORMAT($q$SELECT public.add_crm_pipeline_quiet_period('org_crm_np_a', %L, 'u_np_a', '2029-01-01', '2029-01-01')$q$, v_care), '23514', 'quiet_periods_full');
END $$;

-- 7. Archiving stops account care: open check-in tasks of the pipeline are cancelled, nothing else; the pipeline is
--    then read only, and still readable.
DO $$
DECLARE
  v_care UUID := (SELECT id FROM ids WHERE k = 'care');
  v_other UUID := (SELECT id FROM ids WHERE k = 'other');
  v_quiet UUID := (SELECT id FROM public.pipeline_quiet_periods WHERE pipeline_id = (SELECT id FROM ids WHERE k = 'care') LIMIT 1);
BEGIN
  INSERT INTO public.tasks (id, organization_id, title, status, task_type, metadata) VALUES
    ('a4710000-0000-4000-8000-000000000001', 'org_crm_np_a', 'open check-in', 'pending', 'manual_outreach',
      JSONB_BUILD_OBJECT('reason', 'account_checkin', 'pipeline_id', v_care)),
    ('a4710000-0000-4000-8000-000000000002', 'org_crm_np_a', 'scheduled check-in', 'scheduled', 'manual_outreach',
      JSONB_BUILD_OBJECT('reason', 'account_checkin', 'pipeline_id', v_care)),
    ('a4710000-0000-4000-8000-000000000003', 'org_crm_np_a', 'done check-in', 'completed', 'manual_outreach',
      JSONB_BUILD_OBJECT('reason', 'account_checkin', 'pipeline_id', v_care)),
    ('a4710000-0000-4000-8000-000000000004', 'org_crm_np_a', 'other pipeline check-in', 'pending', 'manual_outreach',
      JSONB_BUILD_OBJECT('reason', 'account_checkin', 'pipeline_id', v_other)),
    ('a4710000-0000-4000-8000-000000000005', 'org_crm_np_a', 'upsell task', 'pending', 'manual_outreach',
      JSONB_BUILD_OBJECT('reason', 'upsell_signal', 'pipeline_id', v_care)),
    ('a4710000-0000-4000-8000-000000000006', 'org_crm_np_b', 'B check-in, same pipeline id', 'pending', 'manual_outreach',
      JSONB_BUILD_OBJECT('reason', 'account_checkin', 'pipeline_id', v_care));

  -- Closing to new deals does not stop it.
  PERFORM public.set_crm_pipeline_state('org_crm_np_a', v_care, 'u_np_a', 'closed_to_new');
  PERFORM pg_temp.eq((SELECT COUNT(*) FROM public.tasks WHERE status = 'cancelled'), 0::BIGINT, '7 closed_to_new cancels nothing');

  PERFORM public.set_crm_pipeline_state('org_crm_np_a', v_care, 'u_np_a', 'archived');
  PERFORM pg_temp.eq((SELECT ARRAY_AGG(title ORDER BY title) FROM public.tasks WHERE status = 'cancelled'),
    ARRAY['open check-in', 'scheduled check-in'], '7 the open check-ins cancelled');
  PERFORM pg_temp.eq((SELECT metadata->>'cancelled_reason' FROM public.tasks WHERE id = 'a4710000-0000-4000-8000-000000000001'),
    'pipeline_archived', '7 reason');
  PERFORM pg_temp.eq((SELECT metadata->>'reason' FROM public.tasks WHERE id = 'a4710000-0000-4000-8000-000000000001'),
    'account_checkin', '7 metadata kept');

  PERFORM pg_temp.refused(FORMAT($q$SELECT public.set_crm_pipeline_nurture_prefs('org_crm_np_a', %L, 'u_np_a', '{"early_days": 7}')$q$, v_care), '23514', 'pipeline_archived');
  PERFORM pg_temp.refused(FORMAT($q$SELECT public.set_crm_pipeline_account_care('org_crm_np_a', %L, 'u_np_a', '{"checkin_days": 60}')$q$, v_care), '23514', 'pipeline_archived');
  PERFORM pg_temp.refused(FORMAT($q$SELECT public.add_crm_pipeline_quiet_period('org_crm_np_a', %L, 'u_np_a', '2029-01-01', '2029-01-01')$q$, v_care), '23514', 'pipeline_archived');
  PERFORM pg_temp.refused(FORMAT($q$SELECT public.delete_crm_pipeline_quiet_period('org_crm_np_a', %L)$q$, v_quiet), '23514', 'pipeline_archived');
  PERFORM pg_temp.eq((SELECT s.nurture->>'early_days' FROM public.crm_pipeline_settings('org_crm_np_a', ARRAY[v_care]) s), '10', '7 still readable');

  -- A restore brings nothing back; a second archive finds nothing new to cancel.
  PERFORM public.set_crm_pipeline_state('org_crm_np_a', v_care, 'u_np_a', 'closed_to_new');
  PERFORM pg_temp.eq((SELECT COUNT(*) FROM public.tasks WHERE status = 'cancelled'), 2::BIGINT, '7 restore keeps them cancelled');
END $$;

-- 8. Security (house rule 4): RLS on, no grants to anon or authenticated, functions SECURITY DEFINER.
DO $$
BEGIN
  PERFORM pg_temp.eq((SELECT COUNT(*) FROM pg_class WHERE relname IN ('pipeline_nurture_prefs', 'pipeline_quiet_periods', 'pipeline_account_care') AND relrowsecurity), 3::BIGINT, '8 rls');
  PERFORM pg_temp.eq((SELECT COUNT(*) FROM information_schema.role_table_grants WHERE table_name IN ('pipeline_nurture_prefs', 'pipeline_quiet_periods', 'pipeline_account_care') AND grantee IN ('anon', 'authenticated')), 0::BIGINT, '8 no table grants');
  PERFORM pg_temp.eq((SELECT BOOL_AND(prosecdef) FROM pg_proc WHERE proname IN ('crm_pipeline_settings', 'set_crm_pipeline_nurture_prefs', 'set_crm_pipeline_account_care', 'add_crm_pipeline_quiet_period', 'delete_crm_pipeline_quiet_period', 'crm_pipeline_settings_rows', 'crm_pipeline_for_settings_edit')), TRUE, '8 security definer');
  PERFORM pg_temp.eq((SELECT COUNT(*) FROM pg_proc WHERE proname IN ('crm_pipeline_settings', 'set_crm_pipeline_nurture_prefs', 'set_crm_pipeline_account_care', 'add_crm_pipeline_quiet_period', 'delete_crm_pipeline_quiet_period') AND HAS_FUNCTION_PRIVILEGE('authenticated', oid, 'EXECUTE')), 0::BIGINT, '8 no execute for authenticated');
END $$;

ROLLBACK;
\echo 'crm-nurture-prefs contract passed.'
