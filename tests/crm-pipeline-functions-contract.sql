\set ON_ERROR_STOP on

-- 464 (CRM DB-7): pipeline functions. Every refusal has a case (plan 10.4 DB-7); the codes are read from DETAIL and
-- the numbers from HINT, as the app reads them (W-4). Run with tests/run-crm-core-contract.sh. Everything rolls back.
BEGIN;

-- The fixture's campaigns has no status; stage's is the campaign_status enum, read as text by 464.
ALTER TABLE public.campaigns ADD COLUMN IF NOT EXISTS status TEXT NOT NULL DEFAULT 'draft';

-- A refusal: runs p_sql, expects SQLSTATE p_state and DETAIL p_detail, returns the HINT (or '').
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

INSERT INTO public.organization (id, name) VALUES ('org_crm_pipe_a', 'Pipe A'), ('org_crm_pipe_b', 'Pipe B');
INSERT INTO public."user" (id) VALUES ('user_pipe_a');
INSERT INTO public.user_organizations (user_id, organization_id) VALUES ('user_pipe_a', 'org_crm_pipe_a');
INSERT INTO public.companies (id, organization_id, name) VALUES
  ('c4640000-0000-4000-8000-000000000001', 'org_crm_pipe_a', 'Pipe One'),
  ('c4640000-0000-4000-8000-000000000002', 'org_crm_pipe_a', 'Pipe Two'),
  ('c4640000-0000-4000-8000-000000000003', 'org_crm_pipe_a', 'Pipe Three'),
  ('c4640000-0000-4000-8000-000000000004', 'org_crm_pipe_a', 'Pipe Four'),
  ('c4640000-0000-4000-8000-000000000005', 'org_crm_pipe_a', 'Pipe Five'),
  ('c4640000-0000-4000-8000-000000000009', 'org_crm_pipe_b', 'Pipe B Co');
INSERT INTO public.offers (id, organization_id, name) VALUES
  ('f4640000-0000-4000-8000-000000000001', 'org_crm_pipe_a', 'Audit'),
  ('f4640000-0000-4000-8000-000000000009', 'org_crm_pipe_b', 'B offer');
INSERT INTO public.organization_files (id, organization_id) VALUES
  ('e4640000-0000-4000-8000-000000000001', 'org_crm_pipe_a'),
  ('e4640000-0000-4000-8000-000000000002', 'org_crm_pipe_a'),
  ('e4640000-0000-4000-8000-000000000009', 'org_crm_pipe_b');

CREATE TEMP TABLE ids (k TEXT PRIMARY KEY, id UUID);

-- 1. create_crm_pipeline: active, not default, stages in order with default probabilities, offers; the default
--    pipeline is made first.
DO $$
DECLARE
  v public.pipelines;
  v_stages TEXT[];
BEGIN
  v := public.create_crm_pipeline('org_crm_pipe_a', 'user_pipe_a', '  Renewals ', 'renewal',
    '[{"name":"Due","meaning":"lead"},{"name":"Quote sent","meaning":"negotiation","probability":65}]',
    ARRAY['f4640000-0000-4000-8000-000000000001']::UUID[], ' Renews yearly audits ');
  IF v.name <> 'Renewals' OR v.kind <> 'renewal' OR v.state <> 'active' OR v.is_default OR v.source <> 'sellton'
     OR v.ai_context <> 'Renews yearly audits' OR v.created_by_user_id <> 'user_pipe_a' OR v.sort_order <> 1 THEN
    RAISE EXCEPTION '1: pipeline row wrong: %', ROW_TO_JSON(v);
  END IF;
  SELECT ARRAY_AGG(name || ':' || meaning || ':' || position || ':' || probability ORDER BY position) INTO v_stages
  FROM public.pipeline_stages WHERE pipeline_id = v.id;
  IF v_stages <> ARRAY['Due:lead:0:10', 'Quote sent:negotiation:1:65'] THEN RAISE EXCEPTION '1: stages %', v_stages; END IF;
  IF (SELECT COUNT(*) FROM public.pipeline_offers WHERE pipeline_id = v.id) <> 1 THEN RAISE EXCEPTION '1: offer'; END IF;
  IF (SELECT COUNT(*) FROM public.pipelines WHERE organization_id = 'org_crm_pipe_a' AND is_default AND name = 'Sales') <> 1 THEN
    RAISE EXCEPTION '1: the default was not made first';
  END IF;
  INSERT INTO ids VALUES ('renewals', v.id), ('sales', public.ensure_crm_default_pipeline('org_crm_pipe_a'));
  v := public.create_crm_pipeline('org_crm_pipe_a', NULL, 'Upsell', NULL, '[{"name":"Open","meaning":"lead"}]');
  IF v.kind <> 'new_business' OR v.created_by_user_id IS NOT NULL THEN RAISE EXCEPTION '1: defaults %', ROW_TO_JSON(v); END IF;
  INSERT INTO ids VALUES ('upsell', v.id);
END $$;

-- 2. create refusals.
DO $$
DECLARE
  v_hint JSONB;
