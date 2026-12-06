-- Reverses 473: the board's four functions and the two helpers are dropped, update_crm_deal and sum_crm_deal_lines go
-- back to their 460 bodies (update_crm_deal no longer takes pipeline_stage_id), and the activity type check goes back
-- to its 486 list. The check is added NOT VALID, so lines_change, people_change and labels_change rows written while
-- 473 was live stay as they are; new ones are refused. Lines, people and labels set through 473 stay. The app's board
-- writes (W-6b, selltonai) must be rolled back first or they fail with "function does not exist".
SET LOCAL lock_timeout = '10s';

DROP FUNCTION IF EXISTS public.crm_board_columns(TEXT, UUID, TEXT, UUID, TEXT, TEXT);
DROP FUNCTION IF EXISTS public.set_crm_deal_labels(TEXT, UUID, TEXT, JSONB);
DROP FUNCTION IF EXISTS public.set_crm_deal_people(TEXT, UUID, TEXT, JSONB);
DROP FUNCTION IF EXISTS public.set_crm_deal_lines(TEXT, UUID, TEXT, JSONB);
DROP FUNCTION IF EXISTS public.crm_lock_deal_for_set(TEXT, UUID, TEXT, JSONB, TEXT, INTEGER);
DROP FUNCTION IF EXISTS public.crm_is_uuid_text(JSONB);

ALTER TABLE public.deal_activities
  DROP CONSTRAINT IF EXISTS deal_activities_type_check_v9_prev;

ALTER TABLE public.deal_activities
  ADD CONSTRAINT deal_activities_type_check_v9_prev CHECK (
    activity_type IN (
      'deal_created', 'stage_change', 'amount_change', 'owner_change',
      'nurture_change', 'snooze_change', 'note', 'email_in', 'email_out',
      'linkedin_in', 'linkedin_out', 'task_created', 'task_completed',
      'sequence_stopped', 'linkedin_connected', 'decision', 'signal',
      'aged_close', 'call_connected', 'reply_no', 'pipeline_move', 'file_added'
    )
  ) NOT VALID;

ALTER TABLE public.deal_activities
  DROP CONSTRAINT IF EXISTS deal_activities_type_check;

ALTER TABLE public.deal_activities
  RENAME CONSTRAINT deal_activities_type_check_v9_prev TO deal_activities_type_check;

-- 460's sum_crm_deal_lines.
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

-- 460's update_crm_deal.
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
    'expected_close_date'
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
        ELSE stage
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

  RETURN v_deal;
END;
$$;

REVOKE ALL ON FUNCTION public.update_crm_deal(UUID, TEXT, TEXT, JSONB) FROM PUBLIC, anon, authenticated;
GRANT EXECUTE ON FUNCTION public.update_crm_deal(UUID, TEXT, TEXT, JSONB) TO service_role;

-- 367's update_crm_deal with a reason.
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

  IF v_reason IS NOT NULL AND NOT COALESCE(p_changes ? 'stage', FALSE) THEN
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
