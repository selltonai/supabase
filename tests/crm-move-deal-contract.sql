\set ON_ERROR_STOP on

-- 512 (CRM C1, F4): a person moves one open deal to another active pipeline. Run with tests/run-crm-move-deal-contract.sh.
-- Everything rolls back.
BEGIN;
SET LOCAL TIME ZONE 'UTC';
ALTER TABLE public.tasks ADD COLUMN IF NOT EXISTS body TEXT, ADD COLUMN IF NOT EXISTS pre_generated_copy TEXT;
ALTER TABLE public.campaigns ADD COLUMN IF NOT EXISTS status TEXT;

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
      RAISE EXCEPTION 'expected % % for [%], got % % %', p_state, p_detail, LEFT(p_sql, 200), v_state, v_detail, SQLERRM;
    END IF;
    RETURN COALESCE(v_hint, '');
  END;
  RAISE EXCEPTION 'expected % % for [%], got no error', p_state, p_detail, LEFT(p_sql, 200);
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
CREATE FUNCTION pg_temp.move(p_deal UUID, p_actor TEXT, p_from UUID, p_to UUID, p_stage UUID DEFAULT NULL,
                             p_own BOOLEAN DEFAULT FALSE, p_org TEXT DEFAULT 'org_mv_a') RETURNS TEXT
LANGUAGE sql AS $$
  SELECT FORMAT('SELECT public.move_crm_deal_to_pipeline(%L, %L, %L, %L, %L, %L, %L)', p_org, p_deal, p_actor, p_from, p_to,
                p_stage, p_own);
$$;

INSERT INTO public.organization (id, name) VALUES ('org_mv_a', 'Move A'), ('org_mv_b', 'Move B');
INSERT INTO public."user" (id, email) VALUES ('u_mv', 'mv1@example.com'), ('u_mv_2', 'mv2@example.com'), ('u_mv_out', 'mv3@example.com');
INSERT INTO public.user_organizations (user_id, organization_id) VALUES
  ('u_mv', 'org_mv_a'), ('u_mv_2', 'org_mv_a'), ('u_mv_out', 'org_mv_b');
INSERT INTO public.companies (id, organization_id, name)
SELECT ('c5120000-0000-4000-8000-0000000000' || LPAD(n::TEXT, 2, '0'))::UUID, 'org_mv_a', 'Company ' || n
FROM GENERATE_SERIES(1, 12) n;
INSERT INTO public.contacts (id, organization_id, name) VALUES
  ('a5120000-0000-4000-8000-000000000001', 'org_mv_a', 'Mia Main'),
  ('a5120000-0000-4000-8000-000000000002', 'org_mv_a', 'Carl Champion');
INSERT INTO public.company_contacts (organization_id, company_id, contact_id) VALUES
  ('org_mv_a', 'c5120000-0000-4000-8000-000000000001', 'a5120000-0000-4000-8000-000000000001'),
  ('org_mv_a', 'c5120000-0000-4000-8000-000000000001', 'a5120000-0000-4000-8000-000000000002');
INSERT INTO public.deal_labels (id, organization_id, name) VALUES ('b5120000-0000-4000-8000-000000000001', 'org_mv_a', 'Hot');

CREATE TEMP TABLE ids (k TEXT PRIMARY KEY, id UUID);
CREATE TEMP TABLE before_move AS SELECT d.* FROM public.deals d WITH NO DATA;

DO $$
DECLARE
  v_def UUID;
  v_up public.pipelines;
  v_ren public.pipelines;
  v_old public.pipelines;
  v_b UUID;
  v_dead UUID;