BEGIN
  PERFORM pg_temp.refused($q$SELECT public.create_crm_pipeline('org_nobody', 'u', 'X', 'new_business', '[{"name":"A","meaning":"lead"}]')$q$, 'P0002', 'workspace_not_found');
  PERFORM pg_temp.refused($q$SELECT public.create_crm_pipeline('org_crm_pipe_a', 'u', 'X', 'retail', '[{"name":"A","meaning":"lead"}]')$q$, '22023', 'kind_invalid');
  PERFORM pg_temp.refused($q$SELECT public.create_crm_pipeline('org_crm_pipe_a', 'u', 'X', NULL, '[{"name":"A","meaning":"lead"}]', '{}', REPEAT('x', 4001))$q$, '22023', 'ai_context_too_long');
  PERFORM pg_temp.refused($q$SELECT public.create_crm_pipeline('org_crm_pipe_a', 'u', 'X', NULL, '[{"name":"A","meaning":"lead"}]', ARRAY['f4640000-0000-4000-8000-000000000009']::UUID[])$q$, '22023', 'offer_other_workspace');
  v_hint := pg_temp.refused($q$SELECT public.create_crm_pipeline('org_crm_pipe_a', 'u', 'X', NULL, '[]')$q$, '22023', 'stages_invalid')::JSONB;
  IF v_hint->>'field' <> 'count' THEN RAISE EXCEPTION '2: count hint %', v_hint; END IF;
  v_hint := pg_temp.refused($q$SELECT public.create_crm_pipeline('org_crm_pipe_a', 'u', 'X', NULL, (SELECT JSONB_AGG(JSONB_BUILD_OBJECT('name', 'S' || g, 'meaning', 'lead')) FROM GENERATE_SERIES(1, 31) g))$q$, '22023', 'stages_invalid')::JSONB;
  IF v_hint->>'field' <> 'count' THEN RAISE EXCEPTION '2: 31 stages hint %', v_hint; END IF;
  v_hint := pg_temp.refused($q$SELECT public.create_crm_pipeline('org_crm_pipe_a', 'u', 'X', NULL, '[{"name":"A","meaning":"lead"},{"name":" ","meaning":"lead"}]')$q$, '22023', 'stages_invalid')::JSONB;
  IF v_hint->>'field' <> 'name' OR (v_hint->>'index')::INT <> 1 THEN RAISE EXCEPTION '2: name hint %', v_hint; END IF;
  v_hint := pg_temp.refused($q$SELECT public.create_crm_pipeline('org_crm_pipe_a', 'u', 'X', NULL, '[{"name":"A","meaning":"won"}]')$q$, '22023', 'stages_invalid')::JSONB;
  IF v_hint->>'field' <> 'meaning' THEN RAISE EXCEPTION '2: meaning hint %', v_hint; END IF;
  v_hint := pg_temp.refused($q$SELECT public.create_crm_pipeline('org_crm_pipe_a', 'u', 'X', NULL, '[{"name":"A","meaning":"lead","probability":101}]')$q$, '22023', 'stages_invalid')::JSONB;
  IF v_hint->>'field' <> 'probability' THEN RAISE EXCEPTION '2: probability hint %', v_hint; END IF;
  PERFORM pg_temp.refused($q$SELECT public.create_crm_pipeline('org_crm_pipe_a', 'u', 'X', NULL, '[{"name":"A","meaning":"lead","probability":12.5}]')$q$, '22023', 'stages_invalid');
  -- A second pipeline of the same name (any case): 459's unique index, read by the app from its own words.
  PERFORM pg_temp.refused($q$SELECT public.create_crm_pipeline('org_crm_pipe_a', 'u', 'renewals', NULL, '[{"name":"A","meaning":"lead"}]')$q$, '23505', 'Key (organization_id, lower(name))=(org_crm_pipe_a, renewals) already exists.');
  -- The same name in another workspace is fine.
  PERFORM public.create_crm_pipeline('org_crm_pipe_b', NULL, 'Renewals', 'renewal', '[{"name":"A","meaning":"lead"}]');
END $$;

-- 3. update_crm_pipeline: fields, offers and materials replaced; refusals.
DO $$
DECLARE
  v public.pipelines;
  v_id UUID := (SELECT id FROM ids WHERE k = 'renewals');
  v_hint JSONB;
  v_files UUID[];
