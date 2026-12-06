-- Reverses 460: update_crm_deal back to its 456 body and create_crm_deal back to its 354 body (USD, EUR, GBP only,
-- no expected_close_date), the triggers, their functions, the indexes and the new deals columns dropped, and the two
-- currency checks back to USD, EUR, GBP (NOT VALID, so a deal already in another currency is kept; new writes are
-- refused). The pipeline columns are lost with their values (pipelines themselves are dropped by 459's rollback).
SET LOCAL lock_timeout = '10s';

DROP TRIGGER IF EXISTS trg_crm_deal_lines_amount ON public.deal_lines;
DROP TRIGGER IF EXISTS trg_crm_deal_child_scope ON public.deal_lines;
DROP TRIGGER IF EXISTS trg_crm_deal_child_scope ON public.deal_people;
DROP TRIGGER IF EXISTS trg_crm_deal_child_scope ON public.deal_label_links;
DROP TRIGGER IF EXISTS trg_crm_deal_main_person ON public.deals;
DROP TRIGGER IF EXISTS trg_crm_deal_pipeline_sync ON public.deals;
DROP FUNCTION IF EXISTS public.sum_crm_deal_lines();
DROP FUNCTION IF EXISTS public.check_crm_deal_child_scope();
DROP FUNCTION IF EXISTS public.keep_crm_deal_main_person();
DROP FUNCTION IF EXISTS public.set_crm_deal_pipeline_fields();

-- update_crm_deal(4) as in 456.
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
    'close_competitor'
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

  IF p_changes ? 'currency' AND COALESCE(p_changes->>'currency', '') NOT IN ('USD', 'EUR', 'GBP') THEN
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

-- create_crm_deal as in release_1.3.0/354.
CREATE OR REPLACE FUNCTION public.create_crm_deal(
  p_organization_id TEXT,
  p_company_id UUID,
  p_primary_contact_id UUID,
  p_source_campaign_id UUID,
  p_owner_user_id TEXT,
  p_name TEXT,
  p_stage TEXT,
  p_amount NUMERIC,
  p_currency TEXT,
  p_actor_user_id TEXT
)
RETURNS public.deals
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = public, pg_temp
AS $$
DECLARE
  v_company_name TEXT;
  v_deal public.deals;
BEGIN
  SELECT c.name
  INTO v_company_name
  FROM public.companies c
  WHERE c.id = p_company_id
    AND c.organization_id = p_organization_id;

  IF NOT FOUND THEN
    RAISE EXCEPTION 'Company does not belong to the organization'
      USING ERRCODE = '23514';
  END IF;

  IF p_primary_contact_id IS NOT NULL AND NOT EXISTS (
    SELECT 1
    FROM public.company_contacts cc
    WHERE cc.organization_id = p_organization_id
      AND cc.company_id = p_company_id
      AND cc.contact_id = p_primary_contact_id
  ) THEN
    RAISE EXCEPTION 'Primary contact is not linked to the company'
      USING ERRCODE = '23514';
  END IF;

  IF p_source_campaign_id IS NOT NULL AND NOT EXISTS (
    SELECT 1
    FROM public.campaign_companies cc
    JOIN public.campaigns c ON c.id = cc.campaign_id
    WHERE cc.organization_id = p_organization_id
      AND cc.company_id = p_company_id
      AND cc.campaign_id = p_source_campaign_id
      AND c.organization_id = p_organization_id
  ) THEN
    RAISE EXCEPTION 'Source campaign is not linked to the company'
      USING ERRCODE = '23514';
  END IF;

  IF p_owner_user_id IS NOT NULL AND NOT EXISTS (
    SELECT 1
    FROM public.user_organizations uo
    WHERE uo.organization_id = p_organization_id
      AND uo.user_id = p_owner_user_id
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

  IF p_stage NOT IN (
    'LEAD', 'MEETING_REQUESTED', 'MEETING_BOOKED', 'PRESENTATION',
    'NEGOTIATION', 'AGREEMENT', 'WON', 'LOST'
  ) THEN
    RAISE EXCEPTION 'Unsupported deal stage' USING ERRCODE = '22023';
  END IF;

  IF p_currency NOT IN ('USD', 'EUR', 'GBP') THEN
    RAISE EXCEPTION 'Unsupported deal currency' USING ERRCODE = '22023';
  END IF;

  IF p_amount IS NOT NULL AND p_amount < 0 THEN
    RAISE EXCEPTION 'Deal amount cannot be negative' USING ERRCODE = '22023';
  END IF;

  PERFORM SET_CONFIG('app.crm_actor', 'user', TRUE);
  PERFORM SET_CONFIG('app.crm_actor_user_id', COALESCE(p_actor_user_id, ''), TRUE);
  PERFORM SET_CONFIG('app.crm_contact_id', COALESCE(p_primary_contact_id::TEXT, ''), TRUE);

  INSERT INTO public.deals (
    organization_id,
    company_id,
    primary_contact_id,
    stage_contact_id,
    source_campaign_id,
    owner_user_id,
    name,
    stage,
    amount,
    currency,
    creation_source,
    closed_at
  ) VALUES (
    p_organization_id,
    p_company_id,
    p_primary_contact_id,
    NULL,
    p_source_campaign_id,
    p_owner_user_id,
    COALESCE(NULLIF(BTRIM(p_name), ''), v_company_name),
    p_stage,
    p_amount,
    p_currency,
    'manual',
    CASE WHEN p_stage IN ('WON', 'LOST') THEN NOW() ELSE NULL END
  )
  RETURNING * INTO v_deal;

  RETURN v_deal;
END;
$$;

REVOKE ALL ON FUNCTION public.update_crm_deal(UUID, TEXT, TEXT, JSONB) FROM PUBLIC, anon, authenticated;
GRANT EXECUTE ON FUNCTION public.update_crm_deal(UUID, TEXT, TEXT, JSONB) TO service_role;
REVOKE ALL ON FUNCTION public.create_crm_deal(TEXT, UUID, UUID, UUID, TEXT, TEXT, TEXT, NUMERIC, TEXT, TEXT)
  FROM PUBLIC, anon, authenticated;
GRANT EXECUTE ON FUNCTION public.create_crm_deal(TEXT, UUID, UUID, UUID, TEXT, TEXT, TEXT, NUMERIC, TEXT, TEXT)
  TO service_role;

DROP INDEX IF EXISTS public.idx_deals_next_nurture_due;
DROP INDEX IF EXISTS public.idx_deals_expected_close_open;
DROP INDEX IF EXISTS public.idx_deals_pipeline_closed;
DROP INDEX IF EXISTS public.idx_deals_owner_pipeline_open;
DROP INDEX IF EXISTS public.idx_deals_board;
DROP INDEX IF EXISTS public.idx_deals_one_open_per_company_pipeline;

ALTER TABLE public.deals DROP CONSTRAINT IF EXISTS deals_currency_check;
ALTER TABLE public.deals ADD CONSTRAINT deals_currency_check CHECK (currency IN ('USD', 'EUR', 'GBP')) NOT VALID;
ALTER TABLE public.organization_settings DROP CONSTRAINT IF EXISTS organization_settings_default_deal_currency_check;
ALTER TABLE public.organization_settings ADD CONSTRAINT organization_settings_default_deal_currency_check
  CHECK (default_deal_currency IN ('USD', 'EUR', 'GBP')) NOT VALID;

ALTER TABLE public.deals
  DROP CONSTRAINT IF EXISTS deals_health_counts_check,
  DROP CONSTRAINT IF EXISTS deals_source_kind_check;
ALTER TABLE public.deals
  DROP COLUMN IF EXISTS overdue_tasks,
  DROP COLUMN IF EXISTS last_reply_sentiment,
  DROP COLUMN IF EXISTS people_engaged,
  DROP COLUMN IF EXISTS last_outbound_at,
  DROP COLUMN IF EXISTS last_inbound_at,
  DROP COLUMN IF EXISTS next_nurture_at,
  DROP COLUMN IF EXISTS source_signal_id,
  DROP COLUMN IF EXISTS source_kind,
  DROP COLUMN IF EXISTS expected_close_date,
  DROP COLUMN IF EXISTS pipeline_stage_id,
  DROP COLUMN IF EXISTS pipeline_id;