BEGIN
  v_def := public.ensure_crm_default_pipeline('org_mv_a');
  v_up := public.create_crm_pipeline('org_mv_a', 'u_mv', 'Upsell', 'upsell',
    '[{"name":"First","meaning":"lead"},{"name":"Second","meaning":"lead"},{"name":"Offer","meaning":"presentation"},
      {"name":"Terms","meaning":"negotiation"}]');
  v_ren := public.create_crm_pipeline('org_mv_a', 'u_mv', 'Renewals', 'renewal', '[{"name":"Check","meaning":"lead"}]');
  v_old := public.create_crm_pipeline('org_mv_a', 'u_mv', 'Old', 'new_business', '[{"name":"Check","meaning":"lead"}]');
  v_dead := (public.create_crm_pipeline('org_mv_a', 'u_mv', 'Dead', 'new_business', '[{"name":"Check","meaning":"lead"}]')).id;
  PERFORM public.set_crm_pipeline_state('org_mv_a', v_old.id, 'u_mv', 'closed_to_new');
  PERFORM public.set_crm_pipeline_state('org_mv_a', v_dead, 'u_mv', 'closed_to_new');
  PERFORM public.set_crm_pipeline_state('org_mv_a', v_dead, 'u_mv', 'archived');
  v_b := public.ensure_crm_default_pipeline('org_mv_b');
  INSERT INTO ids VALUES ('def', v_def), ('up', v_up.id), ('ren', v_ren.id), ('old', v_old.id), ('dead', v_dead), ('b', v_b);
  INSERT INTO ids SELECT 'up_' || s.position, s.id FROM public.pipeline_stages s WHERE s.pipeline_id = v_up.id;
  INSERT INTO ids SELECT 'ren_0', s.id FROM public.pipeline_stages s WHERE s.pipeline_id = v_ren.id;
  INSERT INTO ids SELECT 'b_0', s.id FROM public.pipeline_stages s WHERE s.pipeline_id = v_b ORDER BY s.position LIMIT 1;
  INSERT INTO ids SELECT 'def_' || s.meaning, s.id FROM public.pipeline_stages s WHERE s.pipeline_id = v_def;
END $$;

INSERT INTO public.deals (id, organization_id, company_id, name, stage, owner_user_id, primary_contact_id, amount, currency,
                          pipeline_id, source_kind, goal, expected_close_date, last_activity_at, nurture_enabled)
SELECT ('d5120000-0000-4000-8000-0000000000' || LPAD(n::TEXT, 2, '0'))::UUID, 'org_mv_a',
       ('c5120000-0000-4000-8000-0000000000' || LPAD(n::TEXT, 2, '0'))::UUID, 'Deal ' || n, 'MEETING_BOOKED', 'u_mv',
       CASE WHEN n = 1 THEN 'a5120000-0000-4000-8000-000000000001'::UUID END, 100, 'EUR',
       (SELECT id FROM ids WHERE k = 'def'), 'manual', 'sign an NDA', DATE '2027-01-31', NOW() - INTERVAL '3 days', TRUE
FROM GENERATE_SERIES(1, 10) n;
INSERT INTO public.deal_lines (deal_id, organization_id, name, quantity, unit_price, position) VALUES
  ('d5120000-0000-4000-8000-000000000001', 'org_mv_a', 'Licence', 2, 50, 0);
INSERT INTO public.deal_people (deal_id, organization_id, contact_id, role) VALUES
  ('d5120000-0000-4000-8000-000000000001', 'org_mv_a', 'a5120000-0000-4000-8000-000000000002', 'champion');
INSERT INTO public.deal_label_links (deal_id, label_id, organization_id) VALUES
  ('d5120000-0000-4000-8000-000000000001', 'b5120000-0000-4000-8000-000000000001', 'org_mv_a');
INSERT INTO public.deal_activities (deal_id, organization_id, activity_type, actor, title, metadata, bumps_last_activity) VALUES
  ('d5120000-0000-4000-8000-000000000001', 'org_mv_a', 'note', 'user', 'A note', '{"content":"keep me"}', FALSE);

-- 1. The refusals --------------------------------------------------------------------------------------------------------
DO $$
DECLARE
  d1 UUID := 'd5120000-0000-4000-8000-000000000001';
  def UUID := (SELECT id FROM ids WHERE k = 'def');
  up UUID := (SELECT id FROM ids WHERE k = 'up');
  h TEXT;