BEGIN
  v := public.update_crm_pipeline('org_crm_pipe_a', v_id, 'user_pipe_a', JSONB_BUILD_OBJECT(
    'name', 'Renewals EU', 'kind', 'upsell', 'ai_context', NULL, 'followups_enabled', FALSE, 'sort_order', 7,
    'offers', '[]'::JSONB,
    'materials', '["e4640000-0000-4000-8000-000000000002","e4640000-0000-4000-8000-000000000001","e4640000-0000-4000-8000-000000000002"]'::JSONB));
  IF v.name <> 'Renewals EU' OR v.kind <> 'upsell' OR v.ai_context IS NOT NULL OR v.followups_enabled OR v.sort_order <> 7 THEN
    RAISE EXCEPTION '3: row %', ROW_TO_JSON(v);
  END IF;
  IF EXISTS (SELECT 1 FROM public.pipeline_offers WHERE pipeline_id = v_id) THEN RAISE EXCEPTION '3: offers not cleared'; END IF;
  SELECT ARRAY_AGG(organization_file_id ORDER BY position) INTO v_files FROM public.pipeline_materials WHERE pipeline_id = v_id;
  IF v_files <> ARRAY['e4640000-0000-4000-8000-000000000002', 'e4640000-0000-4000-8000-000000000001']::UUID[] THEN
    RAISE EXCEPTION '3: materials %', v_files;
  END IF;
  v := public.update_crm_pipeline('org_crm_pipe_a', v_id, 'user_pipe_a', '{}');
  IF v.name <> 'Renewals EU' THEN RAISE EXCEPTION '3: empty change changed the row'; END IF;

  PERFORM pg_temp.refused(FORMAT($q$SELECT public.update_crm_pipeline('org_crm_pipe_a', %L, 'u', '[]')$q$, v_id), '22023', 'changes_invalid');
  v_hint := pg_temp.refused(FORMAT($q$SELECT public.update_crm_pipeline('org_crm_pipe_a', %L, 'u', '{"state":"archived","name":"x"}')$q$, v_id), '22023', 'changes_unsupported')::JSONB;
  IF v_hint->'fields' <> '["state"]'::JSONB THEN RAISE EXCEPTION '3: unsupported hint %', v_hint; END IF;
  PERFORM pg_temp.refused(FORMAT($q$SELECT public.update_crm_pipeline('org_crm_pipe_b', %L, 'u', '{"name":"x"}')$q$, v_id), 'P0002', 'pipeline_not_found');
  PERFORM pg_temp.refused(FORMAT($q$SELECT public.update_crm_pipeline('org_crm_pipe_a', %L, 'u', '{"name":7}')$q$, v_id), '22023', 'name_invalid');
  PERFORM pg_temp.refused(FORMAT($q$SELECT public.update_crm_pipeline('org_crm_pipe_a', %L, 'u', '{"kind":"x"}')$q$, v_id), '22023', 'kind_invalid');
  PERFORM pg_temp.refused(FORMAT($q$SELECT public.update_crm_pipeline('org_crm_pipe_a', %L, 'u', '{"ai_context":5}')$q$, v_id), '22023', 'ai_context_invalid');
  PERFORM pg_temp.refused(FORMAT($q$SELECT public.update_crm_pipeline('org_crm_pipe_a', %L, 'u', JSONB_BUILD_OBJECT('ai_context', REPEAT('x', 4001)))$q$, v_id), '22023', 'ai_context_too_long');
  PERFORM pg_temp.refused(FORMAT($q$SELECT public.update_crm_pipeline('org_crm_pipe_a', %L, 'u', '{"followups_enabled":"yes"}')$q$, v_id), '22023', 'followups_enabled_invalid');
  PERFORM pg_temp.refused(FORMAT($q$SELECT public.update_crm_pipeline('org_crm_pipe_a', %L, 'u', '{"sort_order":-1}')$q$, v_id), '22023', 'sort_order_invalid');
  PERFORM pg_temp.refused(FORMAT($q$SELECT public.update_crm_pipeline('org_crm_pipe_a', %L, 'u', '{"offers":"x"}')$q$, v_id), '22023', 'offers_invalid');
  PERFORM pg_temp.refused(FORMAT($q$SELECT public.update_crm_pipeline('org_crm_pipe_a', %L, 'u', '{"offers":["nope"]}')$q$, v_id), '22023', 'offers_invalid');
  PERFORM pg_temp.refused(FORMAT($q$SELECT public.update_crm_pipeline('org_crm_pipe_a', %L, 'u', '{"offers":["f4640000-0000-4000-8000-000000000009"]}')$q$, v_id), '22023', 'offer_other_workspace');
  PERFORM pg_temp.refused(FORMAT($q$SELECT public.update_crm_pipeline('org_crm_pipe_a', %L, 'u', '{"materials":["nope"]}')$q$, v_id), '22023', 'materials_invalid');
  PERFORM pg_temp.refused(FORMAT($q$SELECT public.update_crm_pipeline('org_crm_pipe_a', %L, 'u', '{"materials":["e4640000-0000-4000-8000-000000000009"]}')$q$, v_id), '22023', 'material_other_workspace');
  -- A name that another pipeline holds: the unique index.
  PERFORM pg_temp.refused(FORMAT($q$SELECT public.update_crm_pipeline('org_crm_pipe_a', %L, 'u', '{"name":"SALES"}')$q$, v_id), '23505', 'Key (organization_id, lower(name))=(org_crm_pipe_a, sales) already exists.');
END $$;

-- 4. set_crm_pipeline_stages: reorder, rename, add, delete; a new meaning carries its open deals; refusals.
DO $$
DECLARE
  v_id UUID := (SELECT id FROM ids WHERE k = 'renewals');
  v_due UUID;
  v_quote UUID;
  v_deal UUID;
  v_closed UUID;
  v_out JSONB;
  v_hint JSONB;
