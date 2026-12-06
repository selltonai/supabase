-- ============================================================
-- Migration: 473_crm-board-writes
-- Date:      2026-12-02
-- Purpose:   CRM build DB-7b, the board's writes (A to Z plan 9.5 and 10.4 W-6; contract 5.7; lane W's W-6b waits
--            on it).
--              1. update_crm_deal (both signatures) accepts pipeline_stage_id: a stage of the deal's own pipeline
--                 (any of its open stages; Won and Lost stay through 'stage' with a close reason). Another
--                 pipeline's stage, another workspace's or an unknown id: 23514 DETAIL stage_other_pipeline, HINT
--                 {pipeline_id, stage_id}. With 'stage' in the same call: 22023 stage_and_pipeline_stage. Not a
--                 uuid string: 22023 pipeline_stage_invalid. deals.stage follows the stage's meaning (460's trigger);
--                 the stage_change row of a move that changes the meaning carries from_stage_id and to_stage_id; a
--                 move between two stages of one meaning writes no row (reports and the stage path read meanings,
--                 467, 469) and stamps stage_updated_at. Otherwise 460's body unchanged.
--              2. crm_board_columns(org, pipeline, owner, campaign, search, status): one row per board column and
--                 currency (column_key = pipeline_stage_id, or WON or LOST), deal_count and amount_sum, from one
--                 grouped read through idx_deals_board (460). The filters are those of GET /api/deals.
--              3. set_crm_deal_lines, set_crm_deal_people, set_crm_deal_labels(org, deal, actor, rows jsonb)
--                 replace the deal's set, write one deal activity when the set changed (lines_change,
--                 people_change, labels_change), return the set as JSON. Workspace scope by 460's child-scope
--                 trigger and checks of their own that name the row (HINT {index}).
--              4. Activity types lines_change, people_change, labels_change (486's list plus three; contract
--                 section 4 named them for 459 or 460, which never added them).
--              5. sum_crm_deal_lines (460) skips while app.crm_lines_bulk = on, so set_crm_deal_lines sums once
--                 (one amount_change row instead of one per line).
-- Projects:  selltonai-database/supabase (owner); selltonai (W-6b: the board move, column sums, the drawer's lines,
--            people and labels) calls these with the service role.
-- Contract:  Additive: one more key on update_crm_deal, four new functions (two helpers), three more activity types.
--            Every call of update_crm_deal that worked before answers as before.
-- Depends:   349, 456, 459, 460 (update_crm_deal, sum_crm_deal_lines, triggers, idx_deals_board), 464, 486 (activity
--            type list).
-- Rollback:  rollback/473_crm-board-writes.rollback.sql
-- ============================================================

SET LOCAL lock_timeout = '10s';