BEGIN
  PERFORM pg_temp.refused(pg_temp.move(d1, NULL, def, up), '23514', 'person_required');
  PERFORM pg_temp.refused(pg_temp.move(d1, '  ', def, up), '23514', 'person_required');
  PERFORM pg_temp.refused(pg_temp.move(d1, 'u_mv_out', def, up), '23514', 'person_required');
  PERFORM pg_temp.refused(pg_temp.move(d1, 'u_mv', NULL, up), '22023', 'input_missing');
  PERFORM pg_temp.refused(pg_temp.move(d1, 'u_mv', def, NULL), '22023', 'input_missing');
  PERFORM pg_temp.refused(pg_temp.move('d5120000-0000-4000-8000-000000000099', 'u_mv', def, up), 'P0002', 'deal_not_found');
  PERFORM pg_temp.refused(pg_temp.move(d1, 'u_mv', def, (SELECT id FROM ids WHERE k = 'b')), 'P0002', 'pipeline_not_found');
  PERFORM pg_temp.refused(pg_temp.move(d1, 'u_mv_out', def, (SELECT id FROM ids WHERE k = 'b'), NULL, FALSE, 'org_mv_b'), 'P0002', 'deal_not_found');
  -- a member moves only a deal they may edit
  -- fail closed: without p_only_own, or with NULL, another owner's deal is hidden; only an explicit FALSE (an admin) opens it
  PERFORM pg_temp.refused(FORMAT('SELECT public.move_crm_deal_to_pipeline(%L, %L, %L, %L, %L)', 'org_mv_a', d1, 'u_mv_2', def, up), 'P0002', 'deal_not_found');
  PERFORM pg_temp.refused(pg_temp.move(d1, 'u_mv_2', def, up, NULL, NULL), 'P0002', 'deal_not_found');
  PERFORM pg_temp.refused(pg_temp.move(d1, 'u_mv_2', def, up, NULL, TRUE), 'P0002', 'deal_not_found');
  PERFORM pg_temp.refused(pg_temp.move(d1, 'u_mv', def, def), '23514', 'same_pipeline');
  h := pg_temp.refused(pg_temp.move(d1, 'u_mv', up, (SELECT id FROM ids WHERE k = 'ren')), '23514', 'deal_moved_already');
  PERFORM pg_temp.eq(h::JSONB->>'pipeline_id', def::TEXT, '1 hint names the pipeline it is in');
  h := pg_temp.refused(pg_temp.move(d1, 'u_mv', def, (SELECT id FROM ids WHERE k = 'old')), '23514', 'pipeline_not_active');
  PERFORM pg_temp.eq(h::JSONB->>'state', 'closed_to_new', '1 closed to new');
  h := pg_temp.refused(pg_temp.move(d1, 'u_mv', def, (SELECT id FROM ids WHERE k = 'dead')), '23514', 'pipeline_not_active');
  PERFORM pg_temp.eq(h::JSONB->>'state', 'archived', '1 archived');
  PERFORM pg_temp.refused(pg_temp.move(d1, 'u_mv', def, up, (SELECT id FROM ids WHERE k = 'ren_0')), '23514', 'stage_other_pipeline');
  PERFORM pg_temp.refused(pg_temp.move(d1, 'u_mv', def, up, (SELECT id FROM ids WHERE k = 'b_0')), '23514', 'stage_other_pipeline');
  -- the company has an open deal there
  INSERT INTO public.deals (id, organization_id, company_id, name, stage, owner_user_id, currency, pipeline_id, source_kind)
  VALUES ('d5120000-0000-4000-8000-000000000050', 'org_mv_a', 'c5120000-0000-4000-8000-000000000002', 'Other', 'LEAD', 'u_mv',
          'EUR', up, 'manual');
  h := pg_temp.refused(pg_temp.move('d5120000-0000-4000-8000-000000000002', 'u_mv', def, up), '23514', 'open_deal_in_pipeline');
  PERFORM pg_temp.eq(h::JSONB->>'deal_id', 'd5120000-0000-4000-8000-000000000050', '1 the other deal is named');
  -- a closed deal
  PERFORM public.ensure_crm_close_reasons('org_mv_a');
  PERFORM public.update_crm_deal('d5120000-0000-4000-8000-000000000003', 'org_mv_a', 'u_mv', JSONB_BUILD_OBJECT('stage', 'WON',
    'close_reason_code', (SELECT r.code FROM public.close_reasons r WHERE r.organization_id = 'org_mv_a' AND r.outcome = 'won'
                          AND r.is_active AND NOT r.is_system ORDER BY r.code LIMIT 1)));
  PERFORM pg_temp.refused(pg_temp.move('d5120000-0000-4000-8000-000000000003', 'u_mv', def, up), '23514', 'deal_closed');
  -- 473's refusal stays
  PERFORM pg_temp.refused(FORMAT('SELECT public.update_crm_deal(%L::uuid, %L, %L, %L::jsonb)', d1, 'org_mv_a', 'u_mv',
    JSONB_BUILD_OBJECT('pipeline_stage_id', (SELECT id FROM ids WHERE k = 'up_0'))), '23514', 'stage_other_pipeline');
  PERFORM pg_temp.eq((SELECT COUNT(*) FROM public.deal_activities WHERE activity_type = 'pipeline_move'), 0::BIGINT, '1 nothing written');
  PERFORM set_config('app.crm_actor', '', TRUE), set_config('app.crm_actor_user_id', '', TRUE), set_config('app.crm_contact_id', '', TRUE);