BEGIN
  SELECT id INTO v_due FROM public.pipeline_stages WHERE pipeline_id = v_id AND name = 'Due';
  SELECT id INTO v_quote FROM public.pipeline_stages WHERE pipeline_id = v_id AND name = 'Quote sent';
  INSERT INTO public.deals (organization_id, company_id, name, stage, pipeline_id)
  VALUES ('org_crm_pipe_a', 'c4640000-0000-4000-8000-000000000001', 'Open in Due', 'LEAD', v_id) RETURNING id INTO v_deal;
  INSERT INTO public.deals (organization_id, company_id, name, stage, pipeline_id, pipeline_stage_id)
  VALUES ('org_crm_pipe_a', 'c4640000-0000-4000-8000-000000000002', 'Was in Quote', 'NEGOTIATION', v_id, v_quote) RETURNING id INTO v_closed;
  UPDATE public.deals SET stage = 'LOST' WHERE id = v_closed;
  IF (SELECT pipeline_stage_id FROM public.deals WHERE id = v_deal) <> v_due THEN RAISE EXCEPTION '4: setup'; END IF;

  -- Quote first, Due renamed and now meaning meeting_booked, a new stage added.
  v_out := public.set_crm_pipeline_stages('org_crm_pipe_a', v_id, 'user_pipe_a', JSONB_BUILD_ARRAY(
    JSONB_BUILD_OBJECT('id', v_quote, 'name', 'Quote sent', 'meaning', 'negotiation', 'probability', 65),
    JSONB_BUILD_OBJECT('id', v_due, 'name', 'Call booked', 'meaning', 'meeting_booked'),
    JSONB_BUILD_OBJECT('name', 'Signed', 'meaning', 'agreement')));
  IF JSONB_ARRAY_LENGTH(v_out) <> 3 OR v_out->0->>'id' <> v_quote::TEXT OR v_out->1->>'name' <> 'Call booked'
     OR (v_out->1->>'probability')::INT <> 30 OR v_out->2->>'meaning' <> 'agreement' OR (v_out->2->>'position')::INT <> 2 THEN
    RAISE EXCEPTION '4: stages %', v_out;
  END IF;
  IF (SELECT stage FROM public.deals WHERE id = v_deal) <> 'MEETING_BOOKED'
     OR (SELECT pipeline_stage_id FROM public.deals WHERE id = v_deal) <> v_due THEN
    RAISE EXCEPTION '4: the open deal did not follow its stage''s new meaning';
  END IF;
  IF NOT EXISTS (
    SELECT 1 FROM public.deal_activities WHERE deal_id = v_deal AND activity_type = 'stage_change'
      AND actor = 'user' AND actor_user_id = 'user_pipe_a' AND metadata->>'to' = 'MEETING_BOOKED'
  ) THEN
    RAISE EXCEPTION '4: no timeline row for the stage change';
  END IF;
  IF (SELECT stage FROM public.deals WHERE id = v_closed) <> 'LOST' THEN RAISE EXCEPTION '4: closed deal touched'; END IF;

  -- Removing Quote sent, which holds the closed deal: refused with the count and the stage.
  v_hint := pg_temp.refused(FORMAT($q$SELECT public.set_crm_pipeline_stages('org_crm_pipe_a', %L, 'u', JSONB_BUILD_ARRAY(JSONB_BUILD_OBJECT('id', %L::UUID, 'name', 'Call booked', 'meaning', 'meeting_booked'))) $q$, v_id, v_due), '23514', 'stage_has_deals')::JSONB;
  IF (v_hint->>'count')::INT <> 1 OR v_hint->>'stage_id' <> v_quote::TEXT THEN RAISE EXCEPTION '4: has deals hint %', v_hint; END IF;

  -- Removing the empty stage Signed works.
  v_out := public.set_crm_pipeline_stages('org_crm_pipe_a', v_id, 'user_pipe_a', JSONB_BUILD_ARRAY(
    JSONB_BUILD_OBJECT('id', v_due, 'name', 'Call booked', 'meaning', 'meeting_booked'),
    JSONB_BUILD_OBJECT('id', v_quote, 'name', 'Quote sent', 'meaning', 'negotiation', 'probability', 65)));
  IF JSONB_ARRAY_LENGTH(v_out) <> 2 OR v_out->0->>'id' <> v_due::TEXT THEN RAISE EXCEPTION '4: delete %', v_out; END IF;

  v_hint := pg_temp.refused(FORMAT($q$SELECT public.set_crm_pipeline_stages('org_crm_pipe_a', %L, 'u', JSONB_BUILD_ARRAY(JSONB_BUILD_OBJECT('id', (SELECT id FROM public.pipeline_stages WHERE organization_id = 'org_crm_pipe_a' AND pipeline_id = (SELECT id FROM ids WHERE k = 'sales') LIMIT 1), 'name', 'X', 'meaning', 'lead'))) $q$, v_id), '22023', 'stage_other_pipeline')::JSONB;
  IF (v_hint->>'index')::INT <> 0 OR v_hint->>'stage_id' IS NULL THEN RAISE EXCEPTION '4: other pipeline hint %', v_hint; END IF;
  PERFORM pg_temp.refused(FORMAT($q$SELECT public.set_crm_pipeline_stages('org_crm_pipe_a', %L, 'u', JSONB_BUILD_ARRAY(JSONB_BUILD_OBJECT('id', %L::UUID, 'name', 'A', 'meaning', 'lead'), JSONB_BUILD_OBJECT('id', %L::UUID, 'name', 'B', 'meaning', 'lead'))) $q$, v_id, v_due, v_due), '22023', 'stages_invalid');
  PERFORM pg_temp.refused(FORMAT($q$SELECT public.set_crm_pipeline_stages('org_crm_pipe_a', %L, 'u', '[{"id":"x","name":"A","meaning":"lead"}]')$q$, v_id), '22023', 'stages_invalid');
  PERFORM pg_temp.refused(FORMAT($q$SELECT public.set_crm_pipeline_stages('org_crm_pipe_b', %L, 'u', '[{"name":"A","meaning":"lead"}]')$q$, v_id), 'P0002', 'pipeline_not_found');
