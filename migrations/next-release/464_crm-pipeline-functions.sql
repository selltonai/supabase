-- ============================================================
-- Migration: 464_crm-pipeline-functions
-- Date:      2026-12-01
-- Purpose:   CRM build DB-7 (A to Z plan 10.4; PLAN_SELLTON_CRM_CORE_2026_11_30 4.8; C36, C37, C40; contract 2.2,
--            5.7). The writes behind Settings > Pipelines (LANE W, W-4):
--              1. create_crm_pipeline, update_crm_pipeline, set_crm_pipeline_stages, set_crm_default_pipeline.
--              2. set_crm_pipeline_state: active, closed to new deals, archived (C36, C37, C40). Refusals are 23514 with
--                 the code in DETAIL and the numbers in HINT JSON: default_pipeline, last_active_pipeline,
--                 plays_point_here {play_ids, count}, open_deals {count}, state_move_not_allowed {from, to},
--                 move_target_not_active {pipeline_id}, move_conflicts {deal_ids, count}. Archiving moves the open
--                 deals by stage meaning (a missing meaning to the nearest earlier stage, 459) with one
--                 'pipeline_move' timeline row each, or closes them as Lost "pipeline_archived" (closed_by
--                 pipeline_archive), chosen once for all.
--              3. A removed stage that holds deals is refused: 23514 DETAIL stage_has_deals HINT {count, stage_id}.
--                 A stage whose meaning changes carries its open deals' deals.stage with it (house rule 9).
--              4. No new deal enters a pipeline that is not active (C36): trigger trg_crm_deal_pipeline_open refuses
--                 an open deal inserted into, or moved into, a closed or archived pipeline (23514 DETAIL
--                 pipeline_not_active); an imported or synced deal (source_kind import or crm_sync) is let in.
--                 Trigger trg_crm_campaign_deal_pipeline refuses pointing a play at another workspace's pipeline
--                 (pipeline_other_workspace) or at one that is not active (pipeline_not_active).
--              5. Activity type 'pipeline_move'.
--            A duplicate pipeline name is refused by 459's unique index idx_pipelines_org_name (23505), which the app
--            reads as it is (W-4 pipelineRefusal); no own code for it.
-- Projects:  selltonai-database/supabase (owner); selltonai (W-4, /api/pipelines/*, PR #1048) calls these functions.
-- Contract:  Additive: six new functions, two new triggers, one activity type. No existing function body changes.
--            The account care stop of an archived upsell or renewal pipeline (4.8) comes with its tasks in DB-12.
-- Depends:   349 (deals, deal_activities), 452 (activity type list), 456 (close_reasons, close columns),
--            457 (activity check v6), 459 (pipelines, pipeline_stages, pipeline_offers, pipeline_materials,
--            campaigns.deal_pipeline_id), 460 (deals.pipeline_id, pipeline_stage_id, set_crm_deal_pipeline_fields),
--            461 (pipeline_id filled).
-- Rollback:  rollback/464_crm-pipeline-functions.rollback.sql
-- ============================================================

SET LOCAL lock_timeout = '10s';

-- 5. Activity type 'pipeline_move' (457's list plus one) ---------------------------------------------------------
ALTER TABLE public.deal_activities
  DROP CONSTRAINT IF EXISTS deal_activities_type_check_v7_next;

ALTER TABLE public.deal_activities
  ADD CONSTRAINT deal_activities_type_check_v7_next CHECK (
    activity_type IN (
      'deal_created', 'stage_change', 'amount_change', 'owner_change',
      'nurture_change', 'snooze_change', 'note', 'email_in', 'email_out',
      'linkedin_in', 'linkedin_out', 'task_created', 'task_completed',
      'sequence_stopped', 'linkedin_connected', 'decision', 'signal',
      'aged_close', 'call_connected', 'reply_no', 'pipeline_move'
    )
  ) NOT VALID;

ALTER TABLE public.deal_activities
  VALIDATE CONSTRAINT deal_activities_type_check_v7_next;

ALTER TABLE public.deal_activities
  DROP CONSTRAINT IF EXISTS deal_activities_type_check;

ALTER TABLE public.deal_activities
  RENAME CONSTRAINT deal_activities_type_check_v7_next TO deal_activities_type_check;

-- Helpers -------------------------------------------------------------------------------------------------------

-- The stage list of create and set: 1 to 30 objects {id?, name, meaning, probability?}. Refused with 22023 DETAIL
-- stages_invalid and HINT {index, field} (index from 0; field count, name, meaning, probability or id).
CREATE OR REPLACE FUNCTION public.crm_check_pipeline_stages(p_stages JSONB)
RETURNS VOID
LANGUAGE plpgsql
IMMUTABLE
SECURITY DEFINER
SET search_path = public, pg_temp
AS $$
DECLARE
  v_item JSONB;
  v_index INTEGER := 0;
  v_name TEXT;
BEGIN
  IF p_stages IS NULL OR JSONB_TYPEOF(p_stages) <> 'array'
     OR JSONB_ARRAY_LENGTH(p_stages) < 1 OR JSONB_ARRAY_LENGTH(p_stages) > 30 THEN
    RAISE EXCEPTION 'A pipeline has 1 to 30 stages'
      USING ERRCODE = '22023', DETAIL = 'stages_invalid', HINT = JSONB_BUILD_OBJECT('index', NULL, 'field', 'count')::TEXT;
  END IF;

  FOR v_item IN SELECT value FROM JSONB_ARRAY_ELEMENTS(p_stages) LOOP
    IF JSONB_TYPEOF(v_item) <> 'object' THEN
      RAISE EXCEPTION 'A stage must be an object'
        USING ERRCODE = '22023', DETAIL = 'stages_invalid', HINT = JSONB_BUILD_OBJECT('index', v_index, 'field', 'name')::TEXT;
    END IF;

    v_name := BTRIM(COALESCE(v_item->>'name', ''));
    IF v_name = '' OR LENGTH(v_name) > 60 THEN
      RAISE EXCEPTION 'A stage name has 1 to 60 characters'
        USING ERRCODE = '22023', DETAIL = 'stages_invalid', HINT = JSONB_BUILD_OBJECT('index', v_index, 'field', 'name')::TEXT;
    END IF;

    IF COALESCE(v_item->>'meaning', '') NOT IN (
      'lead', 'meeting_requested', 'meeting_booked', 'presentation', 'negotiation', 'agreement'
    ) THEN
      RAISE EXCEPTION 'A stage meaning must be one of the six open meanings'
        USING ERRCODE = '22023', DETAIL = 'stages_invalid', HINT = JSONB_BUILD_OBJECT('index', v_index, 'field', 'meaning')::TEXT;
    END IF;

    IF v_item ? 'probability' AND JSONB_TYPEOF(v_item->'probability') <> 'null' AND (
      JSONB_TYPEOF(v_item->'probability') <> 'number'
      OR (v_item->>'probability')::NUMERIC <> TRUNC((v_item->>'probability')::NUMERIC)
      OR (v_item->>'probability')::NUMERIC NOT BETWEEN 0 AND 100
    ) THEN
      RAISE EXCEPTION 'A stage probability is a whole number from 0 to 100'
        USING ERRCODE = '22023', DETAIL = 'stages_invalid', HINT = JSONB_BUILD_OBJECT('index', v_index, 'field', 'probability')::TEXT;
    END IF;

    IF v_item ? 'id' AND JSONB_TYPEOF(v_item->'id') <> 'null'
       AND (v_item->>'id') !~* '^[0-9a-f]{8}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{12}$' THEN
      RAISE EXCEPTION 'A stage id must be a uuid'
        USING ERRCODE = '22023', DETAIL = 'stages_invalid', HINT = JSONB_BUILD_OBJECT('index', v_index, 'field', 'id')::TEXT;
    END IF;

    v_index := v_index + 1;
  END LOOP;
END;
$$;

-- The actor of the timeline rows these functions cause (349's audit reads app.crm_actor).
CREATE OR REPLACE FUNCTION public.crm_set_pipeline_actor(p_actor_user_id TEXT)
RETURNS VOID
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = public, pg_temp
AS $$
BEGIN
  IF NULLIF(BTRIM(COALESCE(p_actor_user_id, '')), '') IS NULL THEN
    PERFORM set_config('app.crm_actor', 'system', TRUE);
    PERFORM set_config('app.crm_actor_user_id', '', TRUE);
  ELSE
    PERFORM set_config('app.crm_actor', 'user', TRUE);
    PERFORM set_config('app.crm_actor_user_id', p_actor_user_id, TRUE);
  END IF;
  PERFORM set_config('app.crm_contact_id', '', TRUE);
END;
$$;

-- The pipeline's stages as the screen reads them, in order.
CREATE OR REPLACE FUNCTION public.crm_pipeline_stages_json(p_organization_id TEXT, p_pipeline_id UUID)
RETURNS JSONB
LANGUAGE sql
STABLE
SECURITY DEFINER
SET search_path = public, pg_temp
AS $$
  SELECT COALESCE(
    JSONB_AGG(
      JSONB_BUILD_OBJECT('id', s.id, 'name', s.name, 'meaning', s.meaning, 'position', s.position,
                         'probability', s.probability)
      ORDER BY s.position
    ),
    '[]'::JSONB
  )
  FROM public.pipeline_stages s
  WHERE s.pipeline_id = p_pipeline_id AND s.organization_id = p_organization_id;
$$;

-- 1. create_crm_pipeline ------------------------------------------------------------------------------------------
CREATE OR REPLACE FUNCTION public.create_crm_pipeline(
  p_organization_id TEXT,
  p_actor_user_id TEXT,
  p_name TEXT,
  p_kind TEXT,
  p_stages JSONB,
  p_offer_ids UUID[] DEFAULT '{}',
  p_ai_context TEXT DEFAULT NULL
)
RETURNS public.pipelines
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = public, pg_temp
AS $$
DECLARE
  v_pipeline public.pipelines;
  v_kind TEXT := COALESCE(NULLIF(BTRIM(COALESCE(p_kind, '')), ''), 'new_business');
  v_context TEXT := NULLIF(BTRIM(COALESCE(p_ai_context, '')), '');
  v_bad_offers INTEGER;
BEGIN
  IF NOT EXISTS (SELECT 1 FROM public.organization o WHERE o.id = p_organization_id) THEN
    RAISE EXCEPTION 'Workspace not found' USING ERRCODE = 'P0002', DETAIL = 'workspace_not_found';
  END IF;

  IF v_kind NOT IN ('new_business', 'upsell', 'renewal') THEN
    RAISE EXCEPTION 'Unknown pipeline kind' USING ERRCODE = '22023', DETAIL = 'kind_invalid';
  END IF;

  IF v_context IS NOT NULL AND LENGTH(v_context) > 4000 THEN
    RAISE EXCEPTION 'The pipeline context has at most 4000 characters'
      USING ERRCODE = '22023', DETAIL = 'ai_context_too_long';
  END IF;

  PERFORM public.crm_check_pipeline_stages(p_stages);

  SELECT COUNT(*) INTO v_bad_offers
  FROM UNNEST(COALESCE(p_offer_ids, '{}'::UUID[])) AS wanted(id)
  WHERE NOT EXISTS (
    SELECT 1 FROM public.offers o WHERE o.id = wanted.id AND o.organization_id = p_organization_id
  );
  IF v_bad_offers > 0 THEN
    RAISE EXCEPTION 'An offer is not in this workspace' USING ERRCODE = '22023', DETAIL = 'offer_other_workspace';
  END IF;

  PERFORM pg_advisory_xact_lock(HASHTEXT('crm_pipelines:' || p_organization_id));
  -- The workspace's default exists before its second pipeline, so a new pipeline never becomes the default by itself.
  PERFORM public.ensure_crm_default_pipeline(p_organization_id);

  INSERT INTO public.pipelines (
    organization_id, name, kind, state, is_default, ai_context, sort_order, source, created_by_user_id
  ) VALUES (
    p_organization_id, BTRIM(COALESCE(p_name, '')), v_kind, 'active', FALSE, v_context,
    COALESCE((SELECT MAX(p.sort_order) + 1 FROM public.pipelines p WHERE p.organization_id = p_organization_id), 0),
    'sellton',
    (SELECT u.id FROM public."user" u WHERE u.id = p_actor_user_id)
  )
  RETURNING * INTO v_pipeline;

  INSERT INTO public.pipeline_stages (organization_id, pipeline_id, name, meaning, position, probability)
  SELECT p_organization_id, v_pipeline.id, BTRIM(item.value->>'name'), item.value->>'meaning', (item.ordinality - 1)::INTEGER,
         COALESCE(NULLIF(item.value->>'probability', '')::NUMERIC::INTEGER,
                  public.crm_meaning_probability(item.value->>'meaning'))
  FROM JSONB_ARRAY_ELEMENTS(p_stages) WITH ORDINALITY AS item(value, ordinality);

  INSERT INTO public.pipeline_offers (pipeline_id, offer_id, organization_id)
  SELECT DISTINCT v_pipeline.id, wanted.id, p_organization_id
  FROM UNNEST(COALESCE(p_offer_ids, '{}'::UUID[])) AS wanted(id);

  RETURN v_pipeline;
END;
$$;

-- 1. update_crm_pipeline ------------------------------------------------------------------------------------------
-- p_changes keys: name, kind, ai_context, followups_enabled, sort_order, offers (uuid array, replaces the set),
-- materials (organization_files uuid array in order, replaces the set). An archived pipeline is read only.
CREATE OR REPLACE FUNCTION public.update_crm_pipeline(
  p_organization_id TEXT,
  p_pipeline_id UUID,
  p_actor_user_id TEXT,
  p_changes JSONB
)
RETURNS public.pipelines
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = public, pg_temp
AS $$
DECLARE
  v_pipeline public.pipelines;
  v_unknown TEXT[];
  v_text TEXT;
  v_ids UUID[];
BEGIN
  IF p_changes IS NULL OR JSONB_TYPEOF(p_changes) <> 'object' THEN
    RAISE EXCEPTION 'Pipeline changes must be a JSON object' USING ERRCODE = '22023', DETAIL = 'changes_invalid';
  END IF;

  SELECT ARRAY_AGG(k ORDER BY k) INTO v_unknown
  FROM JSONB_OBJECT_KEYS(p_changes) AS k
  WHERE k NOT IN ('name', 'kind', 'ai_context', 'followups_enabled', 'sort_order', 'offers', 'materials');
  IF v_unknown IS NOT NULL THEN
    RAISE EXCEPTION 'Pipeline changes contain unsupported fields'
      USING ERRCODE = '22023', DETAIL = 'changes_unsupported', HINT = JSONB_BUILD_OBJECT('fields', TO_JSONB(v_unknown))::TEXT;
  END IF;

  SELECT * INTO v_pipeline
  FROM public.pipelines p
  WHERE p.id = p_pipeline_id AND p.organization_id = p_organization_id
  FOR UPDATE;
  IF NOT FOUND THEN
    RAISE EXCEPTION 'Pipeline not found' USING ERRCODE = 'P0002', DETAIL = 'pipeline_not_found';
  END IF;

  IF v_pipeline.state = 'archived' THEN
    RAISE EXCEPTION 'An archived pipeline is read only'
      USING ERRCODE = '23514', DETAIL = 'pipeline_archived', HINT = JSONB_BUILD_OBJECT('pipeline_id', p_pipeline_id)::TEXT;
  END IF;

  IF p_changes ? 'name' THEN
    IF JSONB_TYPEOF(p_changes->'name') <> 'string' THEN
      RAISE EXCEPTION 'A pipeline name is text' USING ERRCODE = '22023', DETAIL = 'name_invalid';
    END IF;
    v_pipeline.name := BTRIM(p_changes->>'name');
  END IF;

  IF p_changes ? 'kind' THEN
    IF COALESCE(p_changes->>'kind', '') NOT IN ('new_business', 'upsell', 'renewal') THEN
      RAISE EXCEPTION 'Unknown pipeline kind' USING ERRCODE = '22023', DETAIL = 'kind_invalid';
    END IF;
    v_pipeline.kind := p_changes->>'kind';
  END IF;

  IF p_changes ? 'ai_context' THEN
    IF JSONB_TYPEOF(p_changes->'ai_context') NOT IN ('string', 'null') THEN
      RAISE EXCEPTION 'The pipeline context is text' USING ERRCODE = '22023', DETAIL = 'ai_context_invalid';
    END IF;
    v_text := NULLIF(BTRIM(COALESCE(p_changes->>'ai_context', '')), '');
    IF v_text IS NOT NULL AND LENGTH(v_text) > 4000 THEN
      RAISE EXCEPTION 'The pipeline context has at most 4000 characters'
        USING ERRCODE = '22023', DETAIL = 'ai_context_too_long';
    END IF;
    v_pipeline.ai_context := v_text;
  END IF;

  IF p_changes ? 'followups_enabled' THEN
    IF JSONB_TYPEOF(p_changes->'followups_enabled') <> 'boolean' THEN
      RAISE EXCEPTION 'followups_enabled is true or false' USING ERRCODE = '22023', DETAIL = 'followups_enabled_invalid';
    END IF;
    v_pipeline.followups_enabled := (p_changes->>'followups_enabled')::BOOLEAN;
  END IF;

  IF p_changes ? 'sort_order' THEN
    IF JSONB_TYPEOF(p_changes->'sort_order') <> 'number'
       OR (p_changes->>'sort_order')::NUMERIC <> TRUNC((p_changes->>'sort_order')::NUMERIC)
       OR (p_changes->>'sort_order')::NUMERIC < 0 OR (p_changes->>'sort_order')::NUMERIC > 100000 THEN
      RAISE EXCEPTION 'sort_order is a whole number from 0' USING ERRCODE = '22023', DETAIL = 'sort_order_invalid';
    END IF;
    v_pipeline.sort_order := (p_changes->>'sort_order')::INTEGER;
  END IF;

  UPDATE public.pipelines p
  SET name = v_pipeline.name,
      kind = v_pipeline.kind,
      ai_context = v_pipeline.ai_context,
      followups_enabled = v_pipeline.followups_enabled,
      sort_order = v_pipeline.sort_order,
      updated_at = NOW()
  WHERE p.id = p_pipeline_id
  RETURNING * INTO v_pipeline;

  IF p_changes ? 'offers' THEN
    IF JSONB_TYPEOF(p_changes->'offers') <> 'array' THEN
      RAISE EXCEPTION 'offers is a list of offer ids' USING ERRCODE = '22023', DETAIL = 'offers_invalid';
    END IF;
    BEGIN
      SELECT COALESCE(ARRAY_AGG(DISTINCT x::UUID), '{}') INTO v_ids FROM JSONB_ARRAY_ELEMENTS_TEXT(p_changes->'offers') AS x;
    EXCEPTION WHEN invalid_text_representation THEN
      RAISE EXCEPTION 'offers is a list of offer ids' USING ERRCODE = '22023', DETAIL = 'offers_invalid';
    END;
    IF EXISTS (
      SELECT 1 FROM UNNEST(v_ids) AS wanted(id)
      WHERE NOT EXISTS (SELECT 1 FROM public.offers o WHERE o.id = wanted.id AND o.organization_id = p_organization_id)
    ) THEN
      RAISE EXCEPTION 'An offer is not in this workspace' USING ERRCODE = '22023', DETAIL = 'offer_other_workspace';
    END IF;
    DELETE FROM public.pipeline_offers po WHERE po.pipeline_id = p_pipeline_id AND po.offer_id <> ALL (v_ids);
    INSERT INTO public.pipeline_offers (pipeline_id, offer_id, organization_id)
    SELECT p_pipeline_id, wanted.id, p_organization_id FROM UNNEST(v_ids) AS wanted(id)
    ON CONFLICT (pipeline_id, offer_id) DO NOTHING;
  END IF;

  IF p_changes ? 'materials' THEN
    IF JSONB_TYPEOF(p_changes->'materials') <> 'array' OR JSONB_ARRAY_LENGTH(p_changes->'materials') > 50 THEN
      RAISE EXCEPTION 'materials is a list of at most 50 file ids' USING ERRCODE = '22023', DETAIL = 'materials_invalid';
    END IF;
    BEGIN
      PERFORM x::UUID FROM JSONB_ARRAY_ELEMENTS_TEXT(p_changes->'materials') AS x;
    EXCEPTION WHEN invalid_text_representation THEN
      RAISE EXCEPTION 'materials is a list of file ids' USING ERRCODE = '22023', DETAIL = 'materials_invalid';
    END;
    IF EXISTS (
      SELECT 1 FROM JSONB_ARRAY_ELEMENTS_TEXT(p_changes->'materials') AS x
      WHERE NOT EXISTS (
        SELECT 1 FROM public.organization_files f WHERE f.id = x::UUID AND f.organization_id = p_organization_id
      )
    ) THEN
      RAISE EXCEPTION 'A file is not in this workspace' USING ERRCODE = '22023', DETAIL = 'material_other_workspace';
    END IF;
    DELETE FROM public.pipeline_materials pm WHERE pm.pipeline_id = p_pipeline_id;
    INSERT INTO public.pipeline_materials (pipeline_id, organization_file_id, organization_id, position)
    SELECT p_pipeline_id, first_seen.id, p_organization_id, (ROW_NUMBER() OVER (ORDER BY first_seen.at) - 1)::INTEGER
    FROM (
      SELECT x.value::UUID AS id, MIN(x.ordinality) AS at
      FROM JSONB_ARRAY_ELEMENTS_TEXT(p_changes->'materials') WITH ORDINALITY AS x(value, ordinality)
      GROUP BY x.value::UUID
    ) AS first_seen;
  END IF;

  RETURN v_pipeline;
END;
$$;

-- 3. set_crm_pipeline_stages --------------------------------------------------------------------------------------
-- The full list in its new order: an item with an id updates that stage, one without adds a stage, a stage left out
-- is deleted (refused while any deal, open or closed, sits in it). Returns the stages in order.
CREATE OR REPLACE FUNCTION public.set_crm_pipeline_stages(
  p_organization_id TEXT,
  p_pipeline_id UUID,
  p_actor_user_id TEXT,
  p_stages JSONB
)
RETURNS JSONB
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = public, pg_temp
AS $$
DECLARE
  v_pipeline public.pipelines;
  v_item RECORD;
  v_stage public.pipeline_stages;
  v_id UUID;
  v_blocked RECORD;
  v_probability INTEGER;
BEGIN
  SELECT * INTO v_pipeline
  FROM public.pipelines p
  WHERE p.id = p_pipeline_id AND p.organization_id = p_organization_id
  FOR UPDATE;
  IF NOT FOUND THEN
    RAISE EXCEPTION 'Pipeline not found' USING ERRCODE = 'P0002', DETAIL = 'pipeline_not_found';
  END IF;

  IF v_pipeline.state = 'archived' THEN
    RAISE EXCEPTION 'An archived pipeline is read only'
      USING ERRCODE = '23514', DETAIL = 'pipeline_archived', HINT = JSONB_BUILD_OBJECT('pipeline_id', p_pipeline_id)::TEXT;
  END IF;

  PERFORM public.crm_check_pipeline_stages(p_stages);

  -- Every id given is a stage of this pipeline, once.
  FOR v_item IN
    SELECT (item.value->>'id')::UUID AS id, (item.ordinality - 1)::INTEGER AS idx
    FROM JSONB_ARRAY_ELEMENTS(p_stages) WITH ORDINALITY AS item(value, ordinality)
    WHERE JSONB_TYPEOF(item.value->'id') = 'string'
  LOOP
    IF NOT EXISTS (
      SELECT 1 FROM public.pipeline_stages s
      WHERE s.id = v_item.id AND s.pipeline_id = p_pipeline_id AND s.organization_id = p_organization_id
    ) THEN
      RAISE EXCEPTION 'A stage is not in this pipeline'
        USING ERRCODE = '22023', DETAIL = 'stage_other_pipeline',
              HINT = JSONB_BUILD_OBJECT('index', v_item.idx, 'stage_id', v_item.id)::TEXT;
    END IF;
  END LOOP;

  IF (
    SELECT COUNT(*) <> COUNT(DISTINCT item->>'id')
    FROM JSONB_ARRAY_ELEMENTS(p_stages) AS item
    WHERE JSONB_TYPEOF(item->'id') = 'string'
  ) THEN
    RAISE EXCEPTION 'A stage is listed twice'
      USING ERRCODE = '22023', DETAIL = 'stages_invalid', HINT = JSONB_BUILD_OBJECT('index', NULL, 'field', 'id')::TEXT;
  END IF;

  -- A removed stage that holds a deal is refused (the deal's fk is RESTRICT; the screen gets the count).
  SELECT s.id, COUNT(d.id) AS n INTO v_blocked
  FROM public.pipeline_stages s
  JOIN public.deals d ON d.pipeline_stage_id = s.id
  WHERE s.pipeline_id = p_pipeline_id
    AND s.id NOT IN (
      SELECT (item->>'id')::UUID FROM JSONB_ARRAY_ELEMENTS(p_stages) AS item WHERE JSONB_TYPEOF(item->'id') = 'string'
    )
  GROUP BY s.id, s.position
  ORDER BY s.position
  LIMIT 1;
  IF FOUND THEN
    RAISE EXCEPTION 'A stage that holds deals cannot be removed'
      USING ERRCODE = '23514', DETAIL = 'stage_has_deals',
            HINT = JSONB_BUILD_OBJECT('count', v_blocked.n, 'stage_id', v_blocked.id)::TEXT;
  END IF;

  PERFORM public.crm_set_pipeline_actor(p_actor_user_id);

  DELETE FROM public.pipeline_stages s
  WHERE s.pipeline_id = p_pipeline_id
    AND s.id NOT IN (
      SELECT (item->>'id')::UUID FROM JSONB_ARRAY_ELEMENTS(p_stages) AS item WHERE JSONB_TYPEOF(item->'id') = 'string'
    );

  -- Positions are set in two steps so no two stages ever share one (the key is deferrable, this keeps it simple).
  UPDATE public.pipeline_stages s SET position = s.position + 100000 WHERE s.pipeline_id = p_pipeline_id;

  FOR v_item IN
    SELECT item.value AS value, (item.ordinality - 1)::INTEGER AS idx
    FROM JSONB_ARRAY_ELEMENTS(p_stages) WITH ORDINALITY AS item(value, ordinality)
    ORDER BY item.ordinality
  LOOP
    v_probability := COALESCE(NULLIF(v_item.value->>'probability', '')::NUMERIC::INTEGER,
                              public.crm_meaning_probability(v_item.value->>'meaning'));

    IF JSONB_TYPEOF(v_item.value->'id') = 'string' THEN
      v_id := (v_item.value->>'id')::UUID;
      SELECT * INTO v_stage FROM public.pipeline_stages s WHERE s.id = v_id;

      UPDATE public.pipeline_stages s
      SET name = BTRIM(v_item.value->>'name'),
          meaning = v_item.value->>'meaning',
          probability = v_probability,
          position = v_item.idx,
          updated_at = NOW()
      WHERE s.id = v_id;

      -- House rule 9: deals.stage is the meaning of its pipeline stage, so a new meaning moves its open deals' stage.
      IF v_stage.meaning IS DISTINCT FROM v_item.value->>'meaning' THEN
        UPDATE public.deals d
        SET stage = public.crm_meaning_stage(v_item.value->>'meaning')
        WHERE d.pipeline_stage_id = v_id
          AND d.organization_id = p_organization_id
          AND d.closed_at IS NULL
          AND d.stage IS DISTINCT FROM public.crm_meaning_stage(v_item.value->>'meaning');
      END IF;
    ELSE
      INSERT INTO public.pipeline_stages (organization_id, pipeline_id, name, meaning, position, probability)
      VALUES (p_organization_id, p_pipeline_id, BTRIM(v_item.value->>'name'), v_item.value->>'meaning', v_item.idx, v_probability);
    END IF;
  END LOOP;

  UPDATE public.pipelines p SET updated_at = NOW() WHERE p.id = p_pipeline_id;

  RETURN public.crm_pipeline_stages_json(p_organization_id, p_pipeline_id);
END;
$$;

-- 1. set_crm_default_pipeline -------------------------------------------------------------------------------------
CREATE OR REPLACE FUNCTION public.set_crm_default_pipeline(
  p_organization_id TEXT,
  p_pipeline_id UUID,
  p_actor_user_id TEXT
)
RETURNS public.pipelines
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = public, pg_temp
AS $$
DECLARE
  v_pipeline public.pipelines;
BEGIN
  PERFORM pg_advisory_xact_lock(HASHTEXT('crm_pipelines:' || COALESCE(p_organization_id, '')));

  SELECT * INTO v_pipeline
  FROM public.pipelines p
  WHERE p.id = p_pipeline_id AND p.organization_id = p_organization_id
  FOR UPDATE;
  IF NOT FOUND THEN
    RAISE EXCEPTION 'Pipeline not found' USING ERRCODE = 'P0002', DETAIL = 'pipeline_not_found';
  END IF;

  IF v_pipeline.state <> 'active' THEN
    RAISE EXCEPTION 'Only an active pipeline can be the default'
      USING ERRCODE = '23514', DETAIL = 'pipeline_not_active',
            HINT = JSONB_BUILD_OBJECT('pipeline_id', p_pipeline_id, 'state', v_pipeline.state)::TEXT;
  END IF;

  IF v_pipeline.is_default THEN
    RETURN v_pipeline;
  END IF;

  UPDATE public.pipelines p
  SET is_default = FALSE, updated_at = NOW()
  WHERE p.organization_id = p_organization_id AND p.is_default AND p.id <> p_pipeline_id;

  UPDATE public.pipelines p
  SET is_default = TRUE, updated_at = NOW()
  WHERE p.id = p_pipeline_id
  RETURNING * INTO v_pipeline;

  RETURN v_pipeline;
END;
$$;

-- 2. set_crm_pipeline_state ---------------------------------------------------------------------------------------
-- Moves (contract 2.2): active <-> closed_to_new; closed_to_new -> archived; archived -> closed_to_new (restore).
-- p_move_plays_to: the active pipeline the live plays (draft, active, paused, discovery_completed) pointing here go to.
-- p_open_deals ('move' or 'close_lost') and p_move_deals_to: the archive's choice for the open deals, once for all.
CREATE OR REPLACE FUNCTION public.set_crm_pipeline_state(
  p_organization_id TEXT,
  p_pipeline_id UUID,
  p_actor_user_id TEXT,
  p_state TEXT,
  p_move_plays_to UUID DEFAULT NULL,
  p_open_deals TEXT DEFAULT NULL,
  p_move_deals_to UUID DEFAULT NULL
)
RETURNS JSONB
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = public, pg_temp
AS $$
DECLARE
  v_pipeline public.pipelines;
  v_from TEXT;
  v_play_ids UUID[];
  v_open_count INTEGER;
  v_conflicts UUID[];
  v_deal RECORD;
  v_to_stage UUID;
  v_reason_id UUID;
  v_plays_moved INTEGER := 0;
  v_deals_moved INTEGER := 0;
  v_deals_closed INTEGER := 0;
BEGIN
  IF p_state IS NULL OR p_state NOT IN ('active', 'closed_to_new', 'archived') THEN
    RAISE EXCEPTION 'Unknown pipeline state' USING ERRCODE = '22023', DETAIL = 'state_invalid';
  END IF;
  IF p_open_deals IS NOT NULL AND p_open_deals NOT IN ('move', 'close_lost') THEN
    RAISE EXCEPTION 'open deals is move or close_lost' USING ERRCODE = '22023', DETAIL = 'open_deals_choice_invalid';
  END IF;

  -- One state change per workspace at a time (the last-active and default checks read the other pipelines).
  PERFORM pg_advisory_xact_lock(HASHTEXT('crm_pipelines:' || COALESCE(p_organization_id, '')));

  SELECT * INTO v_pipeline
  FROM public.pipelines p
  WHERE p.id = p_pipeline_id AND p.organization_id = p_organization_id
  FOR UPDATE;
  IF NOT FOUND THEN
    RAISE EXCEPTION 'Pipeline not found' USING ERRCODE = 'P0002', DETAIL = 'pipeline_not_found';
  END IF;

  v_from := v_pipeline.state;
  IF v_from = p_state THEN
    RETURN JSONB_BUILD_OBJECT('pipeline_id', p_pipeline_id, 'state', p_state, 'previous_state', v_from,
                              'plays_moved', 0, 'deals_moved', 0, 'deals_closed', 0);
  END IF;

  IF (v_from = 'active' AND p_state = 'archived') OR (v_from = 'archived' AND p_state = 'active') THEN
    RAISE EXCEPTION 'This state change is not allowed'
      USING ERRCODE = '23514', DETAIL = 'state_move_not_allowed',
            HINT = JSONB_BUILD_OBJECT('from', v_from, 'to', p_state)::TEXT;
  END IF;

  PERFORM public.crm_set_pipeline_actor(p_actor_user_id);

  -- Leaving active (C40): never the default, never the last active pipeline.
  IF v_from = 'active' THEN
    IF v_pipeline.is_default THEN
      RAISE EXCEPTION 'The default pipeline cannot be closed'
        USING ERRCODE = '23514', DETAIL = 'default_pipeline', HINT = JSONB_BUILD_OBJECT('pipeline_id', p_pipeline_id)::TEXT;
    END IF;
    IF NOT EXISTS (
      SELECT 1 FROM public.pipelines p
      WHERE p.organization_id = p_organization_id AND p.state = 'active' AND p.id <> p_pipeline_id
    ) THEN
      RAISE EXCEPTION 'The last active pipeline cannot be closed'
        USING ERRCODE = '23514', DETAIL = 'last_active_pipeline', HINT = JSONB_BUILD_OBJECT('pipeline_id', p_pipeline_id)::TEXT;
    END IF;
  END IF;

  -- Closing or archiving (C36, C37): the live plays that point here move first.
  IF p_state IN ('closed_to_new', 'archived') AND v_from <> 'archived' THEN
    SELECT COALESCE(ARRAY_AGG(c.id ORDER BY c.id), '{}') INTO v_play_ids
    FROM public.campaigns c
    WHERE c.organization_id = p_organization_id
      AND c.deal_pipeline_id = p_pipeline_id
      AND c.status::TEXT IN ('draft', 'active', 'paused', 'discovery_completed');

    IF CARDINALITY(v_play_ids) > 0 THEN
      IF p_move_plays_to IS NULL THEN
        RAISE EXCEPTION 'Plays still send their deals to this pipeline'
          USING ERRCODE = '23514', DETAIL = 'plays_point_here',
                HINT = JSONB_BUILD_OBJECT('play_ids', TO_JSONB(v_play_ids), 'count', CARDINALITY(v_play_ids))::TEXT;
      END IF;
      IF p_move_plays_to = p_pipeline_id OR NOT EXISTS (
        SELECT 1 FROM public.pipelines p
        WHERE p.id = p_move_plays_to AND p.organization_id = p_organization_id AND p.state = 'active'
      ) THEN
        RAISE EXCEPTION 'Plays can only move to another active pipeline'
          USING ERRCODE = '23514', DETAIL = 'move_target_not_active',
                HINT = JSONB_BUILD_OBJECT('pipeline_id', p_move_plays_to)::TEXT;
      END IF;
      UPDATE public.campaigns c
      SET deal_pipeline_id = p_move_plays_to
      WHERE c.organization_id = p_organization_id AND c.id = ANY (v_play_ids);
      GET DIAGNOSTICS v_plays_moved = ROW_COUNT;
    END IF;
  END IF;

  -- Archiving (C37): no open deal stays; moved by meaning or closed as Lost, chosen once for all.
  IF p_state = 'archived' THEN
    SELECT COUNT(*) INTO v_open_count
    FROM public.deals d
    WHERE d.organization_id = p_organization_id AND d.pipeline_id = p_pipeline_id AND d.closed_at IS NULL;

    IF v_open_count > 0 AND p_open_deals IS NULL THEN
      RAISE EXCEPTION 'The pipeline still holds open deals'
        USING ERRCODE = '23514', DETAIL = 'open_deals', HINT = JSONB_BUILD_OBJECT('count', v_open_count)::TEXT;
    END IF;

    IF v_open_count > 0 AND p_open_deals = 'move' THEN
      IF p_move_deals_to IS NULL OR p_move_deals_to = p_pipeline_id OR NOT EXISTS (
        SELECT 1 FROM public.pipelines p
        WHERE p.id = p_move_deals_to AND p.organization_id = p_organization_id AND p.state = 'active'
      ) THEN
        RAISE EXCEPTION 'Deals can only move to another active pipeline'
          USING ERRCODE = '23514', DETAIL = 'move_target_not_active',
                HINT = JSONB_BUILD_OBJECT('pipeline_id', p_move_deals_to)::TEXT;
      END IF;

      -- One open deal per company per pipeline (460's index): a company with an open deal in both is listed.
      SELECT COALESCE(ARRAY_AGG(d.id ORDER BY d.id), '{}') INTO v_conflicts
      FROM public.deals d
      WHERE d.organization_id = p_organization_id AND d.pipeline_id = p_pipeline_id AND d.closed_at IS NULL
        AND EXISTS (
          SELECT 1 FROM public.deals other
          WHERE other.organization_id = p_organization_id AND other.pipeline_id = p_move_deals_to
            AND other.company_id = d.company_id AND other.closed_at IS NULL
        );
      IF CARDINALITY(v_conflicts) > 0 THEN
        RAISE EXCEPTION 'A company already has an open deal in the target pipeline'
          USING ERRCODE = '23514', DETAIL = 'move_conflicts',
                HINT = JSONB_BUILD_OBJECT('deal_ids', TO_JSONB(v_conflicts), 'count', CARDINALITY(v_conflicts))::TEXT;
      END IF;

      FOR v_deal IN
        SELECT d.id, d.stage, d.pipeline_stage_id
        FROM public.deals d
        WHERE d.organization_id = p_organization_id AND d.pipeline_id = p_pipeline_id AND d.closed_at IS NULL
        ORDER BY d.id
        FOR UPDATE
      LOOP
        v_to_stage := public.crm_pipeline_stage_for_meaning(p_move_deals_to, public.crm_stage_meaning(v_deal.stage));

        UPDATE public.deals d
        SET pipeline_id = p_move_deals_to, pipeline_stage_id = v_to_stage
        WHERE d.id = v_deal.id;

        INSERT INTO public.deal_activities (
          deal_id, organization_id, activity_type, actor, actor_user_id, contact_id, title, metadata, bumps_last_activity
        ) VALUES (
          v_deal.id, p_organization_id, 'pipeline_move',
          CASE WHEN NULLIF(BTRIM(COALESCE(p_actor_user_id, '')), '') IS NULL THEN 'system' ELSE 'user' END,
          NULLIF(BTRIM(COALESCE(p_actor_user_id, '')), ''), NULL, 'Deal moved to another pipeline',
          JSONB_BUILD_OBJECT('from_pipeline_id', p_pipeline_id, 'to_pipeline_id', p_move_deals_to,
                             'from_stage_id', v_deal.pipeline_stage_id, 'to_stage_id', v_to_stage,
                             'reason', 'pipeline_archived'),
          FALSE
        );
        v_deals_moved := v_deals_moved + 1;
      END LOOP;
    ELSIF v_open_count > 0 AND p_open_deals = 'close_lost' THEN
      PERFORM public.ensure_crm_close_reasons(p_organization_id);
      SELECT r.id INTO v_reason_id
      FROM public.close_reasons r
      WHERE r.organization_id = p_organization_id AND r.outcome = 'lost' AND r.code = 'pipeline_archived';

      UPDATE public.deals d
      SET stage = 'LOST',
          close_reason_code = 'pipeline_archived',
          close_reason_id = v_reason_id,
          closed_by = 'pipeline_archive'
      WHERE d.organization_id = p_organization_id AND d.pipeline_id = p_pipeline_id AND d.closed_at IS NULL;
      GET DIAGNOSTICS v_deals_closed = ROW_COUNT;
    END IF;
  END IF;

  UPDATE public.pipelines p
  SET state = p_state,
      closed_to_new_at = CASE WHEN p_state = 'active' THEN NULL
                              WHEN p_state = 'closed_to_new' THEN NOW()
                              ELSE p.closed_to_new_at END,
      archived_at = CASE WHEN p_state = 'archived' THEN NOW() ELSE NULL END,
      updated_at = NOW()
  WHERE p.id = p_pipeline_id;

  RETURN JSONB_BUILD_OBJECT('pipeline_id', p_pipeline_id, 'state', p_state, 'previous_state', v_from,
                            'plays_moved', v_plays_moved, 'deals_moved', v_deals_moved, 'deals_closed', v_deals_closed);
END;
$$;

-- 4. Guards (C36: no new deal enters a pipeline that is not active) ----------------------------------------------
CREATE OR REPLACE FUNCTION public.check_crm_deal_pipeline_open()
RETURNS TRIGGER
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = public, pg_temp
AS $$
DECLARE
  v_state TEXT;
BEGIN
  IF NEW.closed_at IS NOT NULL OR NEW.pipeline_id IS NULL THEN
    RETURN NULL;
  END IF;
  IF TG_OP = 'UPDATE' AND NEW.pipeline_id IS NOT DISTINCT FROM OLD.pipeline_id THEN
    RETURN NULL;
  END IF;
  IF COALESCE(NEW.source_kind, '') IN ('import', 'crm_sync') THEN
    RETURN NULL;
  END IF;

  SELECT p.state INTO v_state FROM public.pipelines p WHERE p.id = NEW.pipeline_id;
  IF v_state IS DISTINCT FROM 'active' THEN
    RAISE EXCEPTION 'No new deal enters a pipeline that is not active'
      USING ERRCODE = '23514', DETAIL = 'pipeline_not_active',
            HINT = JSONB_BUILD_OBJECT('pipeline_id', NEW.pipeline_id, 'state', v_state)::TEXT;
  END IF;
  RETURN NULL;
END;
$$;

DROP TRIGGER IF EXISTS trg_crm_deal_pipeline_open ON public.deals;
CREATE TRIGGER trg_crm_deal_pipeline_open
  AFTER INSERT OR UPDATE OF pipeline_id ON public.deals
  FOR EACH ROW
  EXECUTE FUNCTION public.check_crm_deal_pipeline_open();

CREATE OR REPLACE FUNCTION public.check_crm_campaign_deal_pipeline()
RETURNS TRIGGER
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = public, pg_temp
AS $$
DECLARE
  v_pipeline RECORD;
BEGIN
  IF NEW.deal_pipeline_id IS NULL THEN
    RETURN NEW;
  END IF;
  IF TG_OP = 'UPDATE' AND NEW.deal_pipeline_id IS NOT DISTINCT FROM OLD.deal_pipeline_id THEN
    RETURN NEW;
  END IF;

  SELECT p.organization_id, p.state INTO v_pipeline FROM public.pipelines p WHERE p.id = NEW.deal_pipeline_id;
  IF v_pipeline.organization_id IS DISTINCT FROM NEW.organization_id THEN
    RAISE EXCEPTION 'Pipeline is not in this workspace'
      USING ERRCODE = '23514', DETAIL = 'pipeline_other_workspace';
  END IF;
  IF v_pipeline.state <> 'active' THEN
    RAISE EXCEPTION 'A play can only send its deals to an active pipeline'
      USING ERRCODE = '23514', DETAIL = 'pipeline_not_active',
            HINT = JSONB_BUILD_OBJECT('pipeline_id', NEW.deal_pipeline_id, 'state', v_pipeline.state)::TEXT;
  END IF;
  RETURN NEW;
END;
$$;

DROP TRIGGER IF EXISTS trg_crm_campaign_deal_pipeline ON public.campaigns;
CREATE TRIGGER trg_crm_campaign_deal_pipeline
  BEFORE INSERT OR UPDATE OF deal_pipeline_id ON public.campaigns
  FOR EACH ROW
  EXECUTE FUNCTION public.check_crm_campaign_deal_pipeline();

-- Comments, grants ------------------------------------------------------------------------------------------------
COMMENT ON FUNCTION public.create_crm_pipeline(TEXT, TEXT, TEXT, TEXT, JSONB, UUID[], TEXT) IS
  '464 (CRM DB-7): a new active pipeline with its stages (1 to 30) and offers; never the default by itself.';
COMMENT ON FUNCTION public.update_crm_pipeline(TEXT, UUID, TEXT, JSONB) IS
  '464 (CRM DB-7): name, kind, ai_context, followups_enabled, sort_order, offers, materials; an archived pipeline is read only.';
COMMENT ON FUNCTION public.set_crm_pipeline_stages(TEXT, UUID, TEXT, JSONB) IS
  '464 (CRM DB-7): the full stage list in order; a removed stage holding a deal is refused (stage_has_deals).';
COMMENT ON FUNCTION public.set_crm_default_pipeline(TEXT, UUID, TEXT) IS
  '464 (CRM DB-7): makes an active pipeline the default (C40).';
COMMENT ON FUNCTION public.set_crm_pipeline_state(TEXT, UUID, TEXT, TEXT, UUID, TEXT, UUID) IS
  '464 (CRM DB-7): active, closed_to_new, archived (C36, C37, C40); refusals 23514 with DETAIL code and HINT JSON.';

REVOKE ALL ON FUNCTION public.crm_check_pipeline_stages(JSONB) FROM PUBLIC, anon, authenticated;
REVOKE ALL ON FUNCTION public.crm_set_pipeline_actor(TEXT) FROM PUBLIC, anon, authenticated;
REVOKE ALL ON FUNCTION public.crm_pipeline_stages_json(TEXT, UUID) FROM PUBLIC, anon, authenticated;
REVOKE ALL ON FUNCTION public.create_crm_pipeline(TEXT, TEXT, TEXT, TEXT, JSONB, UUID[], TEXT) FROM PUBLIC, anon, authenticated;
REVOKE ALL ON FUNCTION public.update_crm_pipeline(TEXT, UUID, TEXT, JSONB) FROM PUBLIC, anon, authenticated;
REVOKE ALL ON FUNCTION public.set_crm_pipeline_stages(TEXT, UUID, TEXT, JSONB) FROM PUBLIC, anon, authenticated;
REVOKE ALL ON FUNCTION public.set_crm_default_pipeline(TEXT, UUID, TEXT) FROM PUBLIC, anon, authenticated;
REVOKE ALL ON FUNCTION public.set_crm_pipeline_state(TEXT, UUID, TEXT, TEXT, UUID, TEXT, UUID) FROM PUBLIC, anon, authenticated;
REVOKE ALL ON FUNCTION public.check_crm_deal_pipeline_open() FROM PUBLIC, anon, authenticated;
REVOKE ALL ON FUNCTION public.check_crm_campaign_deal_pipeline() FROM PUBLIC, anon, authenticated;

GRANT EXECUTE ON FUNCTION public.crm_check_pipeline_stages(JSONB) TO service_role;
GRANT EXECUTE ON FUNCTION public.crm_set_pipeline_actor(TEXT) TO service_role;
GRANT EXECUTE ON FUNCTION public.crm_pipeline_stages_json(TEXT, UUID) TO service_role;
GRANT EXECUTE ON FUNCTION public.create_crm_pipeline(TEXT, TEXT, TEXT, TEXT, JSONB, UUID[], TEXT) TO service_role;
GRANT EXECUTE ON FUNCTION public.update_crm_pipeline(TEXT, UUID, TEXT, JSONB) TO service_role;
GRANT EXECUTE ON FUNCTION public.set_crm_pipeline_stages(TEXT, UUID, TEXT, JSONB) TO service_role;
GRANT EXECUTE ON FUNCTION public.set_crm_default_pipeline(TEXT, UUID, TEXT) TO service_role;
GRANT EXECUTE ON FUNCTION public.set_crm_pipeline_state(TEXT, UUID, TEXT, TEXT, UUID, TEXT, UUID) TO service_role;