END $$;

-- 2. The move: stage by meaning, everything else stays -----------------------------------------------------------------
INSERT INTO before_move SELECT d.* FROM public.deals d WHERE d.id = 'd5120000-0000-4000-8000-000000000001';
DO $$
DECLARE
  d1 UUID := 'd5120000-0000-4000-8000-000000000001';
  def UUID := (SELECT id FROM ids WHERE k = 'def');
  up UUID := (SELECT id FROM ids WHERE k = 'up');
  r JSONB;
  d public.deals;
  b before_move;
  a RECORD;
BEGIN
  PERFORM public.set_crm_pipeline_nurture_prefs('org_mv_a', up, 'u_mv', '{"early_days": 30, "later_days": 40}');
  r := public.move_crm_deal_to_pipeline('org_mv_a', d1, 'u_mv', def, up);
  SELECT * INTO d FROM public.deals WHERE id = d1;
  SELECT * INTO b FROM before_move;
  PERFORM pg_temp.eq(d.pipeline_id, up, '2 pipeline');
  -- meeting_booked is missing there: the nearest earlier meaning, its first stage
  PERFORM pg_temp.eq(d.pipeline_stage_id, (SELECT id FROM ids WHERE k = 'up_0'), '2 stage by meaning');
  PERFORM pg_temp.eq(d.stage::TEXT, 'LEAD', '2 the meaning follows');
  PERFORM pg_temp.eq(d.stage_updated_at >= NOW(), TRUE, '2 the stage time is new');
  PERFORM pg_temp.eq(TO_JSONB(d) - ARRAY['pipeline_id', 'pipeline_stage_id', 'stage', 'stage_updated_at', 'updated_at', 'next_nurture_at', 'last_activity_at'],
                     TO_JSONB(b) - ARRAY['pipeline_id', 'pipeline_stage_id', 'stage', 'stage_updated_at', 'updated_at', 'next_nurture_at', 'last_activity_at'],
                     '2 everything else stays');
  PERFORM pg_temp.eq(d.goal, 'sign an NDA', '2 goal');
  PERFORM pg_temp.eq((SELECT COUNT(*) FROM public.deal_lines WHERE deal_id = d1), 1::BIGINT, '2 lines');
  PERFORM pg_temp.eq((SELECT COUNT(*) FROM public.deal_people WHERE deal_id = d1), 2::BIGINT, '2 people');
  PERFORM pg_temp.eq((SELECT COUNT(*) FROM public.deal_label_links WHERE deal_id = d1), 1::BIGINT, '2 labels');
  PERFORM pg_temp.eq((SELECT COUNT(*) FROM public.deal_activities WHERE deal_id = d1 AND activity_type = 'note'), 1::BIGINT, '2 notes');
  -- one pipeline_move row, a person's
  PERFORM pg_temp.eq((SELECT COUNT(*) FROM public.deal_activities WHERE deal_id = d1 AND activity_type = 'pipeline_move'), 1::BIGINT, '2 one row');
  SELECT * INTO a FROM public.deal_activities WHERE deal_id = d1 AND activity_type = 'pipeline_move';
  PERFORM pg_temp.eq(a.actor::TEXT, 'user', '2 actor');
  PERFORM pg_temp.eq(a.actor_user_id::TEXT, 'u_mv', '2 actor user');
  PERFORM pg_temp.eq(a.bumps_last_activity, FALSE, '2 not a touch');
  PERFORM pg_temp.eq(a.metadata, JSONB_BUILD_OBJECT('from_pipeline_id', def, 'to_pipeline_id', up,
    'from_stage_id', b.pipeline_stage_id, 'to_stage_id', (SELECT id FROM ids WHERE k = 'up_0'), 'from_stage', 'MEETING_BOOKED',
    'to_stage', 'LEAD', 'reason', 'moved_by_hand'), '2 metadata');
  -- the stage path the reports read (467) knows the new meaning
  PERFORM pg_temp.eq((SELECT COUNT(*) FROM public.deal_activities WHERE deal_id = d1 AND activity_type = 'stage_change' AND actor_user_id = 'u_mv'), 1::BIGINT, '2 stage_change');
  -- the target's 30 days count from the last activity
  PERFORM pg_temp.eq(d.next_nurture_at, d.last_activity_at + INTERVAL '30 days', '2 next follow-up');
  PERFORM pg_temp.eq((r->>'next_nurture_at')::TIMESTAMPTZ, d.next_nurture_at, '2 answered');
  PERFORM pg_temp.eq((r->>'pushes_queued')::INTEGER, 0, '2 nothing pushed');
  PERFORM pg_temp.eq(COALESCE(current_setting('app.crm_actor', TRUE), ''), '', '2 the actor is put back');
  PERFORM pg_temp.eq(COALESCE(current_setting('app.crm_keep_updated_at', TRUE), ''), '', '2 the switch is put back');
  -- health reads the target: no statistics there yet, a new stage time
  PERFORM pg_temp.eq((SELECT (h.facts->>'days_in_stage')::NUMERIC < 1 FROM public.crm_deal_health('org_mv_a', ARRAY[d1]) h), TRUE, '2 health');