END $$;

-- 5. set_crm_default_pipeline: an active pipeline becomes the only default; a closed one is refused.
DO $$
DECLARE
  v public.pipelines;
BEGIN
  v := public.set_crm_default_pipeline('org_crm_pipe_a', (SELECT id FROM ids WHERE k = 'upsell'), 'user_pipe_a');
  IF NOT v.is_default OR (SELECT COUNT(*) FROM public.pipelines WHERE organization_id = 'org_crm_pipe_a' AND is_default) <> 1 THEN
    RAISE EXCEPTION '5: default not moved';
  END IF;
  v := public.set_crm_default_pipeline('org_crm_pipe_a', (SELECT id FROM ids WHERE k = 'upsell'), 'user_pipe_a');
  IF NOT v.is_default THEN RAISE EXCEPTION '5: second call'; END IF;
  v := public.set_crm_default_pipeline('org_crm_pipe_a', (SELECT id FROM ids WHERE k = 'sales'), 'user_pipe_a');
  IF NOT v.is_default THEN RAISE EXCEPTION '5: back to Sales'; END IF;
  PERFORM pg_temp.refused(FORMAT($q$SELECT public.set_crm_default_pipeline('org_crm_pipe_b', %L, 'u')$q$, (SELECT id FROM ids WHERE k = 'upsell')), 'P0002', 'pipeline_not_found');
END $$;

-- 6. set_crm_pipeline_state: closing (C36, C40) and its refusals; a closed pipeline takes no new deal or play.
DO $$
DECLARE
  v_sales UUID := (SELECT id FROM ids WHERE k = 'sales');
  v_ren UUID := (SELECT id FROM ids WHERE k = 'renewals');
  v_up UUID := (SELECT id FROM ids WHERE k = 'upsell');
  v_play UUID;
  v_done UUID;
  v_out JSONB;
  v_hint JSONB;
  v_b UUID;
