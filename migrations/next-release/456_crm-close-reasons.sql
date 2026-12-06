-- ============================================================
-- Migration: 456_crm-close-reasons
-- Date:      2026-12-01
-- Purpose:   CRM build DB-1 (PLAN_SELLTON_CRM_CORE_2026_11_30 C3, C4, C5; contract docs/CONTRACT_CRM.md 2.3, 2.4, 3.1
--            to 3.3). A reason at every close.
--              1. Table close_reasons: per workspace, outcome won or lost, a code, a label, order, on or off. Seeded for
--                 every workspace (14 owner codes, 6 system codes: 22 rows); ensure_crm_close_reasons seeds a later workspace.
--              2. deals gains close_reason_code, close_reason_id, close_reason_text, close_competitor,
--                 close_contact_id, closed_by. Trigger trg_crm_deal_close_fields clears them on a reopen and sets
--                 closed_by (owner for a member's close, else system) when a close leaves it empty.
--              3. update_crm_deal (both signatures, same grants and return) accepts close_reason_code,
--                 close_reason_text, close_competitor; a close to WON or LOST by it must carry an active owner code of
--                 that outcome (C3), else 23514 "A close reason is required" or 22023 "Unknown close reason"; each refusal of
--                 the close rule carries a DETAIL code (close_reason_required, close_reason_unknown,
--                 close_reason_without_close) for the app. The
--                 stage_change row of the close carries the reason in its metadata.
--              4. list_crm_close_reasons for the close dialog and Settings.
-- Projects:  selltonai-database/supabase (owner); selltonai (W-1 close dialog, W-5 Settings) calls update_crm_deal and
--            list_crm_close_reasons; selltonai-modal (M) sets closed_by and close_reason_code on the aged close.
-- Contract:  Additive columns (nullable), one table, one trigger, two new functions. update_crm_deal keeps its
--            signatures; NEW REFUSAL: a member's close to WON or LOST without a close_reason_code. The app's close
--            (PATCH /api/deals/[id]) sends none until W-1, so merge W-1 into stage the same hour, after this.
--            Closes by automation (projection, Modal's aged close) are not refused.
-- Depends:   349_crm-deals-foundation.sql, 367_crm-deal-notes-and-stage-reasons.sql.
-- Rollback:  rollback/456_crm-close-reasons.rollback.sql
-- ============================================================

SET LOCAL lock_timeout = '10s';

CREATE TABLE IF NOT EXISTS public.close_reasons (
  id UUID PRIMARY KEY DEFAULT gen_random_uuid(),
  organization_id TEXT NOT NULL REFERENCES public.organization(id) ON DELETE CASCADE,
  outcome TEXT NOT NULL,
  code TEXT NOT NULL,
  label TEXT NOT NULL,
  asks_competitor BOOLEAN NOT NULL DEFAULT FALSE,
  is_system BOOLEAN NOT NULL DEFAULT FALSE,
  is_active BOOLEAN NOT NULL DEFAULT TRUE,
  sort_order INTEGER NOT NULL DEFAULT 0,
  created_at TIMESTAMPTZ NOT NULL DEFAULT NOW(),
  updated_at TIMESTAMPTZ NOT NULL DEFAULT NOW(),
  CONSTRAINT close_reasons_outcome_check CHECK (outcome IN ('won', 'lost')),
  CONSTRAINT close_reasons_code_check CHECK (code ~ '^[a-z][a-z0-9_]{1,40}$'),
  CONSTRAINT close_reasons_label_check CHECK (BTRIM(label) <> '' AND LENGTH(label) <= 80)
);

CREATE UNIQUE INDEX IF NOT EXISTS idx_close_reasons_org_outcome_code
  ON public.close_reasons (organization_id, outcome, code);

CREATE INDEX IF NOT EXISTS idx_close_reasons_org_list
  ON public.close_reasons (organization_id, outcome, is_active, sort_order);

ALTER TABLE public.close_reasons ENABLE ROW LEVEL SECURITY;
REVOKE ALL ON TABLE public.close_reasons FROM anon, authenticated;
GRANT ALL ON TABLE public.close_reasons TO service_role;

COMMENT ON TABLE public.close_reasons IS
  '456 (CRM DB-1): the close reasons of a workspace. Owner codes are offered in the close dialog; is_system codes are written by automation only. code, outcome and is_system never change after insert.';

ALTER TABLE public.deals
  ADD COLUMN IF NOT EXISTS close_reason_code TEXT,
  ADD COLUMN IF NOT EXISTS close_reason_id UUID REFERENCES public.close_reasons(id) ON DELETE SET NULL,
  ADD COLUMN IF NOT EXISTS close_reason_text TEXT,
  ADD COLUMN IF NOT EXISTS close_competitor TEXT,
  ADD COLUMN IF NOT EXISTS close_contact_id UUID REFERENCES public.contacts(id) ON DELETE SET NULL,
  ADD COLUMN IF NOT EXISTS closed_by TEXT;

DO $$
BEGIN
  IF NOT EXISTS (SELECT 1 FROM pg_constraint WHERE conname = 'deals_closed_by_check') THEN
    ALTER TABLE public.deals ADD CONSTRAINT deals_closed_by_check CHECK (
      closed_by IS NULL OR closed_by IN ('owner', 'reply', 'age', 'pipeline_archive', 'import', 'crm_sync', 'system')
    );
  END IF;
  IF NOT EXISTS (SELECT 1 FROM pg_constraint WHERE conname = 'deals_close_reason_text_length_check') THEN
    ALTER TABLE public.deals ADD CONSTRAINT deals_close_reason_text_length_check CHECK (
      close_reason_text IS NULL OR LENGTH(close_reason_text) <= 2000
    );
  END IF;
  IF NOT EXISTS (SELECT 1 FROM pg_constraint WHERE conname = 'deals_close_competitor_length_check') THEN
    ALTER TABLE public.deals ADD CONSTRAINT deals_close_competitor_length_check CHECK (
      close_competitor IS NULL OR LENGTH(close_competitor) <= 200
    );
  END IF;
  IF NOT EXISTS (SELECT 1 FROM pg_constraint WHERE conname = 'deals_close_fields_only_when_closed_check') THEN
    ALTER TABLE public.deals ADD CONSTRAINT deals_close_fields_only_when_closed_check CHECK (
      closed_at IS NOT NULL OR (
        close_reason_code IS NULL AND close_reason_id IS NULL AND close_reason_text IS NULL
        AND close_competitor IS NULL AND close_contact_id IS NULL AND closed_by IS NULL
      )
    ) NOT VALID;
    ALTER TABLE public.deals VALIDATE CONSTRAINT deals_close_fields_only_when_closed_check;
  END IF;
END $$;

COMMENT ON COLUMN public.deals.close_reason_code IS '456: the close reason code (close_reasons.code); NULL while open and on deals closed before 456.';
COMMENT ON COLUMN public.deals.closed_by IS '456: owner, reply, age, pipeline_archive, import, crm_sync or system; NULL while open and on deals closed before 456.';
COMMENT ON COLUMN public.deals.close_contact_id IS '456: the person whose reply closed the deal (closed_by reply).';

CREATE OR REPLACE FUNCTION public.ensure_crm_close_reasons(p_organization_id TEXT)
RETURNS INTEGER
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = public, pg_temp
AS $$
DECLARE
  v_added INTEGER;
BEGIN
  IF p_organization_id IS NULL OR NOT EXISTS (SELECT 1 FROM public.organization o WHERE o.id = p_organization_id) THEN
    RETURN 0;
  END IF;

  INSERT INTO public.close_reasons (organization_id, outcome, code, label, asks_competitor, is_system, sort_order)
  SELECT p_organization_id, seed.outcome, seed.code, seed.label, seed.asks_competitor, seed.is_system, seed.sort_order
  FROM (VALUES
    ('lost', 'price', 'Price', FALSE, FALSE, 10),
    ('lost', 'timing', 'Timing', FALSE, FALSE, 20),
    ('lost', 'no_budget', 'No budget', FALSE, FALSE, 30),
    ('lost', 'competitor', 'Chose a competitor', TRUE, FALSE, 40),
    ('lost', 'no_decision', 'No decision', FALSE, FALSE, 50),
    ('lost', 'went_quiet', 'Went quiet', FALSE, FALSE, 60),
    ('lost', 'not_a_fit', 'Not a fit', FALSE, FALSE, 70),
    ('lost', 'other', 'Other', FALSE, FALSE, 80),
    ('won', 'price', 'Price', FALSE, FALSE, 10),
    ('won', 'product_fit', 'Product fit', FALSE, FALSE, 20),
    ('won', 'relationship', 'Relationship', FALSE, FALSE, 30),
    ('won', 'timing', 'Timing', FALSE, FALSE, 40),
    ('won', 'referral', 'Referral', FALSE, FALSE, 50),
    ('won', 'other', 'Other', FALSE, FALSE, 60),
    ('lost', 'reply_not_interested', 'Said no in a reply', FALSE, TRUE, 900),
    ('lost', 'reply_unsubscribe', 'Asked not to be contacted', FALSE, TRUE, 905),
    ('lost', 'aged_out', 'No activity for a year', FALSE, TRUE, 910),
    ('lost', 'pipeline_archived', 'Pipeline archived', FALSE, TRUE, 920),
    ('lost', 'crm_reason', 'Reason from the CRM', FALSE, TRUE, 930),
    ('won', 'crm_reason', 'Reason from the CRM', FALSE, TRUE, 930),
    ('lost', 'imported', 'Reason from an import', FALSE, TRUE, 940),
    ('won', 'imported', 'Reason from an import', FALSE, TRUE, 940)
  ) AS seed(outcome, code, label, asks_competitor, is_system, sort_order)
  ON CONFLICT (organization_id, outcome, code) DO NOTHING;

  GET DIAGNOSTICS v_added = ROW_COUNT;
  RETURN v_added;
END;
$$;

COMMENT ON FUNCTION public.ensure_crm_close_reasons(TEXT) IS
  '456: seeds the default close reasons of a workspace once; returns how many rows it added. Idempotent.';

-- Seed every existing workspace.
DO $$
DECLARE
  v_org RECORD;
BEGIN
  FOR v_org IN SELECT o.id FROM public.organization o LOOP
    PERFORM public.ensure_crm_close_reasons(v_org.id);
  END LOOP;
END $$;

CREATE OR REPLACE FUNCTION public.list_crm_close_reasons(
  p_organization_id TEXT,
  p_outcome TEXT DEFAULT NULL,
  p_include_inactive BOOLEAN DEFAULT FALSE
)
RETURNS SETOF public.close_reasons
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = public, pg_temp
AS $$
BEGIN
  IF p_outcome IS NOT NULL AND p_outcome NOT IN ('won', 'lost') THEN
    RAISE EXCEPTION 'Unsupported close outcome' USING ERRCODE = '22023';
  END IF;

  PERFORM public.ensure_crm_close_reasons(p_organization_id);

  RETURN QUERY
  SELECT r.*
  FROM public.close_reasons r
  WHERE r.organization_id = p_organization_id
    AND NOT r.is_system
    AND (p_outcome IS NULL OR r.outcome = p_outcome)
    AND (p_include_inactive OR r.is_active)
  ORDER BY r.outcome, r.sort_order, r.label, r.code;
END;
$$;

COMMENT ON FUNCTION public.list_crm_close_reasons(TEXT, TEXT, BOOLEAN) IS
  '456: the owner close reasons of a workspace (never the system codes), seeded first, in their order.';

CREATE OR REPLACE FUNCTION public.set_crm_deal_close_fields()
RETURNS TRIGGER
LANGUAGE plpgsql
SET search_path = public, pg_temp
AS $$
BEGIN
  IF NEW.stage IN ('WON', 'LOST') THEN
    IF NEW.closed_by IS NULL AND (TG_OP = 'INSERT' OR NEW.stage IS DISTINCT FROM OLD.stage) THEN
      NEW.closed_by := CASE
        WHEN COALESCE(NULLIF(current_setting('app.crm_actor', TRUE), ''), 'system') = 'user' THEN 'owner'
        ELSE 'system'
      END;
    END IF;
  ELSE
    NEW.close_reason_code := NULL;
    NEW.close_reason_id := NULL;
    NEW.close_reason_text := NULL;
    NEW.close_competitor := NULL;
    NEW.close_contact_id := NULL;
    NEW.closed_by := NULL;
  END IF;

  RETURN NEW;
END;
$$;

DROP TRIGGER IF EXISTS trg_crm_deal_close_fields ON public.deals;
CREATE TRIGGER trg_crm_deal_close_fields
  BEFORE INSERT OR UPDATE ON public.deals
  FOR EACH ROW
  EXECUTE FUNCTION public.set_crm_deal_close_fields();

-- update_crm_deal(4): the body of 349 plus the close reason (marked "456").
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

COMMENT ON FUNCTION public.update_crm_deal(UUID, TEXT, TEXT, JSONB) IS
  'Service-role-only atomic deal mutation. 456: a close to WON or LOST needs close_reason_code (an active owner reason of that outcome); close_reason_text and close_competitor are optional.';

REVOKE ALL ON FUNCTION public.ensure_crm_close_reasons(TEXT) FROM PUBLIC, anon, authenticated;
REVOKE ALL ON FUNCTION public.list_crm_close_reasons(TEXT, TEXT, BOOLEAN) FROM PUBLIC, anon, authenticated;
REVOKE ALL ON FUNCTION public.set_crm_deal_close_fields() FROM PUBLIC, anon, authenticated;
REVOKE ALL ON FUNCTION public.update_crm_deal(UUID, TEXT, TEXT, JSONB) FROM PUBLIC, anon, authenticated;
GRANT EXECUTE ON FUNCTION public.ensure_crm_close_reasons(TEXT) TO service_role;
GRANT EXECUTE ON FUNCTION public.list_crm_close_reasons(TEXT, TEXT, BOOLEAN) TO service_role;
GRANT EXECUTE ON FUNCTION public.update_crm_deal(UUID, TEXT, TEXT, JSONB) TO service_role;