END $$;

-- 3. A chosen stage of the same meaning writes no stage_change; an old quiet deal is at least a day ahead; follow-ups off
DO $$
DECLARE
  def UUID := (SELECT id FROM ids WHERE k = 'def');
  up UUID := (SELECT id FROM ids WHERE k = 'up');
  ren UUID := (SELECT id FROM ids WHERE k = 'ren');
  d4 UUID := 'd5120000-0000-4000-8000-000000000004';
  d5 UUID := 'd5120000-0000-4000-8000-000000000005';
  d6 UUID := 'd5120000-0000-4000-8000-000000000006';
  n INTEGER;
BEGIN
  UPDATE public.deals SET stage = 'LEAD' WHERE id = d4;
  UPDATE public.deals SET last_activity_at = NOW() - INTERVAL '400 days' WHERE id = d4;
  SELECT COUNT(*) INTO n FROM public.deal_activities WHERE deal_id = d4 AND activity_type = 'stage_change';
  PERFORM public.move_crm_deal_to_pipeline('org_mv_a', d4, 'u_mv', def, up, (SELECT id FROM ids WHERE k = 'up_1'), TRUE);
  PERFORM pg_temp.eq((SELECT pipeline_stage_id FROM public.deals WHERE id = d4), (SELECT id FROM ids WHERE k = 'up_1'), '3 the chosen stage');
  PERFORM pg_temp.eq((SELECT COUNT(*)::INTEGER FROM public.deal_activities WHERE deal_id = d4 AND activity_type = 'stage_change'), n, '3 no stage_change');
  PERFORM pg_temp.eq((SELECT next_nurture_at FROM public.deals WHERE id = d4), NOW() + INTERVAL '1 day', '3 a day ahead, never now');
  -- a target with follow-ups off, then a deal with its own switch off
  PERFORM public.update_crm_pipeline('org_mv_a', ren, 'u_mv', '{"followups_enabled": false}');
  UPDATE public.deals SET next_nurture_at = NOW() WHERE id IN (d5, d6);
  PERFORM public.move_crm_deal_to_pipeline('org_mv_a', d5, 'u_mv', def, ren);
  PERFORM pg_temp.eq((SELECT next_nurture_at FROM public.deals WHERE id = d5), NULL::TIMESTAMPTZ, '3 follow-ups off');
  PERFORM pg_temp.eq((SELECT nurture_enabled FROM public.deals WHERE id = d5), TRUE, '3 the own switch stays');
  UPDATE public.deals SET nurture_enabled = FALSE WHERE id = d6;
  PERFORM public.move_crm_deal_to_pipeline('org_mv_a', d6, 'u_mv', def, up);
  PERFORM pg_temp.eq((SELECT next_nurture_at FROM public.deals WHERE id = d6), NULL::TIMESTAMPTZ, '3 own switch off');
  PERFORM pg_temp.eq((SELECT nurture_enabled FROM public.deals WHERE id = d6), FALSE, '3 off stays off');