BEGIN
  PERFORM pg_temp.refused(FORMAT($q$SELECT public.set_crm_pipeline_state('org_crm_pipe_a', %L, 'u', 'gone')$q$, v_ren), '22023', 'state_invalid');
  PERFORM pg_temp.refused(FORMAT($q$SELECT public.set_crm_pipeline_state('org_crm_pipe_a', %L, 'u', 'archived', NULL, 'keep')$q$, v_ren), '22023', 'open_deals_choice_invalid');
  PERFORM pg_temp.refused(FORMAT($q$SELECT public.set_crm_pipeline_state('org_crm_pipe_b', %L, 'u', 'closed_to_new')$q$, v_ren), 'P0002', 'pipeline_not_found');
  v_hint := pg_temp.refused(FORMAT($q$SELECT public.set_crm_pipeline_state('org_crm_pipe_a', %L, 'u', 'archived')$q$, v_ren), '23514', 'state_move_not_allowed')::JSONB;
  IF v_hint->>'from' <> 'active' OR v_hint->>'to' <> 'archived' THEN RAISE EXCEPTION '6: move hint %', v_hint; END IF;
  PERFORM pg_temp.refused(FORMAT($q$SELECT public.set_crm_pipeline_state('org_crm_pipe_a', %L, 'u', 'closed_to_new')$q$, v_sales), '23514', 'default_pipeline');

  -- Plays: two live ones and a finished one point to Renewals.
  INSERT INTO public.campaigns (organization_id, name, status, deal_pipeline_id) VALUES ('org_crm_pipe_a', 'Live play', 'active', v_ren)
  RETURNING id INTO v_play;
  INSERT INTO public.campaigns (organization_id, name, status, deal_pipeline_id) VALUES ('org_crm_pipe_a', 'Paused play', 'paused', v_ren);
  INSERT INTO public.campaigns (organization_id, name, status, deal_pipeline_id) VALUES ('org_crm_pipe_a', 'Old play', 'completed', v_ren)
  RETURNING id INTO v_done;
  v_hint := pg_temp.refused(FORMAT($q$SELECT public.set_crm_pipeline_state('org_crm_pipe_a', %L, 'u', 'closed_to_new')$q$, v_ren), '23514', 'plays_point_here')::JSONB;
  IF (v_hint->>'count')::INT <> 2 OR JSONB_ARRAY_LENGTH(v_hint->'play_ids') <> 2 OR v_hint->'play_ids' @> TO_JSONB(v_done::TEXT) THEN
    RAISE EXCEPTION '6: plays hint %', v_hint;
  END IF;
  v_hint := pg_temp.refused(FORMAT($q$SELECT public.set_crm_pipeline_state('org_crm_pipe_a', %L, 'u', 'closed_to_new', %L)$q$, v_ren, v_ren), '23514', 'move_target_not_active')::JSONB;
  IF v_hint->>'pipeline_id' <> v_ren::TEXT THEN RAISE EXCEPTION '6: target hint %', v_hint; END IF;
  SELECT id INTO v_b FROM public.pipelines WHERE organization_id = 'org_crm_pipe_b' LIMIT 1;
  PERFORM pg_temp.refused(FORMAT($q$SELECT public.set_crm_pipeline_state('org_crm_pipe_a', %L, 'u', 'closed_to_new', %L)$q$, v_ren, v_b), '23514', 'move_target_not_active');

  v_out := public.set_crm_pipeline_state('org_crm_pipe_a', v_ren, 'user_pipe_a', 'closed_to_new', v_up);
  IF v_out->>'state' <> 'closed_to_new' OR (v_out->>'plays_moved')::INT <> 2 THEN RAISE EXCEPTION '6: close %', v_out; END IF;
  IF (SELECT COUNT(*) FROM public.campaigns WHERE deal_pipeline_id = v_up) <> 2
     OR (SELECT deal_pipeline_id FROM public.campaigns WHERE id = v_done) <> v_ren THEN
    RAISE EXCEPTION '6: plays not moved, or the finished play moved';
  END IF;
  IF (SELECT closed_to_new_at IS NULL FROM public.pipelines WHERE id = v_ren) THEN RAISE EXCEPTION '6: closed_to_new_at'; END IF;
  v_out := public.set_crm_pipeline_state('org_crm_pipe_a', v_ren, 'user_pipe_a', 'closed_to_new');
  IF (v_out->>'previous_state') <> 'closed_to_new' THEN RAISE EXCEPTION '6: same state is a no-op %', v_out; END IF;

  -- No new deal and no play enters it; its open deal carries on; an imported deal is let in.
  PERFORM pg_temp.refused(FORMAT($q$INSERT INTO public.deals (organization_id, company_id, name, stage, pipeline_id) VALUES ('org_crm_pipe_a', 'c4640000-0000-4000-8000-000000000003', 'New', 'LEAD', %L)$q$, v_ren), '23514', 'pipeline_not_active');
  INSERT INTO public.deals (organization_id, company_id, name, stage, pipeline_id) VALUES ('org_crm_pipe_a', 'c4640000-0000-4000-8000-000000000005', 'Moving in', 'LEAD', v_sales);
  PERFORM pg_temp.refused(FORMAT($q$UPDATE public.deals SET pipeline_id = %L, pipeline_stage_id = NULL WHERE name = 'Moving in'$q$, v_ren), '23514', 'pipeline_not_active');
  UPDATE public.deals SET stage = 'PRESENTATION' WHERE name = 'Open in Due' AND organization_id = 'org_crm_pipe_a';
  IF (SELECT stage FROM public.deals WHERE name = 'Open in Due') <> 'MEETING_BOOKED' THEN
    -- The pipeline lacks presentation, so the deal sits at its nearest earlier stage (460); it moved, no refusal.
    RAISE EXCEPTION '6: open deal did not carry on';
  END IF;
  INSERT INTO public.deals (organization_id, company_id, name, stage, pipeline_id, source_kind)
  VALUES ('org_crm_pipe_a', 'c4640000-0000-4000-8000-000000000004', 'Imported', 'LEAD', v_ren, 'import');
  PERFORM pg_temp.refused(FORMAT($q$INSERT INTO public.campaigns (organization_id, name, deal_pipeline_id) VALUES ('org_crm_pipe_a', 'New play', %L)$q$, v_ren), '23514', 'pipeline_not_active');
  PERFORM pg_temp.refused(FORMAT($q$UPDATE public.campaigns SET deal_pipeline_id = %L WHERE id = %L$q$, v_ren, v_play), '23514', 'pipeline_not_active');
  PERFORM pg_temp.refused(FORMAT($q$UPDATE public.campaigns SET deal_pipeline_id = %L WHERE id = %L$q$, v_b, v_play), '23514', 'pipeline_other_workspace');
  -- The finished play keeps pointing at it; a write of another column passes.
  UPDATE public.campaigns SET name = 'Old play renamed' WHERE id = v_done;
  PERFORM pg_temp.refused(FORMAT($q$SELECT public.set_crm_default_pipeline('org_crm_pipe_a', %L, 'u')$q$, v_ren), '23514', 'pipeline_not_active');
  PERFORM pg_temp.refused(FORMAT($q$SELECT public.set_crm_pipeline_state('org_crm_pipe_a', %L, 'u', 'archived', NULL, 'close_lost')$q$, v_up), '23514', 'state_move_not_allowed');

  -- Open again, then the last active pipeline (C40).
  v_out := public.set_crm_pipeline_state('org_crm_pipe_a', v_ren, 'user_pipe_a', 'active');
  IF v_out->>'state' <> 'active' OR (SELECT closed_to_new_at FROM public.pipelines WHERE id = v_ren) IS NOT NULL THEN
    RAISE EXCEPTION '6: open again %', v_out;
  END IF;
  UPDATE public.campaigns SET deal_pipeline_id = NULL WHERE organization_id = 'org_crm_pipe_a' AND deal_pipeline_id = v_up;
  PERFORM public.set_crm_pipeline_state('org_crm_pipe_a', v_up, 'user_pipe_a', 'closed_to_new');
  PERFORM public.set_crm_default_pipeline('org_crm_pipe_a', v_ren, 'user_pipe_a');
  PERFORM public.set_crm_pipeline_state('org_crm_pipe_a', v_sales, 'user_pipe_a', 'closed_to_new');
  PERFORM pg_temp.refused(FORMAT($q$SELECT public.set_crm_pipeline_state('org_crm_pipe_a', %L, 'u', 'closed_to_new')$q$, v_ren), '23514', 'default_pipeline');
  UPDATE public.pipelines SET is_default = FALSE WHERE id = v_ren;  -- only to reach the last-active check
  PERFORM pg_temp.refused(FORMAT($q$SELECT public.set_crm_pipeline_state('org_crm_pipe_a', %L, 'u', 'closed_to_new')$q$, v_ren), '23514', 'last_active_pipeline');
  UPDATE public.pipelines SET is_default = TRUE WHERE id = v_ren;
  PERFORM public.set_crm_pipeline_state('org_crm_pipe_a', v_sales, 'user_pipe_a', 'active');
  PERFORM public.set_crm_pipeline_state('org_crm_pipe_a', v_up, 'user_pipe_a', 'active');
  PERFORM public.set_crm_default_pipeline('org_crm_pipe_a', v_sales, 'user_pipe_a');
