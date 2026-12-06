-- ============================================================
-- Migration: 512_crm-move-deal-pipeline
-- Date:      2026-12-03
-- Purpose:   CRM lane C, C1 (PLAN_CRM_CLOSE_GAPS_2026_12_03 C1; PLAN_CRM_FOLD_IN_2026_12_02 F4). A person moves one open
--            deal to another active pipeline of the workspace: move_crm_deal_to_pipeline(org, deal, actor, from, to,
--            to_stage, only_own, now) returns jsonb.
--              1. Stays: the goal, the people, the lines, the files, the notes, the timeline, the labels, the value, the
--                 owner, the follow-up switch, the snooze (only pipeline_id, pipeline_stage_id, stage, stage_updated_at
--                 and next_nurture_at change).
--              2. Stage: p_to_stage_id (a stage of the target), else by meaning (459 crm_pipeline_stage_for_meaning: the
--                 same meaning, else the nearest earlier, else the first). 460's trigger keeps deals.stage in step; a
--                 change of meaning writes 349's stage_change row as a board move does (reports read it).
--              3. One pipeline_move row (464's shape plus reason 'moved_by_hand'), actor user.
--              4. next_nurture_at from the target's settings: last activity + early_days (471), at least a day ahead;
--                 NULL when the target's follow-ups or the deal's own switch are off. Health (468) is arithmetic on the
--                 deal and its stage, so it reads the target's stage statistics and a new stage time by itself.
--              5. Drafts waiting on the deal (nurture_reminder, manual_outreach, linkedin_connect, and a booking reply
--                 the follow-up writer wrote) are marked metadata.stale_reason = 'pipeline_moved' with the text they
--                 held (moved_draft_text): the app refuses to send that text. stale_rewrite = true on a follow-up nobody
--                 edited when the target takes follow-ups: Modal writes it again from the target's settings.
--              6. A linked deal (an open CRM connection holds its link): only when the target pipeline and the stage are
--                 linked to the same connection, then one outbox row per connection (502 crm_outbox_add), in this
--                 transaction. A deal whose create is on its way out is refused until it is linked.
--            Refusals, DETAIL = code, HINT = JSON: P0002 deal_not_found, pipeline_not_found; 22023 input_missing;
--            23514 person_required (no actor, or not a member: automation never moves a deal), deal_closed,
--            deal_moved_already {pipeline_id}, same_pipeline, pipeline_not_active {pipeline_id, state},
--            stage_other_pipeline {pipeline_id, stage_id}, open_deal_in_pipeline {deal_id, pipeline_id},
--            target_not_linked {provider, display_name, pipeline_id}, stage_not_linked {provider, display_name,
--            stage_id}, create_on_its_way {display_name}.
--            Locks, in this order: the target pipeline FOR SHARE (464's archive takes it FOR UPDATE and then the deals),
--            then the deal FOR UPDATE (503's pull takes the same row lock, one deal at a time). Two moves of one deal:
--            the second waits and is refused with deal_moved_already. A pull and a move of one deal: one after the other,
--            each on what the other left; pipeline and stage are always written together.
-- Projects:  selltonai-database/supabase (owner); selltonai calls it (POST /api/deals/[id]/move) and refuses to send a
--            marked draft as it is; selltonai-modal rewrites the marked drafts.
-- Contract:  Additive. One function and two helpers; no table, no column, no data change. update_crm_deal still refuses
--            another pipeline's stage (473 stage_other_pipeline).
-- Depends:   349, 459, 460, 461 (app.crm_keep_updated_at), 464 (pipeline_move), 471 (early_days), 481, 482, 502, 505.
--            Applied after 506 to 511.
-- Rollback:  rollback/512_crm-move-deal-pipeline.rollback.sql
-- ============================================================

SET LOCAL lock_timeout = '10s';

-- 1. The open CRM links of a deal: one row per connection that still holds it ----------------------------------------
CREATE OR REPLACE FUNCTION public.crm_open_deal_links(p_organization_id TEXT, p_deal_id UUID)
RETURNS TABLE (connection_id UUID, provider TEXT, display_name TEXT)
LANGUAGE sql
STABLE
SECURITY DEFINER
SET search_path = public, pg_temp
AS $$
  SELECT c.id, c.provider, COALESCE(public.crm_provider_display_name(c.provider), 'CRM')
  FROM public.crm_external_ids x
  JOIN public.crm_connections c
    ON c.id = x.connection_id AND c.organization_id = x.organization_id
   AND c.status <> 'disconnected' AND public.crm_provider_is_crm(c.provider)
  WHERE x.organization_id = p_organization_id
    AND x.object = 'deal'
    AND x.sellton_id = p_deal_id
    AND x.tombstoned_at IS NULL
    AND x.remote_deleted_at IS NULL
  ORDER BY c.id;
$$;

-- 2. Whether a pipeline or a stage is linked to one connection ---------------------------------------------------------
CREATE OR REPLACE FUNCTION public.crm_linked_to_connection(
  p_organization_id TEXT,
  p_connection_id UUID,
  p_object TEXT,
  p_sellton_id UUID
)
RETURNS BOOLEAN
LANGUAGE sql
STABLE
SECURITY DEFINER
SET search_path = public, pg_temp
AS $$
  SELECT EXISTS (
    SELECT 1
    FROM public.crm_external_ids x
    WHERE x.organization_id = p_organization_id
      AND x.connection_id = p_connection_id
      AND x.object = p_object
      AND x.sellton_id = p_sellton_id
      AND x.tombstoned_at IS NULL
      AND x.remote_deleted_at IS NULL
  );
$$;

-- 3. The move ----------------------------------------------------------------------------------------------------------
CREATE OR REPLACE FUNCTION public.move_crm_deal_to_pipeline(
  p_organization_id TEXT,
  p_deal_id UUID,
  p_actor_user_id TEXT,
  p_from_pipeline_id UUID,
  p_to_pipeline_id UUID,
  p_to_stage_id UUID DEFAULT NULL,
  p_only_own BOOLEAN DEFAULT TRUE,
  p_now TIMESTAMPTZ DEFAULT NOW()
)
RETURNS JSONB
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = public, pg_temp
AS $$
DECLARE
  v_actor TEXT := NULLIF(BTRIM(COALESCE(p_actor_user_id, '')), '');
  v_old_actor TEXT := current_setting('app.crm_actor', TRUE);
  v_old_actor_user TEXT := current_setting('app.crm_actor_user_id', TRUE);
  v_old_contact TEXT := current_setting('app.crm_contact_id', TRUE);
  v_keep TEXT := current_setting('app.crm_keep_updated_at', TRUE);
  v_target public.pipelines;
  v_deal public.deals;
  v_from_stage_id UUID;
  v_from_stage TEXT;
  v_stage public.pipeline_stages;
  v_other UUID;
  v_link RECORD;
  v_early INTEGER;
  v_next TIMESTAMPTZ;
  v_marked INTEGER := 0;
  v_to_rewrite INTEGER := 0;
  v_pushed INTEGER := 0;
  v_constraint TEXT;
BEGIN
  IF NULLIF(BTRIM(COALESCE(p_organization_id, '')), '') IS NULL OR p_deal_id IS NULL OR p_from_pipeline_id IS NULL
     OR p_to_pipeline_id IS NULL OR p_now IS NULL THEN
    RAISE EXCEPTION 'Workspace, deal, the pipeline it is in and the target are required'
      USING ERRCODE = '22023', DETAIL = 'input_missing';
  END IF;

  -- Automation never moves a deal: a person of the workspace, always.
  IF v_actor IS NULL OR NOT EXISTS (
    SELECT 1 FROM public.user_organizations uo
    WHERE uo.organization_id = p_organization_id AND uo.user_id = v_actor
  ) THEN
    RAISE EXCEPTION 'Only a person of the workspace moves a deal to another pipeline'
      USING ERRCODE = '23514', DETAIL = 'person_required';
  END IF;

  SELECT * INTO v_target
  FROM public.pipelines p
  WHERE p.id = p_to_pipeline_id AND p.organization_id = p_organization_id
  FOR SHARE;
  IF NOT FOUND THEN
    RAISE EXCEPTION 'Pipeline not found' USING ERRCODE = 'P0002', DETAIL = 'pipeline_not_found';
  END IF;

  SELECT * INTO v_deal
  FROM public.deals d
  WHERE d.id = p_deal_id AND d.organization_id = p_organization_id
  FOR UPDATE;
  IF NOT FOUND OR (COALESCE(p_only_own, TRUE) AND v_deal.owner_user_id IS DISTINCT FROM v_actor) THEN
    RAISE EXCEPTION 'Deal not found' USING ERRCODE = 'P0002', DETAIL = 'deal_not_found';
  END IF;

  IF v_deal.closed_at IS NOT NULL OR v_deal.stage IN ('WON', 'LOST') THEN
    RAISE EXCEPTION 'A closed deal cannot move to another pipeline'
      USING ERRCODE = '23514', DETAIL = 'deal_closed';
  END IF;

  IF v_deal.pipeline_id IS DISTINCT FROM p_from_pipeline_id THEN
    RAISE EXCEPTION 'The deal is no longer in that pipeline'
      USING ERRCODE = '23514', DETAIL = 'deal_moved_already',
            HINT = JSONB_BUILD_OBJECT('pipeline_id', v_deal.pipeline_id)::TEXT;
  END IF;

  IF v_deal.pipeline_id = p_to_pipeline_id THEN
    RAISE EXCEPTION 'The deal is in this pipeline'
      USING ERRCODE = '23514', DETAIL = 'same_pipeline',
            HINT = JSONB_BUILD_OBJECT('pipeline_id', p_to_pipeline_id)::TEXT;
  END IF;

  IF v_target.state <> 'active' THEN
    RAISE EXCEPTION 'A deal moves only to an active pipeline'
      USING ERRCODE = '23514', DETAIL = 'pipeline_not_active',
            HINT = JSONB_BUILD_OBJECT('pipeline_id', p_to_pipeline_id, 'state', v_target.state)::TEXT;
  END IF;

  -- The stage: the one chosen, else by meaning.
  SELECT * INTO v_stage
  FROM public.pipeline_stages s
  WHERE s.pipeline_id = p_to_pipeline_id
    AND s.organization_id = p_organization_id
    AND s.id = COALESCE(p_to_stage_id,
                        public.crm_pipeline_stage_for_meaning(p_to_pipeline_id, public.crm_stage_meaning(v_deal.stage)));
  IF NOT FOUND THEN
    RAISE EXCEPTION 'Stage is not in the target pipeline'
      USING ERRCODE = '23514', DETAIL = 'stage_other_pipeline',
            HINT = JSONB_BUILD_OBJECT('pipeline_id', p_to_pipeline_id, 'stage_id', p_to_stage_id)::TEXT;
  END IF;

  -- One open deal per company per pipeline (460's index is the rule; this reads it in words).
  SELECT d.id INTO v_other
  FROM public.deals d
  WHERE d.organization_id = p_organization_id AND d.company_id = v_deal.company_id
    AND d.pipeline_id = p_to_pipeline_id AND d.closed_at IS NULL
  LIMIT 1;
  IF v_other IS NOT NULL THEN
    RAISE EXCEPTION 'The company already has an open deal in this pipeline'
      USING ERRCODE = '23514', DETAIL = 'open_deal_in_pipeline',
            HINT = JSONB_BUILD_OBJECT('deal_id', v_other, 'pipeline_id', p_to_pipeline_id)::TEXT;
  END IF;

  -- A linked deal moves only inside its own connection.
  FOR v_link IN SELECT * FROM public.crm_open_deal_links(p_organization_id, p_deal_id) LOOP
    IF NOT public.crm_linked_to_connection(p_organization_id, v_link.connection_id, 'pipeline', p_to_pipeline_id) THEN
      RAISE EXCEPTION 'The target pipeline is not linked to the deal''s CRM connection'
        USING ERRCODE = '23514', DETAIL = 'target_not_linked',
              HINT = JSONB_BUILD_OBJECT('provider', v_link.provider, 'display_name', v_link.display_name,
                                        'pipeline_id', p_to_pipeline_id)::TEXT;
    END IF;
    IF NOT public.crm_linked_to_connection(p_organization_id, v_link.connection_id, 'stage', v_stage.id) THEN
      RAISE EXCEPTION 'The stage is not linked to the deal''s CRM connection'
        USING ERRCODE = '23514', DETAIL = 'stage_not_linked',
              HINT = JSONB_BUILD_OBJECT('provider', v_link.provider, 'display_name', v_link.display_name,
                                        'stage_id', v_stage.id)::TEXT;
    END IF;
  END LOOP;

  -- A deal on its way out (a create that has not been answered yet) has no link to check: not now.
  SELECT COALESCE(public.crm_provider_display_name(c.provider), 'CRM') AS display_name INTO v_link
  FROM public.crm_sync_outbox o
  JOIN public.crm_connections c ON c.id = o.connection_id AND c.status <> 'disconnected'
  WHERE o.organization_id = p_organization_id AND o.object = 'deal' AND o.sellton_id = p_deal_id
    AND o.operation = 'create' AND o.status IN ('waiting', 'in_flight')
    AND NOT public.crm_linked_to_connection(p_organization_id, o.connection_id, 'deal', p_deal_id)
  LIMIT 1;
  IF FOUND THEN
    RAISE EXCEPTION 'The deal is being sent to the CRM'
      USING ERRCODE = '23514', DETAIL = 'create_on_its_way',
            HINT = JSONB_BUILD_OBJECT('display_name', v_link.display_name)::TEXT;
  END IF;

  v_from_stage_id := v_deal.pipeline_stage_id;
  v_from_stage := v_deal.stage;

  PERFORM set_config('app.crm_actor', 'user', TRUE);
  PERFORM set_config('app.crm_actor_user_id', v_actor, TRUE);
  PERFORM set_config('app.crm_contact_id', '', TRUE);

  BEGIN
    UPDATE public.deals d
    SET pipeline_id = p_to_pipeline_id,
        pipeline_stage_id = v_stage.id,
        stage_updated_at = NOW()
    WHERE d.id = p_deal_id
    RETURNING * INTO v_deal;
  EXCEPTION WHEN unique_violation THEN
    -- Two deals of one company moved into one pipeline in the same moment.
    GET STACKED DIAGNOSTICS v_constraint = CONSTRAINT_NAME;
    IF v_constraint IS DISTINCT FROM 'idx_deals_one_open_per_company_pipeline' THEN
      RAISE;
    END IF;
    SELECT d.id INTO v_other
    FROM public.deals d
    WHERE d.organization_id = p_organization_id AND d.company_id = v_deal.company_id
      AND d.pipeline_id = p_to_pipeline_id AND d.closed_at IS NULL
    LIMIT 1;
    RAISE EXCEPTION 'The company already has an open deal in this pipeline'
      USING ERRCODE = '23514', DETAIL = 'open_deal_in_pipeline',
            HINT = JSONB_BUILD_OBJECT('deal_id', v_other, 'pipeline_id', p_to_pipeline_id)::TEXT;
  END;

  INSERT INTO public.deal_activities (
    deal_id, organization_id, activity_type, actor, actor_user_id, contact_id, title, metadata, bumps_last_activity
  ) VALUES (
    p_deal_id, p_organization_id, 'pipeline_move', 'user', v_actor, NULL, 'Deal moved to another pipeline',
    JSONB_BUILD_OBJECT('from_pipeline_id', p_from_pipeline_id, 'to_pipeline_id', p_to_pipeline_id,
                       'from_stage_id', v_from_stage_id, 'to_stage_id', v_stage.id,
                       'from_stage', v_from_stage, 'to_stage', v_deal.stage, 'reason', 'moved_by_hand'),
    FALSE
  );

  -- The next follow-up, from the target's settings (a missing settings row reads as 471's defaults).
  IF v_target.followups_enabled AND v_deal.nurture_enabled THEN
    SELECT pr.early_days INTO v_early
    FROM public.pipeline_nurture_prefs pr
    WHERE pr.pipeline_id = p_to_pipeline_id;
    SELECT GREATEST(d.last_activity_at + MAKE_INTERVAL(days => COALESCE(v_early, 14)), p_now + INTERVAL '1 day')
    INTO v_next
    FROM public.deals d
    WHERE d.id = p_deal_id;
  END IF;
  PERFORM set_config('app.crm_keep_updated_at', 'on', TRUE);
  UPDATE public.deals d
  SET next_nurture_at = v_next
  WHERE d.id = p_deal_id AND d.next_nurture_at IS DISTINCT FROM v_next;
  PERFORM set_config('app.crm_keep_updated_at', COALESCE(v_keep, ''), TRUE);

  -- The drafts waiting on the deal were written for the pipeline it left: never sent as they are.
  WITH waiting AS (
    SELECT t.id,
           COALESCE(NULLIF(BTRIM(t.body), ''), NULLIF(BTRIM(t.pre_generated_copy), '')) AS text,
           (t.task_type::TEXT IN ('nurture_reminder', 'review_reply')
             AND t.status::TEXT = 'pending'
             AND NULLIF(t.metadata->>'ai_original_copy', '') IS NULL
             AND v_target.followups_enabled AND v_deal.nurture_enabled) AS rewrite
    FROM public.tasks t
    WHERE t.organization_id = p_organization_id
      AND t.deal_id = p_deal_id
      AND t.status::TEXT IN ('pending', 'in_progress', 'scheduled', 'in_review')
      AND (t.task_type::TEXT IN ('nurture_reminder', 'manual_outreach', 'linkedin_connect')
           OR (t.task_type::TEXT = 'review_reply' AND t.metadata->>'source' = 'deal_nurture'))
  ), marked AS (
    UPDATE public.tasks t
    SET metadata = (COALESCE(t.metadata, '{}'::JSONB) - 'refreshed_reason' - 'refreshed_at' - 'goal_rewrite_attempts')
          || JSONB_BUILD_OBJECT(
               'stale_reason', 'pipeline_moved',
               'stale_at', TO_CHAR(NOW() AT TIME ZONE 'UTC', 'YYYY-MM-DD"T"HH24:MI:SS.US"Z"'),
               'stale_rewrite', w.rewrite,
               'moved_draft_text', LEFT(w.text, 8000),
               'moved_from_pipeline_id', p_from_pipeline_id),
        updated_at = NOW()
    FROM waiting w
    WHERE t.id = w.id AND w.text IS NOT NULL
    RETURNING w.rewrite
  )
  SELECT COUNT(*), COUNT(*) FILTER (WHERE rewrite) INTO v_marked, v_to_rewrite FROM marked;

  -- Pushed like any edit of a person: one outbox row per open connection that holds the deal.
  FOR v_link IN SELECT * FROM public.crm_open_deal_links(p_organization_id, p_deal_id) LOOP
    v_pushed := v_pushed + COALESCE((public.crm_outbox_add(
      p_organization_id, v_link.connection_id,
      JSONB_BUILD_ARRAY(JSONB_BUILD_OBJECT('object', 'deal', 'sellton_id', p_deal_id, 'operation', 'update',
                                           'fields', JSONB_BUILD_ARRAY('pipeline_id', 'pipeline_stage_id')))
    )->>'added')::INTEGER, 0);
  END LOOP;

  PERFORM set_config('app.crm_actor', COALESCE(v_old_actor, ''), TRUE);
  PERFORM set_config('app.crm_actor_user_id', COALESCE(v_old_actor_user, ''), TRUE);
  PERFORM set_config('app.crm_contact_id', COALESCE(v_old_contact, ''), TRUE);

  RETURN JSONB_BUILD_OBJECT(
    'deal_id', p_deal_id,
    'from_pipeline_id', p_from_pipeline_id,
    'to_pipeline_id', p_to_pipeline_id,
    'from_stage_id', v_from_stage_id,
    'to_stage_id', v_stage.id,
    'from_stage', v_from_stage,
    'to_stage', v_deal.stage,
    'next_nurture_at', v_next,
    'drafts_marked', v_marked,
    'drafts_to_rewrite', v_to_rewrite,
    'pushes_queued', v_pushed
  );
END;
$$;

COMMENT ON FUNCTION public.move_crm_deal_to_pipeline(TEXT, UUID, TEXT, UUID, UUID, UUID, BOOLEAN, TIMESTAMPTZ) IS
  '512 (CRM C1, F4): a person moves one open deal to another active pipeline; stage by meaning or chosen, next follow-up from the target, waiting drafts marked pipeline_moved, a linked deal only inside its connection and pushed.';
COMMENT ON FUNCTION public.crm_open_deal_links(TEXT, UUID) IS
  '512 (CRM C1): the open CRM connections that hold a link of this deal.';
COMMENT ON FUNCTION public.crm_linked_to_connection(TEXT, UUID, TEXT, UUID) IS
  '512 (CRM C1): whether a Sellton record is linked to one connection (no tombstone, not deleted there).';

REVOKE ALL ON FUNCTION public.crm_open_deal_links(TEXT, UUID) FROM PUBLIC, anon, authenticated;
REVOKE ALL ON FUNCTION public.crm_linked_to_connection(TEXT, UUID, TEXT, UUID) FROM PUBLIC, anon, authenticated;
REVOKE ALL ON FUNCTION public.move_crm_deal_to_pipeline(TEXT, UUID, TEXT, UUID, UUID, UUID, BOOLEAN, TIMESTAMPTZ)
  FROM PUBLIC, anon, authenticated;
GRANT EXECUTE ON FUNCTION public.crm_open_deal_links(TEXT, UUID) TO service_role;
GRANT EXECUTE ON FUNCTION public.crm_linked_to_connection(TEXT, UUID, TEXT, UUID) TO service_role;
GRANT EXECUTE ON FUNCTION public.move_crm_deal_to_pipeline(TEXT, UUID, TEXT, UUID, UUID, UUID, BOOLEAN, TIMESTAMPTZ)
  TO service_role;