END $$;

-- 4. The drafts waiting -------------------------------------------------------------------------------------------------
DO $$
DECLARE
  def UUID := (SELECT id FROM ids WHERE k = 'def');
  up UUID := (SELECT id FROM ids WHERE k = 'up');
  ren UUID := (SELECT id FROM ids WHERE k = 'ren');
  d7 UUID := 'd5120000-0000-4000-8000-000000000007';
  d8 UUID := 'd5120000-0000-4000-8000-000000000008';
  r JSONB;
  m JSONB;
BEGIN
  INSERT INTO public.tasks (id, organization_id, deal_id, title, task_type, status, body, pre_generated_copy, metadata) VALUES
    ('75120000-0000-4000-8000-000000000001', 'org_mv_a', d7, 'follow-up', 'nurture_reminder', 'pending', 'Hello', 'Hello', '{"channel":"email","refreshed_reason":"deal_goal_changed"}'),
    ('75120000-0000-4000-8000-000000000002', 'org_mv_a', d7, 'edited', 'nurture_reminder', 'pending', 'Mine', NULL, '{"ai_original_copy":"x"}'),
    ('75120000-0000-4000-8000-000000000003', 'org_mv_a', d7, 'asked', 'manual_outreach', 'scheduled', NULL, 'Asked text', NULL),
    ('75120000-0000-4000-8000-000000000004', 'org_mv_a', d7, 'decide', 'nurture_reminder', 'pending', NULL, '  ', '{"no_draft":true}'),
    ('75120000-0000-4000-8000-000000000005', 'org_mv_a', d7, 'sent', 'nurture_reminder', 'completed', 'Sent', NULL, '{}'),
    ('75120000-0000-4000-8000-000000000006', 'org_mv_a', d7, 'play step', 'review_draft', 'pending', 'Play', NULL, '{}'),
    ('75120000-0000-4000-8000-000000000007', 'org_mv_a', d7, 'answer', 'review_reply', 'pending', 'Answer', NULL, '{"source":"reply"}'),
    ('75120000-0000-4000-8000-000000000008', 'org_mv_a', d7, 'booking', 'review_reply', 'pending', 'Booking', NULL, '{"source":"deal_nurture"}'),
    ('75120000-0000-4000-8000-000000000009', 'org_mv_a', d8, 'another deal', 'nurture_reminder', 'pending', 'Hello', NULL, '{}');
  r := public.move_crm_deal_to_pipeline('org_mv_a', d7, 'u_mv', def, up);
  PERFORM pg_temp.eq((r->>'drafts_marked')::INTEGER, 4, '4 marked');
  PERFORM pg_temp.eq((r->>'drafts_to_rewrite')::INTEGER, 2, '4 to rewrite');
  SELECT metadata INTO m FROM public.tasks WHERE id = '75120000-0000-4000-8000-000000000001';
  PERFORM pg_temp.eq(m->>'stale_reason', 'pipeline_moved', '4 reason');
  PERFORM pg_temp.eq(m->'stale_rewrite', 'true'::JSONB, '4 rewrite');
  PERFORM pg_temp.eq(m->>'moved_draft_text', 'Hello', '4 the text it held');
  PERFORM pg_temp.eq(m ? 'refreshed_reason', FALSE, '4 an older rewrite note goes');
  PERFORM pg_temp.eq(m->>'channel', 'email', '4 the rest stays');
  PERFORM pg_temp.eq((m->>'stale_at')::TIMESTAMPTZ, NOW(), '4 when');
  PERFORM pg_temp.eq((SELECT metadata->'stale_rewrite' FROM public.tasks WHERE id = '75120000-0000-4000-8000-000000000002'), 'false'::JSONB, '4 an edited draft is not rewritten');
  PERFORM pg_temp.eq((SELECT metadata->>'moved_draft_text' FROM public.tasks WHERE id = '75120000-0000-4000-8000-000000000003'), 'Asked text', '4 asked');
  PERFORM pg_temp.eq((SELECT COUNT(*) FROM public.tasks WHERE id::TEXT LIKE '75120000-%' AND metadata->>'stale_reason' = 'pipeline_moved'
                      AND RIGHT(id::TEXT, 1) IN ('4', '5', '6', '7', '9')), 0::BIGINT, '4 nothing else');
  -- follow-ups off in the target: marked, never rewritten
  r := public.move_crm_deal_to_pipeline('org_mv_a', d8, 'u_mv', def, ren);
  PERFORM pg_temp.eq((r->>'drafts_marked')::INTEGER, 1, '4 marked there too');
  PERFORM pg_temp.eq((r->>'drafts_to_rewrite')::INTEGER, 0, '4 not rewritten there');