END $$;

-- 7. Archiving (C37): open deals refused with their count, then moved by meaning with a timeline row each, or closed
--    as Lost "pipeline_archived"; a move into a pipeline where the company already has an open deal is refused;
--    restore. The move check is reached because 462 (DB-6) dropped the one-open-deal-per-company index.
DO $$
DECLARE
  v_sales UUID := (SELECT id FROM ids WHERE k = 'sales');
  v_ren UUID := (SELECT id FROM ids WHERE k = 'renewals');
  v_up UUID := (SELECT id FROM ids WHERE k = 'upsell');
  v_open UUID := (SELECT id FROM public.deals WHERE name = 'Open in Due');
  v_conflict UUID;
  v_out JSONB;
  v_hint JSONB;
  v_n INT;
BEGIN
  PERFORM public.set_crm_pipeline_state('org_crm_pipe_a', v_ren, 'user_pipe_a', 'closed_to_new');
  SELECT COUNT(*) INTO v_n FROM public.deals WHERE pipeline_id = v_ren AND closed_at IS NULL;
  v_hint := pg_temp.refused(FORMAT($q$SELECT public.set_crm_pipeline_state('org_crm_pipe_a', %L, 'u', 'archived')$q$, v_ren), '23514', 'open_deals')::JSONB;
  IF (v_hint->>'count')::INT <> v_n OR v_n <> 2 THEN RAISE EXCEPTION '7: open deals hint % (open %)', v_hint, v_n; END IF;
  PERFORM pg_temp.refused(FORMAT($q$SELECT public.set_crm_pipeline_state('org_crm_pipe_a', %L, 'u', 'archived', NULL, 'move')$q$, v_ren), '23514', 'move_target_not_active');
  PERFORM pg_temp.refused(FORMAT($q$SELECT public.set_crm_pipeline_state('org_crm_pipe_a', %L, 'u', 'archived', NULL, 'move', %L)$q$, v_ren, v_ren), '23514', 'move_target_not_active');

  -- Pipe One already has an open deal in Sales: the move is refused and names the deal.
  INSERT INTO public.deals (organization_id, company_id, name, stage, pipeline_id)
  VALUES ('org_crm_pipe_a', 'c4640000-0000-4000-8000-000000000001', 'Pipe One in Sales', 'LEAD', v_sales) RETURNING id INTO v_conflict;
  v_hint := pg_temp.refused(FORMAT($q$SELECT public.set_crm_pipeline_state('org_crm_pipe_a', %L, 'u', 'archived', NULL, 'move', %L)$q$, v_ren, v_sales), '23514', 'move_conflicts')::JSONB;
  IF (v_hint->>'count')::INT <> 1 OR v_hint->'deal_ids'->>0 <> v_open::TEXT THEN RAISE EXCEPTION '7: conflict hint %', v_hint; END IF;
  DELETE FROM public.deals WHERE id = v_conflict;

  -- Move to Sales: Open in Due (meeting_booked) to Sales' Meeting booked; Imported (lead) to Lead.
  v_out := public.set_crm_pipeline_state('org_crm_pipe_a', v_ren, 'user_pipe_a', 'archived', NULL, 'move', v_sales);
  IF v_out->>'state' <> 'archived' OR (v_out->>'deals_moved')::INT <> 2 OR (v_out->>'deals_closed')::INT <> 0 THEN
    RAISE EXCEPTION '7: archive move %', v_out;
  END IF;
  IF (SELECT d.pipeline_id <> v_sales OR d.stage <> 'MEETING_BOOKED' OR s.name <> 'Meeting booked' OR s.pipeline_id <> v_sales
      FROM public.deals d JOIN public.pipeline_stages s ON s.id = d.pipeline_stage_id WHERE d.id = v_open) THEN
    RAISE EXCEPTION '7: deal not moved by meaning';
  END IF;
  IF (SELECT COUNT(*) FROM public.deal_activities WHERE activity_type = 'pipeline_move' AND organization_id = 'org_crm_pipe_a'
        AND metadata->>'from_pipeline_id' = v_ren::TEXT AND metadata->>'to_pipeline_id' = v_sales::TEXT
        AND actor = 'user' AND actor_user_id = 'user_pipe_a') <> 2 THEN
    RAISE EXCEPTION '7: pipeline_move rows';
  END IF;
  IF (SELECT archived_at IS NULL FROM public.pipelines WHERE id = v_ren) THEN RAISE EXCEPTION '7: archived_at'; END IF;
  IF (SELECT stage FROM public.deals WHERE name = 'Was in Quote') <> 'LOST'
     OR (SELECT pipeline_id FROM public.deals WHERE name = 'Was in Quote') <> v_ren THEN
    RAISE EXCEPTION '7: the closed deal must stay in the archived pipeline';
  END IF;

  -- Archived is read only; restore goes to closed_to_new, never straight to active.
  PERFORM pg_temp.refused(FORMAT($q$SELECT public.update_crm_pipeline('org_crm_pipe_a', %L, 'u', '{"name":"x"}')$q$, v_ren), '23514', 'pipeline_archived');
  PERFORM pg_temp.refused(FORMAT($q$SELECT public.set_crm_pipeline_stages('org_crm_pipe_a', %L, 'u', '[{"name":"A","meaning":"lead"}]')$q$, v_ren), '23514', 'pipeline_archived');
  PERFORM pg_temp.refused(FORMAT($q$SELECT public.set_crm_pipeline_state('org_crm_pipe_a', %L, 'u', 'active')$q$, v_ren), '23514', 'state_move_not_allowed');
  v_out := public.set_crm_pipeline_state('org_crm_pipe_a', v_ren, 'user_pipe_a', 'closed_to_new');
  IF v_out->>'state' <> 'closed_to_new' OR (SELECT archived_at FROM public.pipelines WHERE id = v_ren) IS NOT NULL THEN
    RAISE EXCEPTION '7: restore %', v_out;
  END IF;

  -- Close as Lost: Upsell gets an open deal, is closed, then archived with close_lost.
  INSERT INTO public.deals (organization_id, company_id, name, stage, pipeline_id)
  VALUES ('org_crm_pipe_a', 'c4640000-0000-4000-8000-000000000003', 'Upsell open', 'LEAD', v_up);
  PERFORM public.set_crm_pipeline_state('org_crm_pipe_a', v_up, 'user_pipe_a', 'closed_to_new');
  v_out := public.set_crm_pipeline_state('org_crm_pipe_a', v_up, 'user_pipe_a', 'archived', NULL, 'close_lost');
  IF (v_out->>'deals_closed')::INT <> 1 THEN RAISE EXCEPTION '7: close_lost %', v_out; END IF;
  IF (SELECT d.stage <> 'LOST' OR d.closed_by <> 'pipeline_archive' OR d.close_reason_code <> 'pipeline_archived'
        OR d.close_reason_id <> r.id OR d.closed_at IS NULL OR d.pipeline_id <> v_up
      FROM public.deals d JOIN public.close_reasons r ON r.organization_id = d.organization_id AND r.code = 'pipeline_archived' AND r.outcome = 'lost'
      WHERE d.name = 'Upsell open') THEN
    RAISE EXCEPTION '7: lost close fields';
  END IF;
  IF NOT EXISTS (
    SELECT 1 FROM public.deal_activities a JOIN public.deals d ON d.id = a.deal_id
    WHERE d.name = 'Upsell open' AND a.activity_type = 'stage_change' AND a.metadata->>'to' = 'LOST' AND a.actor_user_id = 'user_pipe_a'
  ) THEN
    RAISE EXCEPTION '7: no timeline row for the close';
  END IF;