-- 4. Activity types (486's list plus three) ---------------------------------------------------------------------
ALTER TABLE public.deal_activities
  DROP CONSTRAINT IF EXISTS deal_activities_type_check_v9_next;

ALTER TABLE public.deal_activities
  ADD CONSTRAINT deal_activities_type_check_v9_next CHECK (
    activity_type IN (
      'deal_created', 'stage_change', 'amount_change', 'owner_change',
      'nurture_change', 'snooze_change', 'note', 'email_in', 'email_out',
      'linkedin_in', 'linkedin_out', 'task_created', 'task_completed',
      'sequence_stopped', 'linkedin_connected', 'decision', 'signal',
      'aged_close', 'call_connected', 'reply_no', 'pipeline_move', 'file_added',
      'lines_change', 'people_change', 'labels_change'
    )
  ) NOT VALID;

ALTER TABLE public.deal_activities
  VALIDATE CONSTRAINT deal_activities_type_check_v9_next;

ALTER TABLE public.deal_activities
  DROP CONSTRAINT IF EXISTS deal_activities_type_check;

ALTER TABLE public.deal_activities
  RENAME CONSTRAINT deal_activities_type_check_v9_next TO deal_activities_type_check;

-- 1. update_crm_deal (460's body plus pipeline_stage_id, marked "473"; the five-argument form of 367 calls it) ---------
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

  RETURN v_deal;
END;
$$;

REVOKE ALL ON FUNCTION public.update_crm_deal(UUID, TEXT, TEXT, JSONB) FROM PUBLIC, anon, authenticated;
GRANT EXECUTE ON FUNCTION public.update_crm_deal(UUID, TEXT, TEXT, JSONB) TO service_role;

-- 1b. update_crm_deal with a reason (367's body; the reason may come with pipeline_stage_id) ----------------------
CREATE OR REPLACE FUNCTION public.update_crm_deal(
  p_deal_id UUID,
  p_organization_id TEXT,
  p_actor_user_id TEXT,
  p_changes JSONB,
  p_reason TEXT
)
RETURNS public.deals
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = public, pg_temp
AS $$
DECLARE
  v_previous_stage TEXT;
  v_deal public.deals;
  v_reason TEXT := NULLIF(BTRIM(p_reason), '');
BEGIN
  IF v_reason IS NOT NULL AND LENGTH(v_reason) > 2000 THEN
    RAISE EXCEPTION 'Deal stage reason cannot exceed 2000 characters'
      USING ERRCODE = '22023';
  END IF;

  -- 473: a board move by pipeline_stage_id may carry the reason too (stored when deals.stage changes, as before).
  IF v_reason IS NOT NULL AND NOT COALESCE(p_changes ?| ARRAY['stage', 'pipeline_stage_id'], FALSE) THEN
    RAISE EXCEPTION 'A deal stage reason requires a stage change'
      USING ERRCODE = '22023';
  END IF;

  SELECT d.stage
  INTO v_previous_stage
  FROM public.deals d
  WHERE d.id = p_deal_id
    AND d.organization_id = p_organization_id
  FOR UPDATE;

  IF NOT FOUND THEN
    RAISE EXCEPTION 'Deal not found' USING ERRCODE = 'P0002';
  END IF;

  SELECT *
  INTO v_deal
  FROM public.update_crm_deal(p_deal_id, p_organization_id, p_actor_user_id, p_changes);

  IF v_reason IS NOT NULL AND v_deal.stage IS DISTINCT FROM v_previous_stage THEN
    UPDATE public.deal_activities activity
    SET metadata = activity.metadata || JSONB_BUILD_OBJECT('reason', v_reason)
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

  RETURN v_deal;
END;
$$;

REVOKE ALL ON FUNCTION public.update_crm_deal(UUID, TEXT, TEXT, JSONB, TEXT) FROM PUBLIC, anon, authenticated;
GRANT EXECUTE ON FUNCTION public.update_crm_deal(UUID, TEXT, TEXT, JSONB, TEXT) TO service_role;

-- 5. The lines' amount once per set (460's body plus the bulk switch) ------------------------------------------------
CREATE OR REPLACE FUNCTION public.sum_crm_deal_lines()
RETURNS TRIGGER
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = public, pg_temp
AS $$
DECLARE
  v_deal_id UUID := CASE WHEN TG_OP = 'DELETE' THEN OLD.deal_id ELSE NEW.deal_id END;
  v_count INTEGER;
  v_sum NUMERIC(14, 2);
BEGIN
  -- 473: set_crm_deal_lines sums once after the whole set is written.
  IF COALESCE(current_setting('app.crm_lines_bulk', TRUE), '') = 'on' THEN
    RETURN NULL;
  END IF;

  SELECT COUNT(*), ROUND(COALESCE(SUM(l.quantity * l.unit_price * (1 - l.discount_percent / 100)), 0), 2)
  INTO v_count, v_sum
  FROM public.deal_lines l
  WHERE l.deal_id = v_deal_id;

  -- With no line left the amount stays as it was (typed by hand, contract 5.4).
  IF v_count > 0 THEN
    UPDATE public.deals SET amount = v_sum WHERE id = v_deal_id AND amount IS DISTINCT FROM v_sum;
  END IF;
  RETURN NULL;
END;
$$;
REVOKE ALL ON FUNCTION public.sum_crm_deal_lines() FROM PUBLIC, anon, authenticated;

-- 3. The deal's sets ------------------------------------------------------------------------------------------------
-- Shared start of the three set functions: the rows are a JSON array of at most p_max (22023 <kind>_invalid HINT
-- {field: rows | count}), the actor is a member (23514 actor_other_workspace), the deal is in the workspace (P0002
-- deal_not_found) and locked, and the timeline actor is set for the audit rows (349).
CREATE OR REPLACE FUNCTION public.crm_lock_deal_for_set(
  p_organization_id TEXT,
  p_deal_id UUID,
  p_actor_user_id TEXT,
  p_rows JSONB,
  p_kind TEXT,
  p_max INTEGER
)
RETURNS public.deals
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = public, pg_temp
AS $$
DECLARE
  v_deal public.deals;
  v_actor TEXT := NULLIF(BTRIM(COALESCE(p_actor_user_id, '')), '');
BEGIN
  IF NULLIF(BTRIM(COALESCE(p_organization_id, '')), '') IS NULL OR p_deal_id IS NULL THEN
    RAISE EXCEPTION 'Workspace and deal are required' USING ERRCODE = '22023', DETAIL = 'input_missing';
  END IF;

  IF p_rows IS NULL OR JSONB_TYPEOF(p_rows) <> 'array' THEN
    RAISE EXCEPTION 'The rows must be a JSON array'
      USING ERRCODE = '22023', DETAIL = p_kind || '_invalid', HINT = JSONB_BUILD_OBJECT('field', 'rows')::TEXT;
  END IF;

  IF JSONB_ARRAY_LENGTH(p_rows) > p_max THEN
    RAISE EXCEPTION 'Too many rows'
      USING ERRCODE = '22023', DETAIL = p_kind || '_invalid',
            HINT = JSONB_BUILD_OBJECT('field', 'count', 'max', p_max)::TEXT;
  END IF;

  IF v_actor IS NOT NULL AND NOT EXISTS (
    SELECT 1 FROM public.user_organizations uo WHERE uo.organization_id = p_organization_id AND uo.user_id = v_actor
  ) THEN
    RAISE EXCEPTION 'The actor is not a member of this workspace'
      USING ERRCODE = '23514', DETAIL = 'actor_other_workspace';
  END IF;

  SELECT * INTO v_deal
  FROM public.deals d
  WHERE d.id = p_deal_id AND d.organization_id = p_organization_id
  FOR UPDATE;

  IF NOT FOUND THEN
    RAISE EXCEPTION 'Deal not found' USING ERRCODE = 'P0002', DETAIL = 'deal_not_found';
  END IF;

  PERFORM set_config('app.crm_actor', CASE WHEN v_actor IS NULL THEN 'system' ELSE 'user' END, TRUE);
  PERFORM set_config('app.crm_actor_user_id', COALESCE(v_actor, ''), TRUE);
  PERFORM set_config('app.crm_contact_id', '', TRUE);
  RETURN v_deal;
END;
$$;

CREATE OR REPLACE FUNCTION public.crm_is_uuid_text(p_value JSONB)
RETURNS BOOLEAN
LANGUAGE sql
IMMUTABLE
AS $$
  SELECT COALESCE(JSONB_TYPEOF(p_value) = 'string'
     AND (p_value #>> '{}') ~* '^[0-9a-f]{8}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{12}$', FALSE);
$$;

-- set_crm_deal_lines: rows [{offer_id?, name?, quantity?, unit_price?, discount_percent?}] in order (position = the
-- array index; 'id' and 'position', as read back, are ignored: the set is written anew). An offer gives its name, and its
-- price when it has one in the deal's currency (or with no currency); otherwise unit_price is required. Up to 100
-- lines. With lines the deal's amount is their sum (one amount_change row); with none it stays as typed (460).
-- Refusals: 22023 lines_invalid HINT {index, field}; 23514 offer_other_workspace HINT {index}. Returns
-- {deal_id, changed, amount, currency, lines: [{id, offer_id, name, quantity, unit_price, discount_percent, position}]}.
CREATE OR REPLACE FUNCTION public.set_crm_deal_lines(
  p_organization_id TEXT,
  p_deal_id UUID,
  p_actor_user_id TEXT,
  p_rows JSONB
)
RETURNS JSONB
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = public, pg_temp
AS $$
DECLARE
  v_deal public.deals;
  v_row JSONB;
  v_index INTEGER := 0;
  v_offer public.offers;
  v_name TEXT;
  v_quantity NUMERIC;
  v_price NUMERIC;
  v_discount NUMERIC;
  v_new JSONB := '[]'::JSONB;
  v_old JSONB;
  v_old_count INTEGER;
  v_old_amount NUMERIC;
  v_count INTEGER;
  v_sum NUMERIC(14, 2);
  v_changed BOOLEAN;
BEGIN
  v_deal := public.crm_lock_deal_for_set(p_organization_id, p_deal_id, p_actor_user_id, p_rows, 'lines', 100);
  v_old_amount := v_deal.amount;

  FOR v_row IN SELECT value FROM JSONB_ARRAY_ELEMENTS(p_rows) LOOP
    IF JSONB_TYPEOF(v_row) <> 'object' THEN
      RAISE EXCEPTION 'A line must be an object' USING ERRCODE = '22023', DETAIL = 'lines_invalid',
        HINT = JSONB_BUILD_OBJECT('index', v_index, 'field', 'row')::TEXT;
    END IF;
    IF v_row - ARRAY['id', 'position', 'offer_id', 'name', 'quantity', 'unit_price', 'discount_percent'] <> '{}'::JSONB THEN
      RAISE EXCEPTION 'A line has an unknown field' USING ERRCODE = '22023', DETAIL = 'lines_invalid',
        HINT = JSONB_BUILD_OBJECT('index', v_index, 'field', 'key')::TEXT;
    END IF;

    v_offer := NULL;
    IF v_row ? 'offer_id' AND v_row->'offer_id' <> 'null'::JSONB THEN
      IF NOT public.crm_is_uuid_text(v_row->'offer_id') THEN
        RAISE EXCEPTION 'offer_id must be an offer id' USING ERRCODE = '22023', DETAIL = 'lines_invalid',
          HINT = JSONB_BUILD_OBJECT('index', v_index, 'field', 'offer_id')::TEXT;
      END IF;
      SELECT * INTO v_offer FROM public.offers o
      WHERE o.id = (v_row->>'offer_id')::UUID AND o.organization_id = p_organization_id;
      IF NOT FOUND THEN
        RAISE EXCEPTION 'Offer is not in this workspace' USING ERRCODE = '23514', DETAIL = 'offer_other_workspace',
          HINT = JSONB_BUILD_OBJECT('index', v_index)::TEXT;
      END IF;
    END IF;

    IF v_row ? 'name' AND v_row->'name' <> 'null'::JSONB AND JSONB_TYPEOF(v_row->'name') <> 'string' THEN
      v_name := NULL;
    ELSE
      v_name := COALESCE(NULLIF(BTRIM(v_row->>'name'), ''), v_offer.name);
    END IF;
    IF v_name IS NULL OR LENGTH(v_name) > 200 THEN
      RAISE EXCEPTION 'A line needs a name of 1 to 200 characters' USING ERRCODE = '22023', DETAIL = 'lines_invalid',
        HINT = JSONB_BUILD_OBJECT('index', v_index, 'field', 'name')::TEXT;
    END IF;

    IF NOT (v_row ? 'quantity') OR v_row->'quantity' = 'null'::JSONB THEN
      v_quantity := 1;
    ELSIF JSONB_TYPEOF(v_row->'quantity') = 'number' AND (v_row->>'quantity')::NUMERIC > 0
          AND (v_row->>'quantity')::NUMERIC < 100000000000 THEN
      v_quantity := ROUND((v_row->>'quantity')::NUMERIC, 3);
    ELSE
      RAISE EXCEPTION 'quantity must be a number above 0' USING ERRCODE = '22023', DETAIL = 'lines_invalid',
        HINT = JSONB_BUILD_OBJECT('index', v_index, 'field', 'quantity')::TEXT;
    END IF;
    IF v_quantity <= 0 THEN
      RAISE EXCEPTION 'quantity must be a number above 0' USING ERRCODE = '22023', DETAIL = 'lines_invalid',
        HINT = JSONB_BUILD_OBJECT('index', v_index, 'field', 'quantity')::TEXT;
    END IF;

    IF NOT (v_row ? 'unit_price') OR v_row->'unit_price' = 'null'::JSONB THEN
      IF v_offer.id IS NOT NULL AND v_offer.price IS NOT NULL
         AND (v_offer.currency IS NULL OR v_offer.currency = v_deal.currency) THEN
        v_price := v_offer.price;
      ELSE
        RAISE EXCEPTION 'unit_price is required' USING ERRCODE = '22023', DETAIL = 'lines_invalid',
          HINT = JSONB_BUILD_OBJECT('index', v_index, 'field', 'unit_price')::TEXT;
      END IF;
    ELSIF JSONB_TYPEOF(v_row->'unit_price') = 'number' AND (v_row->>'unit_price')::NUMERIC >= 0
          AND (v_row->>'unit_price')::NUMERIC < 1000000000000 THEN
      v_price := ROUND((v_row->>'unit_price')::NUMERIC, 2);
    ELSE
      RAISE EXCEPTION 'unit_price must be a number of 0 or more' USING ERRCODE = '22023', DETAIL = 'lines_invalid',
        HINT = JSONB_BUILD_OBJECT('index', v_index, 'field', 'unit_price')::TEXT;
    END IF;

    IF NOT (v_row ? 'discount_percent') OR v_row->'discount_percent' = 'null'::JSONB THEN
      v_discount := 0;
    ELSIF JSONB_TYPEOF(v_row->'discount_percent') = 'number'
          AND (v_row->>'discount_percent')::NUMERIC BETWEEN 0 AND 100 THEN
      v_discount := ROUND((v_row->>'discount_percent')::NUMERIC, 2);
    ELSE
      RAISE EXCEPTION 'discount_percent must be 0 to 100' USING ERRCODE = '22023', DETAIL = 'lines_invalid',
        HINT = JSONB_BUILD_OBJECT('index', v_index, 'field', 'discount_percent')::TEXT;
    END IF;

    v_new := v_new || JSONB_BUILD_ARRAY(JSONB_BUILD_OBJECT(
      'offer_id', v_offer.id, 'name', v_name, 'quantity', v_quantity, 'unit_price', v_price,
      'discount_percent', v_discount));
    v_index := v_index + 1;
  END LOOP;

  SELECT COUNT(*)::INTEGER,
         COALESCE(JSONB_AGG(JSONB_BUILD_OBJECT(
           'offer_id', l.offer_id, 'name', l.name, 'quantity', l.quantity, 'unit_price', l.unit_price,
           'discount_percent', l.discount_percent) ORDER BY l.position, l.created_at, l.id), '[]'::JSONB)
  INTO v_old_count, v_old
  FROM public.deal_lines l
  WHERE l.deal_id = p_deal_id;

  v_changed := v_old IS DISTINCT FROM v_new;

  IF v_changed THEN
    PERFORM set_config('app.crm_lines_bulk', 'on', TRUE);
    DELETE FROM public.deal_lines l WHERE l.deal_id = p_deal_id;
    INSERT INTO public.deal_lines (organization_id, deal_id, offer_id, name, quantity, unit_price, discount_percent,
                                   position)
    SELECT p_organization_id, p_deal_id, (item.value->>'offer_id')::UUID, item.value->>'name',
           (item.value->>'quantity')::NUMERIC, (item.value->>'unit_price')::NUMERIC,
           (item.value->>'discount_percent')::NUMERIC, (item.ordinality - 1)::INTEGER
    FROM JSONB_ARRAY_ELEMENTS(v_new) WITH ORDINALITY AS item(value, ordinality);
    PERFORM set_config('app.crm_lines_bulk', '', TRUE);

    -- 460's rule, once: with lines the amount is their sum; with none it stays as typed.
    SELECT COUNT(*), ROUND(COALESCE(SUM(l.quantity * l.unit_price * (1 - l.discount_percent / 100)), 0), 2)
    INTO v_count, v_sum
    FROM public.deal_lines l
    WHERE l.deal_id = p_deal_id;
    IF v_count > 0 THEN
      UPDATE public.deals SET amount = v_sum WHERE id = p_deal_id AND amount IS DISTINCT FROM v_sum;
    END IF;

    SELECT * INTO v_deal FROM public.deals d WHERE d.id = p_deal_id;

    INSERT INTO public.deal_activities (
      deal_id, organization_id, activity_type, actor, actor_user_id, contact_id, title, metadata, bumps_last_activity
    ) VALUES (
      p_deal_id, p_organization_id, 'lines_change',
      COALESCE(NULLIF(current_setting('app.crm_actor', TRUE), ''), 'system'),
      NULLIF(current_setting('app.crm_actor_user_id', TRUE), ''), NULL, 'Deal lines changed',
      JSONB_BUILD_OBJECT('from_count', v_old_count, 'to_count', JSONB_ARRAY_LENGTH(v_new),
                         'from_amount', v_old_amount, 'to_amount', v_deal.amount, 'currency', v_deal.currency),
      FALSE
    );
  END IF;

  RETURN JSONB_BUILD_OBJECT(
    'deal_id', p_deal_id,
    'changed', v_changed,
    'amount', v_deal.amount,
    'currency', v_deal.currency,
    'lines', (
      SELECT COALESCE(JSONB_AGG(JSONB_BUILD_OBJECT(
               'id', l.id, 'offer_id', l.offer_id, 'name', l.name, 'quantity', l.quantity,
               'unit_price', l.unit_price, 'discount_percent', l.discount_percent, 'position', l.position)
             ORDER BY l.position, l.created_at, l.id), '[]'::JSONB)
      FROM public.deal_lines l WHERE l.deal_id = p_deal_id
    )
  );
END;
$$;

-- set_crm_deal_people: rows [{contact_id, role?}] (role of contract 2.6, default 'other'), up to 50, each person
-- once. The main person (deals.primary_contact_id) always keeps a row (460's trigger): left out of the rows, the row
-- stays with its role; the main person changes through update_crm_deal. A person kept keeps added_by; a new one is
-- 'user' (or 'system' without an actor). Refusals: 22023 people_invalid HINT {index, field}; 23514
-- contact_other_workspace HINT {index}. Returns {deal_id, changed, people: [{contact_id, role, added_by, is_main}]},
-- the main person first.
CREATE OR REPLACE FUNCTION public.set_crm_deal_people(
  p_organization_id TEXT,
  p_deal_id UUID,
  p_actor_user_id TEXT,
  p_rows JSONB
)
RETURNS JSONB
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = public, pg_temp
AS $$
DECLARE
  v_deal public.deals;
  v_row JSONB;
  v_index INTEGER := 0;
  v_contact_id UUID;
  v_role TEXT;
  v_ids UUID[] := ARRAY[]::UUID[];
  v_roles TEXT[] := ARRAY[]::TEXT[];
  v_added JSONB;
  v_removed JSONB;
  v_roles_changed JSONB;
  v_changed BOOLEAN;
BEGIN
  v_deal := public.crm_lock_deal_for_set(p_organization_id, p_deal_id, p_actor_user_id, p_rows, 'people', 50);

  FOR v_row IN SELECT value FROM JSONB_ARRAY_ELEMENTS(p_rows) LOOP
    IF JSONB_TYPEOF(v_row) <> 'object' THEN
      RAISE EXCEPTION 'A person must be an object' USING ERRCODE = '22023', DETAIL = 'people_invalid',
        HINT = JSONB_BUILD_OBJECT('index', v_index, 'field', 'row')::TEXT;
    END IF;
    IF v_row - ARRAY['contact_id', 'role'] <> '{}'::JSONB THEN
      RAISE EXCEPTION 'A person has an unknown field' USING ERRCODE = '22023', DETAIL = 'people_invalid',
        HINT = JSONB_BUILD_OBJECT('index', v_index, 'field', 'key')::TEXT;
    END IF;
    IF NOT public.crm_is_uuid_text(v_row->'contact_id') OR (v_row->>'contact_id')::UUID = ANY (v_ids) THEN
      RAISE EXCEPTION 'contact_id must be a person id, once' USING ERRCODE = '22023', DETAIL = 'people_invalid',
        HINT = JSONB_BUILD_OBJECT('index', v_index, 'field', 'contact_id')::TEXT;
    END IF;
    v_contact_id := (v_row->>'contact_id')::UUID;
    IF NOT EXISTS (
      SELECT 1 FROM public.contacts c WHERE c.id = v_contact_id AND c.organization_id = p_organization_id
    ) THEN
      RAISE EXCEPTION 'Person is not in this workspace' USING ERRCODE = '23514', DETAIL = 'contact_other_workspace',
        HINT = JSONB_BUILD_OBJECT('index', v_index)::TEXT;
    END IF;

    IF NOT (v_row ? 'role') OR v_row->'role' = 'null'::JSONB THEN
      v_role := 'other';
    ELSIF JSONB_TYPEOF(v_row->'role') = 'string'
          AND v_row->>'role' IN ('decision_maker', 'champion', 'user', 'influencer', 'blocker', 'other') THEN
      v_role := v_row->>'role';
    ELSE
      RAISE EXCEPTION 'Unknown role' USING ERRCODE = '22023', DETAIL = 'people_invalid',
        HINT = JSONB_BUILD_OBJECT('index', v_index, 'field', 'role')::TEXT;
    END IF;

    v_ids := v_ids || v_contact_id;
    v_roles := v_roles || v_role;
    v_index := v_index + 1;
  END LOOP;

  WITH wanted AS (
    SELECT w.contact_id, w.role FROM UNNEST(v_ids, v_roles) AS w(contact_id, role)
  ),
  current_rows AS (
    SELECT p.contact_id, p.role FROM public.deal_people p WHERE p.deal_id = p_deal_id
  )
  SELECT
    COALESCE((SELECT JSONB_AGG(w.contact_id ORDER BY w.contact_id) FROM wanted w
              WHERE NOT EXISTS (SELECT 1 FROM current_rows c WHERE c.contact_id = w.contact_id)), '[]'::JSONB),
    COALESCE((SELECT JSONB_AGG(c.contact_id ORDER BY c.contact_id) FROM current_rows c
              WHERE NOT EXISTS (SELECT 1 FROM wanted w WHERE w.contact_id = c.contact_id)
                AND c.contact_id IS DISTINCT FROM v_deal.primary_contact_id), '[]'::JSONB),
    COALESCE((SELECT JSONB_AGG(JSONB_BUILD_OBJECT('contact_id', c.contact_id, 'from', c.role, 'to', w.role)
                               ORDER BY c.contact_id)
              FROM current_rows c JOIN wanted w ON w.contact_id = c.contact_id
              WHERE c.role IS DISTINCT FROM w.role), '[]'::JSONB)
  INTO v_added, v_removed, v_roles_changed;

  v_changed := v_added <> '[]'::JSONB OR v_removed <> '[]'::JSONB OR v_roles_changed <> '[]'::JSONB;

  IF v_changed THEN
    DELETE FROM public.deal_people p
    WHERE p.deal_id = p_deal_id
      AND p.contact_id <> ALL (v_ids)
      AND p.contact_id IS DISTINCT FROM v_deal.primary_contact_id;

    INSERT INTO public.deal_people (deal_id, organization_id, contact_id, role, added_by)
    SELECT p_deal_id, p_organization_id, w.contact_id, w.role,
           CASE WHEN NULLIF(current_setting('app.crm_actor_user_id', TRUE), '') IS NULL THEN 'system' ELSE 'user' END
    FROM UNNEST(v_ids, v_roles) AS w(contact_id, role)
    ON CONFLICT (deal_id, contact_id) DO UPDATE
      SET role = EXCLUDED.role
      WHERE public.deal_people.role IS DISTINCT FROM EXCLUDED.role;

    INSERT INTO public.deal_activities (
      deal_id, organization_id, activity_type, actor, actor_user_id, contact_id, title, metadata, bumps_last_activity
    ) VALUES (
      p_deal_id, p_organization_id, 'people_change',
      COALESCE(NULLIF(current_setting('app.crm_actor', TRUE), ''), 'system'),
      NULLIF(current_setting('app.crm_actor_user_id', TRUE), ''), NULL, 'Deal people changed',
      JSONB_BUILD_OBJECT('added', v_added, 'removed', v_removed, 'roles_changed', v_roles_changed),
      FALSE
    );
  END IF;

  RETURN JSONB_BUILD_OBJECT(
    'deal_id', p_deal_id,
    'changed', v_changed,
    'people', (
      SELECT COALESCE(JSONB_AGG(JSONB_BUILD_OBJECT(
               'contact_id', p.contact_id, 'role', p.role, 'added_by', p.added_by,
               'is_main', p.contact_id IS NOT DISTINCT FROM v_deal.primary_contact_id)
             ORDER BY (p.contact_id IS NOT DISTINCT FROM v_deal.primary_contact_id) DESC, p.created_at, p.contact_id),
             '[]'::JSONB)
      FROM public.deal_people p WHERE p.deal_id = p_deal_id
    )
  );
END;
$$;

-- set_crm_deal_labels: rows [{label_id}], up to 20, each label once. A label already on the deal may stay while it
-- is switched off; a switched-off label is not added (23514 label_inactive HINT {index, label_id}). Refusals: 22023
-- labels_invalid HINT {index, field}; 23514 label_other_workspace HINT {index}. Returns {deal_id, changed, labels:
-- [{label_id, name, color, is_active}]}.
CREATE OR REPLACE FUNCTION public.set_crm_deal_labels(
  p_organization_id TEXT,
  p_deal_id UUID,
  p_actor_user_id TEXT,
  p_rows JSONB
)
RETURNS JSONB
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = public, pg_temp
AS $$
DECLARE
  v_deal public.deals;
  v_row JSONB;
  v_index INTEGER := 0;
  v_label public.deal_labels;
  v_ids UUID[] := ARRAY[]::UUID[];
  v_added JSONB;
  v_removed JSONB;
  v_changed BOOLEAN;
BEGIN
  v_deal := public.crm_lock_deal_for_set(p_organization_id, p_deal_id, p_actor_user_id, p_rows, 'labels', 20);

  FOR v_row IN SELECT value FROM JSONB_ARRAY_ELEMENTS(p_rows) LOOP
    IF JSONB_TYPEOF(v_row) <> 'object' THEN
      RAISE EXCEPTION 'A label must be an object' USING ERRCODE = '22023', DETAIL = 'labels_invalid',
        HINT = JSONB_BUILD_OBJECT('index', v_index, 'field', 'row')::TEXT;
    END IF;
    IF v_row - ARRAY['label_id'] <> '{}'::JSONB THEN
      RAISE EXCEPTION 'A label has an unknown field' USING ERRCODE = '22023', DETAIL = 'labels_invalid',
        HINT = JSONB_BUILD_OBJECT('index', v_index, 'field', 'key')::TEXT;
    END IF;
    IF NOT public.crm_is_uuid_text(v_row->'label_id') OR (v_row->>'label_id')::UUID = ANY (v_ids) THEN
      RAISE EXCEPTION 'label_id must be a label id, once' USING ERRCODE = '22023', DETAIL = 'labels_invalid',
        HINT = JSONB_BUILD_OBJECT('index', v_index, 'field', 'label_id')::TEXT;
    END IF;

    SELECT * INTO v_label FROM public.deal_labels l
    WHERE l.id = (v_row->>'label_id')::UUID AND l.organization_id = p_organization_id;
    IF NOT FOUND THEN
      RAISE EXCEPTION 'Label is not in this workspace' USING ERRCODE = '23514', DETAIL = 'label_other_workspace',
        HINT = JSONB_BUILD_OBJECT('index', v_index)::TEXT;
    END IF;
    IF NOT v_label.is_active AND NOT EXISTS (
      SELECT 1 FROM public.deal_label_links k WHERE k.deal_id = p_deal_id AND k.label_id = v_label.id
    ) THEN
      RAISE EXCEPTION 'The label is switched off' USING ERRCODE = '23514', DETAIL = 'label_inactive',
        HINT = JSONB_BUILD_OBJECT('index', v_index, 'label_id', v_label.id)::TEXT;
    END IF;

    v_ids := v_ids || v_label.id;
    v_index := v_index + 1;
  END LOOP;

  SELECT
    COALESCE((SELECT JSONB_AGG(w.id ORDER BY w.id) FROM UNNEST(v_ids) AS w(id)
              WHERE NOT EXISTS (SELECT 1 FROM public.deal_label_links k
                                WHERE k.deal_id = p_deal_id AND k.label_id = w.id)), '[]'::JSONB),
    COALESCE((SELECT JSONB_AGG(k.label_id ORDER BY k.label_id) FROM public.deal_label_links k
              WHERE k.deal_id = p_deal_id AND k.label_id <> ALL (v_ids)), '[]'::JSONB)
  INTO v_added, v_removed;

  v_changed := v_added <> '[]'::JSONB OR v_removed <> '[]'::JSONB;

  IF v_changed THEN
    DELETE FROM public.deal_label_links k WHERE k.deal_id = p_deal_id AND k.label_id <> ALL (v_ids);
    INSERT INTO public.deal_label_links (deal_id, label_id, organization_id)
    SELECT p_deal_id, w.id, p_organization_id FROM UNNEST(v_ids) AS w(id)
    ON CONFLICT (deal_id, label_id) DO NOTHING;

    INSERT INTO public.deal_activities (
      deal_id, organization_id, activity_type, actor, actor_user_id, contact_id, title, metadata, bumps_last_activity
    ) VALUES (
      p_deal_id, p_organization_id, 'labels_change',
      COALESCE(NULLIF(current_setting('app.crm_actor', TRUE), ''), 'system'),
      NULLIF(current_setting('app.crm_actor_user_id', TRUE), ''), NULL, 'Deal labels changed',
      JSONB_BUILD_OBJECT('added', v_added, 'removed', v_removed),
      FALSE
    );
  END IF;

  RETURN JSONB_BUILD_OBJECT(
    'deal_id', p_deal_id,
    'changed', v_changed,
    'labels', (
      SELECT COALESCE(JSONB_AGG(JSONB_BUILD_OBJECT('label_id', l.id, 'name', l.name, 'color', l.color,
                                                   'is_active', l.is_active)
                                ORDER BY l.sort_order, LOWER(l.name), l.id), '[]'::JSONB)
      FROM public.deal_label_links k JOIN public.deal_labels l ON l.id = k.label_id
      WHERE k.deal_id = p_deal_id
    )
  );
END;
$$;

-- 2. The board's column counts and sums ----------------------------------------------------------------------------
-- One row per column and currency of the deals that match the board's filters (those of GET /api/deals): column_key
-- = the deal's pipeline_stage_id for an open deal, 'WON' or 'LOST' for a closed one. A column with no deal has no
-- row (the app shows 0). p_status: 'all', 'open' (closed_at is null) or 'closed'; anything else 22023
-- status_invalid. p_search matches the deal name, case-insensitive, % and _ taken literally. A pipeline of another
-- workspace or an unknown one: P0002 pipeline_not_found. Reads deals through idx_deals_board (organization_id,
-- pipeline_id, ...). Who sees which owner's deals stays the app's check (it passes p_owner_user_id).
CREATE OR REPLACE FUNCTION public.crm_board_columns(
  p_organization_id TEXT,
  p_pipeline_id UUID,
  p_owner_user_id TEXT DEFAULT NULL,
  p_campaign_id UUID DEFAULT NULL,
  p_search TEXT DEFAULT NULL,
  p_status TEXT DEFAULT 'all'
)
RETURNS TABLE (column_key TEXT, deal_count INTEGER, currency TEXT, amount_sum NUMERIC)
LANGUAGE plpgsql
STABLE
SECURITY DEFINER
SET search_path = public, pg_temp
AS $$
DECLARE
  v_status TEXT := COALESCE(NULLIF(BTRIM(p_status), ''), 'all');
  v_search TEXT := NULLIF(BTRIM(COALESCE(p_search, '')), '');
  v_owner TEXT := NULLIF(BTRIM(COALESCE(p_owner_user_id, '')), '');
BEGIN
  IF v_status NOT IN ('all', 'open', 'closed') THEN
    RAISE EXCEPTION 'status must be all, open or closed' USING ERRCODE = '22023', DETAIL = 'status_invalid';
  END IF;

  IF NOT EXISTS (
    SELECT 1 FROM public.pipelines p WHERE p.id = p_pipeline_id AND p.organization_id = p_organization_id
  ) THEN
    RAISE EXCEPTION 'Pipeline not found' USING ERRCODE = 'P0002', DETAIL = 'pipeline_not_found';
  END IF;

  IF v_search IS NOT NULL THEN
    v_search := '%' || REPLACE(REPLACE(REPLACE(v_search, '\', '\\'), '%', '\%'), '_', '\_') || '%';
  END IF;

  RETURN QUERY
  SELECT CASE WHEN d.stage IN ('WON', 'LOST') THEN d.stage ELSE d.pipeline_stage_id::TEXT END,
         COUNT(*)::INTEGER,
         d.currency,
         COALESCE(SUM(d.amount), 0)::NUMERIC
  FROM public.deals d
  WHERE d.organization_id = p_organization_id
    AND d.pipeline_id = p_pipeline_id
    AND (v_owner IS NULL OR d.owner_user_id = v_owner)
    AND (p_campaign_id IS NULL OR d.source_campaign_id = p_campaign_id)
    AND (v_search IS NULL OR d.name ILIKE v_search ESCAPE '\')
    AND (v_status = 'all'
         OR (v_status = 'open' AND d.closed_at IS NULL)
         OR (v_status = 'closed' AND d.closed_at IS NOT NULL))
  GROUP BY 1, 3
  ORDER BY 1, 3;
END;
$$;

REVOKE ALL ON FUNCTION public.crm_lock_deal_for_set(TEXT, UUID, TEXT, JSONB, TEXT, INTEGER) FROM PUBLIC, anon, authenticated;
REVOKE ALL ON FUNCTION public.crm_is_uuid_text(JSONB) FROM PUBLIC, anon, authenticated;
REVOKE ALL ON FUNCTION public.set_crm_deal_lines(TEXT, UUID, TEXT, JSONB) FROM PUBLIC, anon, authenticated;
REVOKE ALL ON FUNCTION public.set_crm_deal_people(TEXT, UUID, TEXT, JSONB) FROM PUBLIC, anon, authenticated;
REVOKE ALL ON FUNCTION public.set_crm_deal_labels(TEXT, UUID, TEXT, JSONB) FROM PUBLIC, anon, authenticated;
REVOKE ALL ON FUNCTION public.crm_board_columns(TEXT, UUID, TEXT, UUID, TEXT, TEXT) FROM PUBLIC, anon, authenticated;

GRANT EXECUTE ON FUNCTION public.crm_lock_deal_for_set(TEXT, UUID, TEXT, JSONB, TEXT, INTEGER) TO service_role;
GRANT EXECUTE ON FUNCTION public.crm_is_uuid_text(JSONB) TO service_role;
GRANT EXECUTE ON FUNCTION public.set_crm_deal_lines(TEXT, UUID, TEXT, JSONB) TO service_role;
GRANT EXECUTE ON FUNCTION public.set_crm_deal_people(TEXT, UUID, TEXT, JSONB) TO service_role;
GRANT EXECUTE ON FUNCTION public.set_crm_deal_labels(TEXT, UUID, TEXT, JSONB) TO service_role;
GRANT EXECUTE ON FUNCTION public.crm_board_columns(TEXT, UUID, TEXT, UUID, TEXT, TEXT) TO service_role;