END $$;

-- 5. A deal linked to a CRM ------------------------------------------------------------------------------------------------
DO $$
DECLARE
  def UUID := (SELECT id FROM ids WHERE k = 'def');
  up UUID := (SELECT id FROM ids WHERE k = 'up');
  ren UUID := (SELECT id FROM ids WHERE k = 'ren');
  d9 UUID := 'd5120000-0000-4000-8000-000000000009';
  d10 UUID := 'd5120000-0000-4000-8000-000000000010';
  c public.crm_connections;
  h TEXT;
  r JSONB;
  o public.crm_sync_outbox;
BEGIN
  c := public.crm_connect('org_mv_a', 'hubspot', '512', 'oauth', '{}', 'u_mv');
  UPDATE public.crm_connections SET status = 'active' WHERE id = c.id;
  INSERT INTO public.crm_external_ids (organization_id, connection_id, object, sellton_id, remote_id) VALUES
    ('org_mv_a', c.id, 'deal', d9, 'r9'), ('org_mv_a', c.id, 'pipeline', def, 'rp1'),
    ('org_mv_a', c.id, 'stage', (SELECT id FROM ids WHERE k = 'def_meeting_booked'), 'rs1');
  h := pg_temp.refused(pg_temp.move(d9, 'u_mv', def, up), '23514', 'target_not_linked');
  PERFORM pg_temp.eq(h::JSONB->>'display_name', 'HubSpot', '5 the connection''s name');
  PERFORM pg_temp.eq((SELECT COUNT(*) FROM public.crm_sync_outbox), 0::BIGINT, '5 nothing queued by a refusal');
  INSERT INTO public.crm_external_ids (organization_id, connection_id, object, sellton_id, remote_id) VALUES
    ('org_mv_a', c.id, 'pipeline', up, 'rp2'),
    ('org_mv_a', c.id, 'stage', (SELECT id FROM ids WHERE k = 'up_2'), 'rs2');
  PERFORM pg_temp.refused(pg_temp.move(d9, 'u_mv', def, up), '23514', 'stage_not_linked');
  r := public.move_crm_deal_to_pipeline('org_mv_a', d9, 'u_mv', def, up, (SELECT id FROM ids WHERE k = 'up_2'));
  PERFORM pg_temp.eq((r->>'pushes_queued')::INTEGER, 1, '5 pushed');
  SELECT * INTO o FROM public.crm_sync_outbox WHERE sellton_id = d9;
  PERFORM pg_temp.eq(o.object || ' ' || o.operation || ' ' || o.status, 'deal update waiting', '5 the row');
  PERFORM pg_temp.eq(o.fields, ARRAY['pipeline_id', 'pipeline_stage_id'], '5 its fields');
  PERFORM pg_temp.eq(o.connection_id, c.id, '5 its connection');
  PERFORM pg_temp.eq((SELECT COUNT(*) FROM public.crm_jobs WHERE organization_id = 'org_mv_a' AND kind = 'sync_push'), 1::BIGINT, '5 one push job');
  -- a pull of the same deal that does not name the pipeline leaves the move
  PERFORM public.crm_sync_deals('org_mv_a', c.id, NULL, JSONB_BUILD_ARRAY(JSONB_BUILD_OBJECT('key', 'r9', 'name', 'Renamed there')));
  PERFORM pg_temp.eq((SELECT pipeline_id FROM public.deals WHERE id = d9), up, '5 a pull without the pipeline leaves it');
  -- a pull that names the old stage without its pipeline cannot put it half back
  PERFORM pg_temp.eq((SELECT x.skip_reason FROM public.crm_sync_deals('org_mv_a', c.id, NULL, JSONB_BUILD_ARRAY(JSONB_BUILD_OBJECT(
    'key', 'r9', 'pipeline_stage_id', (SELECT id FROM ids WHERE k = 'def_meeting_booked')))) x), 'stage_not_in_pipeline', '5 never half');
  PERFORM pg_temp.eq((SELECT COUNT(*) FROM public.deals d JOIN public.pipeline_stages s ON s.id = d.pipeline_stage_id
                      WHERE d.organization_id = 'org_mv_a' AND s.pipeline_id <> d.pipeline_id), 0::BIGINT, '5 pipeline and stage agree');
  -- a deal on its way out
  INSERT INTO public.crm_sync_outbox (organization_id, connection_id, object, sellton_id, operation) VALUES ('org_mv_a', c.id, 'deal', d10, 'create');
  PERFORM pg_temp.refused(pg_temp.move(d10, 'u_mv', def, up), '23514', 'create_on_its_way');
  DELETE FROM public.crm_sync_outbox WHERE sellton_id = d10;
  -- a disconnected CRM holds nobody
  PERFORM public.crm_disconnect('org_mv_a', c.id, 'u_mv');
  r := public.move_crm_deal_to_pipeline('org_mv_a', d9, 'u_mv', up, ren);
  PERFORM pg_temp.eq((r->>'pushes_queued')::INTEGER, 0, '5 no push after a disconnect');
END $$;

-- 6. Rights ---------------------------------------------------------------------------------------------------------------
DO $$
BEGIN
  IF HAS_FUNCTION_PRIVILEGE('anon', 'public.move_crm_deal_to_pipeline(text,uuid,text,uuid,uuid,uuid,boolean,timestamptz)', 'EXECUTE')
     OR HAS_FUNCTION_PRIVILEGE('authenticated', 'public.move_crm_deal_to_pipeline(text,uuid,text,uuid,uuid,uuid,boolean,timestamptz)', 'EXECUTE')
     OR HAS_FUNCTION_PRIVILEGE('authenticated', 'public.crm_open_deal_links(text,uuid)', 'EXECUTE')
     OR HAS_FUNCTION_PRIVILEGE('authenticated', 'public.crm_linked_to_connection(text,uuid,text,uuid)', 'EXECUTE')
     OR NOT HAS_FUNCTION_PRIVILEGE('service_role', 'public.move_crm_deal_to_pipeline(text,uuid,text,uuid,uuid,uuid,boolean,timestamptz)', 'EXECUTE') THEN
    RAISE EXCEPTION 'rights';
  END IF;
END $$;

ROLLBACK;