END $$;

-- 8. Another workspace sees nothing of A's pipelines; grants.
DO $$
DECLARE
  v_fn TEXT;
BEGIN
  IF public.crm_pipeline_stages_json('org_crm_pipe_b', (SELECT id FROM ids WHERE k = 'sales')) <> '[]'::JSONB THEN
    RAISE EXCEPTION '8: stages of another workspace';
  END IF;
  FOREACH v_fn IN ARRAY ARRAY[
    'public.create_crm_pipeline(text, text, text, text, jsonb, uuid[], text)',
    'public.update_crm_pipeline(text, uuid, text, jsonb)',
    'public.set_crm_pipeline_stages(text, uuid, text, jsonb)',
    'public.set_crm_default_pipeline(text, uuid, text)',
    'public.set_crm_pipeline_state(text, uuid, text, text, uuid, text, uuid)',
    'public.crm_pipeline_stages_json(text, uuid)'
  ] LOOP
    IF HAS_FUNCTION_PRIVILEGE('anon', v_fn, 'EXECUTE') OR HAS_FUNCTION_PRIVILEGE('authenticated', v_fn, 'EXECUTE')
       OR NOT HAS_FUNCTION_PRIVILEGE('service_role', v_fn, 'EXECUTE') THEN
      RAISE EXCEPTION '8: grants of %', v_fn;
    END IF;
  END LOOP;
END $$;

ROLLBACK;
