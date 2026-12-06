-- ============================================================
-- Migration: 478_crm-expected-close-activity
-- Date:      2026-12-02
-- Purpose:   CRM build, a fix found by lane W in W-9 (selltonai#1059): nothing wrote an expected_close_change
--            activity, so crm_deal_report's expected_close_changes (470) was always empty.
--              1. Activity type expected_close_change (contract section 4 said "not added").
--              2. update_crm_deal (473's four-argument body, the last one) writes one expected_close_change row when
--                 the change moves expected_close_date: metadata {from, to} as dates (null when unset), title
--                 "Expected close date changed", actor from app.crm_actor as the other rows; bumps_last_activity
--                 false, so updated_at and last_activity_at move exactly as before (the deal UPDATE is unchanged).
--                 The five-argument wrapper (473) calls this one and needs no change.
--            The other report fix W named (value_changes currency) needs no change: value_changes reads amount_change
--            rows, which 349's audit trigger writes with from_currency and to_currency for every amount or currency
--            change, also the line sum of set_crm_deal_lines (the deals UPDATE of amount fires it). The 'currency'
--            key at 473's lines_change row is on a row the report does not read. The suite proves it.
-- Projects:  selltonai-database/supabase (owner); selltonai (W-9, the deal report) reads it.
-- Contract:  Additive: one activity type, one more activity row per expected close change. Same signature.
-- Depends:   349, 456, 459, 460, 464, 473 (update_crm_deal), 486 (the type list as 473 left it), 470 (reader).
-- Rollback:  rollback/478_crm-expected-close-activity.rollback.sql
-- ============================================================

SET LOCAL lock_timeout = '10s';

-- 1. Activity types (473's list plus expected_close_change) ---------------------------------------------------------------------
ALTER TABLE public.deal_activities
  DROP CONSTRAINT IF EXISTS deal_activities_type_check_v10_next;

ALTER TABLE public.deal_activities
  ADD CONSTRAINT deal_activities_type_check_v10_next CHECK (
    activity_type IN (
      'deal_created', 'stage_change', 'amount_change', 'owner_change',
      'nurture_change', 'snooze_change', 'note', 'email_in', 'email_out',
      'linkedin_in', 'linkedin_out', 'task_created', 'task_completed',
      'sequence_stopped', 'linkedin_connected', 'decision', 'signal',
      'aged_close', 'call_connected', 'reply_no', 'pipeline_move', 'file_added',
      'lines_change', 'people_change', 'labels_change', 'expected_close_change'
    )
  ) NOT VALID;

ALTER TABLE public.deal_activities
  VALIDATE CONSTRAINT deal_activities_type_check_v10_next;

ALTER TABLE public.deal_activities
  DROP CONSTRAINT IF EXISTS deal_activities_type_check;

ALTER TABLE public.deal_activities
  RENAME CONSTRAINT deal_activities_type_check_v10_next TO deal_activities_type_check;

-- 2. update_crm_deal: 473's body plus the expected_close_change row (marked "478") ---------------------------------
CREATE OR REPLACE FUNCTION public.update_crm_deal(
  p_deal_id UUID,
  p_organization_id TEXT,
  p_actor_user_id TEXT,
  p_changes JSONB
)
RETURNS public.deals
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = public, pg_temp
AS $$
DECLARE
  v_deal public.deals;
  v_previous_stage TEXT;
  v_primary_contact_id UUID;
  v_closing BOOLEAN := FALSE;
  v_reason public.close_reasons;
  v_reason_code TEXT;
  v_reason_text TEXT;
  v_competitor TEXT;
  -- 473: the board's move to a stage of the deal's own pipeline.
  v_stage public.pipeline_stages;
  v_target_stage TEXT;
  v_previous_stage_id UUID;
  -- 478: the expected close date before the change.
  v_previous_expected_close DATE;
BEGIN
  IF p_changes IS NULL OR JSONB_TYPEOF(p_changes) <> 'object' OR p_changes = '{}'::JSONB THEN
    RAISE EXCEPTION 'Deal changes must be a non-empty JSON object'
      USING ERRCODE = '22023';
  END IF;

  IF p_changes - ARRAY[
    'name',
    'stage',
    'amount',
    'currency',
    'owner_user_id',
    'primary_contact_id',
    'nurture_enabled',
    'close_reason_code',
    'close_reason_text',
    'close_competitor',
    'expected_close_date',
    'pipeline_stage_id'
  ] <> '{}'::JSONB THEN
    RAISE EXCEPTION 'Deal changes contain unsupported fields'
      USING ERRCODE = '22023';
  END IF;

  SELECT *
  INTO v_deal
  FROM public.deals
  WHERE id = p_deal_id
    AND organization_id = p_organization_id
  FOR UPDATE;

  IF NOT FOUND THEN
    RAISE EXCEPTION 'Deal not found'
      USING ERRCODE = 'P0002';
  END IF;

  v_previous_stage := v_deal.stage;
  v_previous_stage_id := v_deal.pipeline_stage_id;
  v_previous_expected_close := v_deal.expected_close_date;

  IF p_changes ? 'name' AND NULLIF(BTRIM(p_changes->>'name'), '') IS NULL THEN
    RAISE EXCEPTION 'Deal name cannot be empty'
      USING ERRCODE = '22023';
  END IF;

  IF p_changes ? 'stage' AND COALESCE(p_changes->>'stage', '') NOT IN (
    'LEAD',
    'MEETING_REQUESTED',
    'MEETING_BOOKED',
    'PRESENTATION',
    'NEGOTIATION',
    'AGREEMENT',
    'WON',
    'LOST'
  ) THEN
    RAISE EXCEPTION 'Unsupported deal stage'
      USING ERRCODE = '22023';
  END IF;

  -- 473: pipeline_stage_id moves the deal to a stage of its own pipeline (the board, W-6b); Won and Lost stay through
  -- 'stage' with a close reason. deals.stage follows the stage's meaning (trigger trg_crm_deal_pipeline_sync, 460).
  IF p_changes ? 'pipeline_stage_id' THEN
    IF p_changes ? 'stage' THEN
      RAISE EXCEPTION 'Give either stage or pipeline_stage_id, not both'
        USING ERRCODE = '22023', DETAIL = 'stage_and_pipeline_stage';
    END IF;

    IF JSONB_TYPEOF(p_changes->'pipeline_stage_id') IS DISTINCT FROM 'string'
      OR (p_changes->>'pipeline_stage_id') !~* '^[0-9a-f]{8}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{12}$' THEN
      RAISE EXCEPTION 'pipeline_stage_id must be a stage id'
        USING ERRCODE = '22023', DETAIL = 'pipeline_stage_invalid';
    END IF;

    SELECT *
    INTO v_stage
    FROM public.pipeline_stages s
    WHERE s.id = (p_changes->>'pipeline_stage_id')::UUID
      AND s.pipeline_id = v_deal.pipeline_id
      AND s.organization_id = p_organization_id;

    IF NOT FOUND THEN
      RAISE EXCEPTION 'Stage is not in the deal''s pipeline'
        USING ERRCODE = '23514', DETAIL = 'stage_other_pipeline',
              HINT = JSONB_BUILD_OBJECT('pipeline_id', v_deal.pipeline_id,
                                        'stage_id', p_changes->>'pipeline_stage_id')::TEXT;
    END IF;

    v_target_stage := public.crm_meaning_stage(v_stage.meaning);
  END IF;

  -- 460: any three-letter code (contract 5.3).
  IF p_changes ? 'currency' AND COALESCE(p_changes->>'currency', '') !~ '^[A-Z]{3}$' THEN
    RAISE EXCEPTION 'Unsupported deal currency'
      USING ERRCODE = '22023';
  END IF;

  IF p_changes ? 'amount'
    AND p_changes->'amount' <> 'null'::JSONB
    AND (p_changes->>'amount')::NUMERIC < 0 THEN
    RAISE EXCEPTION 'Deal amount cannot be negative'
      USING ERRCODE = '22023';
  END IF;

  -- 456: a close to WON or LOST carries an active owner reason of that outcome (C3); text and competitor optional (C5).
  v_closing := p_changes ? 'stage'
    AND p_changes->>'stage' IN ('WON', 'LOST')
    AND p_changes->>'stage' IS DISTINCT FROM v_deal.stage;

  IF NOT v_closing AND p_changes ?| ARRAY['close_reason_code', 'close_reason_text', 'close_competitor'] THEN
    RAISE EXCEPTION 'A close reason requires a close to Won or Lost'
      USING ERRCODE = '22023', DETAIL = 'close_reason_without_close';
  END IF;

  IF v_closing THEN
    v_reason_code := NULLIF(BTRIM(p_changes->>'close_reason_code'), '');
    v_reason_text := NULLIF(BTRIM(p_changes->>'close_reason_text'), '');
    v_competitor := NULLIF(BTRIM(p_changes->>'close_competitor'), '');

    IF v_reason_code IS NULL THEN
      RAISE EXCEPTION 'A close reason is required'
        USING ERRCODE = '23514', DETAIL = 'close_reason_required';
    END IF;

    PERFORM public.ensure_crm_close_reasons(p_organization_id);

    SELECT *
    INTO v_reason
    FROM public.close_reasons r
    WHERE r.organization_id = p_organization_id
      AND r.outcome = LOWER(p_changes->>'stage')
      AND r.code = v_reason_code
      AND r.is_active
      AND NOT r.is_system;

    IF NOT FOUND THEN
      RAISE EXCEPTION 'Unknown close reason'
        USING ERRCODE = '22023', DETAIL = 'close_reason_unknown';
    END IF;

    IF v_reason_text IS NOT NULL AND LENGTH(v_reason_text) > 2000 THEN
      RAISE EXCEPTION 'Close reason text cannot exceed 2000 characters'
        USING ERRCODE = '22023';
    END IF;

    IF v_competitor IS NOT NULL AND LENGTH(v_competitor) > 200 THEN
      RAISE EXCEPTION 'Competitor name cannot exceed 200 characters'
        USING ERRCODE = '22023';
    END IF;
  END IF;

  IF p_changes ? 'primary_contact_id' AND p_changes->'primary_contact_id' <> 'null'::JSONB THEN
    v_primary_contact_id := (p_changes->>'primary_contact_id')::UUID;

    IF NOT EXISTS (
      SELECT 1
      FROM public.company_contacts cc
      WHERE cc.contact_id = v_primary_contact_id
        AND cc.company_id = v_deal.company_id
        AND cc.organization_id = p_organization_id
    ) THEN
      RAISE EXCEPTION 'Primary contact is not linked to the deal company'
        USING ERRCODE = '23514';
    END IF;
  END IF;

  IF p_changes ? 'owner_user_id'
    AND p_changes->'owner_user_id' <> 'null'::JSONB
    AND NULLIF(p_changes->>'owner_user_id', '') IS NOT NULL
    AND NOT EXISTS (
      SELECT 1
      FROM public.user_organizations uo
      WHERE uo.organization_id = p_organization_id
        AND uo.user_id = p_changes->>'owner_user_id'
    ) THEN
    RAISE EXCEPTION 'Deal owner is not an organization member'
      USING ERRCODE = '23514';
  END IF;

  IF p_actor_user_id IS NOT NULL AND NOT EXISTS (
    SELECT 1
    FROM public.user_organizations uo
    WHERE uo.organization_id = p_organization_id
      AND uo.user_id = p_actor_user_id
  ) THEN
    RAISE EXCEPTION 'Deal actor is not an organization member'
      USING ERRCODE = '23514';
  END IF;

  PERFORM set_config('app.crm_actor', 'user', TRUE);
  PERFORM set_config('app.crm_actor_user_id', COALESCE(p_actor_user_id, ''), TRUE);
  PERFORM set_config('app.crm_contact_id', '', TRUE);

  UPDATE public.deals
  SET name = CASE
        WHEN p_changes ? 'name' THEN BTRIM(p_changes->>'name')
        ELSE name
      END,
      stage = CASE
        WHEN p_changes ? 'stage' THEN p_changes->>'stage'
        WHEN v_target_stage IS NOT NULL THEN v_target_stage
        ELSE stage
      END,
      pipeline_stage_id = CASE
        WHEN v_target_stage IS NOT NULL THEN v_stage.id
        ELSE pipeline_stage_id
      END,
      -- 473: a move between two stages of one meaning keeps deals.stage, so trg_prepare_crm_deal_update does not
      -- stamp the time; the board orders by it.
      stage_updated_at = CASE
        WHEN v_target_stage IS NOT NULL AND v_stage.id IS DISTINCT FROM pipeline_stage_id THEN NOW()
        ELSE stage_updated_at
      END,
      amount = CASE
        WHEN p_changes ? 'amount' THEN (p_changes->>'amount')::NUMERIC
        ELSE amount
      END,
      currency = CASE
        WHEN p_changes ? 'currency' THEN p_changes->>'currency'
        ELSE currency
      END,
      owner_user_id = CASE
        WHEN p_changes ? 'owner_user_id' THEN NULLIF(p_changes->>'owner_user_id', '')
        ELSE owner_user_id
      END,
      primary_contact_id = CASE
        WHEN p_changes ? 'primary_contact_id' THEN (p_changes->>'primary_contact_id')::UUID
        ELSE primary_contact_id
      END,
      nurture_enabled = CASE
        WHEN p_changes ? 'nurture_enabled' THEN (p_changes->>'nurture_enabled')::BOOLEAN
        ELSE nurture_enabled
      END,
      expected_close_date = CASE
        WHEN p_changes ? 'expected_close_date' THEN (p_changes->>'expected_close_date')::DATE
        ELSE expected_close_date
      END,
      close_reason_code = CASE WHEN v_closing THEN v_reason.code ELSE close_reason_code END,
      close_reason_id = CASE WHEN v_closing THEN v_reason.id ELSE close_reason_id END,
      close_reason_text = CASE WHEN v_closing THEN v_reason_text ELSE close_reason_text END,
      close_competitor = CASE WHEN v_closing THEN v_competitor ELSE close_competitor END,
      close_contact_id = CASE WHEN v_closing THEN NULL ELSE close_contact_id END,
      closed_by = CASE WHEN v_closing THEN 'owner' ELSE closed_by END
  WHERE id = p_deal_id
    AND organization_id = p_organization_id
  RETURNING * INTO v_deal;

  -- 456: the reason on the close's stage_change row, next to from and to.
  IF v_closing THEN
    UPDATE public.deal_activities activity
    SET metadata = activity.metadata || JSONB_STRIP_NULLS(JSONB_BUILD_OBJECT(
      'close_reason_code', v_reason.code,
      'close_reason_label', v_reason.label,
      'close_reason_text', v_reason_text,
      'close_competitor', v_competitor,
      'closed_by', 'owner'
    ))
    WHERE activity.id = (
      SELECT candidate.id
      FROM public.deal_activities candidate
      WHERE candidate.deal_id = p_deal_id
        AND candidate.organization_id = p_organization_id
        AND candidate.activity_type = 'stage_change'
        AND candidate.metadata->>'from' = v_previous_stage
        AND candidate.metadata->>'to' = v_deal.stage
      ORDER BY candidate.created_at DESC, candidate.id DESC
      LIMIT 1
    );
  END IF;

  -- 473: the stage ids on the move's stage_change row (a move between two stages of one meaning changes no
  -- deals.stage, so 349's audit writes no row and none is added: reports and the stage path read meanings).
  IF v_target_stage IS NOT NULL
    AND v_deal.stage IS DISTINCT FROM v_previous_stage
    AND v_deal.pipeline_stage_id IS DISTINCT FROM v_previous_stage_id THEN
    UPDATE public.deal_activities activity
    SET metadata = activity.metadata || JSONB_STRIP_NULLS(JSONB_BUILD_OBJECT(
      'from_stage_id', v_previous_stage_id,
      'to_stage_id', v_deal.pipeline_stage_id
    ))
    WHERE activity.id = (
      SELECT candidate.id
      FROM public.deal_activities candidate
      WHERE candidate.deal_id = p_deal_id
        AND candidate.organization_id = p_organization_id
        AND candidate.activity_type = 'stage_change'
        AND candidate.metadata->>'from' = v_previous_stage
        AND candidate.metadata->>'to' = v_deal.stage
      ORDER BY candidate.created_at DESC, candidate.id DESC
      LIMIT 1
    );
  END IF;

  -- 478: one timeline row when the expected close date changed (the report's expected_close_changes read it).
  -- Not a touch: bumps_last_activity false, so the deal's updated_at and last_activity_at are as before.
  IF v_deal.expected_close_date IS DISTINCT FROM v_previous_expected_close THEN
    INSERT INTO public.deal_activities (
      deal_id, organization_id, activity_type, actor, actor_user_id, contact_id, title, metadata, bumps_last_activity
    ) VALUES (
      p_deal_id, p_organization_id, 'expected_close_change',
      COALESCE(NULLIF(current_setting('app.crm_actor', TRUE), ''), 'system'),
      NULLIF(current_setting('app.crm_actor_user_id', TRUE), ''), NULL, 'Expected close date changed',
      JSONB_BUILD_OBJECT('from', v_previous_expected_close, 'to', v_deal.expected_close_date),
      FALSE
    );
  END IF;

  RETURN v_deal;
END;
$$;

REVOKE ALL ON FUNCTION public.update_crm_deal(UUID, TEXT, TEXT, JSONB) FROM PUBLIC, anon, authenticated;
GRANT EXECUTE ON FUNCTION public.update_crm_deal(UUID, TEXT, TEXT, JSONB) TO service_role;
