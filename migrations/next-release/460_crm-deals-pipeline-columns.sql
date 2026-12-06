-- ============================================================
-- Migration: 460_crm-deals-pipeline-columns
-- Date:      2026-12-01
-- Purpose:   CRM build DB-4, part 2 (PLAN_SELLTON_CRM_CORE_2026_11_30 4.1; A to Z plan 9.1, 9.5; contract 5.3).
--              1. deals gains pipeline_id, pipeline_stage_id, expected_close_date, source_kind, source_signal_id,
--                 next_nurture_at, and the health columns last_inbound_at, last_outbound_at, people_engaged,
--                 last_reply_sentiment, overdue_tasks (written by Modal from M-7 and M-10; nothing writes them here).
--              2. Any three-letter currency on deals, organization_settings, update_crm_deal and create_crm_deal
--                 (one change for both plans, Pipedrive D15).
--              3. Trigger trg_crm_deal_pipeline_sync keeps deals.stage and pipeline_stage_id in step (house rule 9):
--                 a deal with no pipeline goes to the workspace's default pipeline; a stage written the old way
--                 (projection, update_crm_deal, Modal) picks the pipeline's stage for that meaning (the nearest
--                 earlier meaning when the pipeline lacks it, and then deals.stage follows that stage); a
--                 pipeline_stage_id written the new way sets deals.stage from its meaning. source_kind is set on
--                 insert when empty (contract 2.5).
--              4. The main person always has a deal_people row (trg_crm_deal_main_person); deals.amount is the sum
--                 of the lines while a deal has lines (trg_crm_deal_lines_amount); deal_lines, deal_people and
--                 deal_label_links must belong to the deal's workspace (trg_crm_deal_child_scope).
--              5. Indexes of plan 9.1: one open deal per company per pipeline, built BESIDE today's one per company
--                 (dropped in 462, DB-6, after every reader is moved); the board, the owner, the reports, the
--                 forecast and the follow-up due read.
--              6. update_crm_deal accepts expected_close_date.
-- Projects:  selltonai-database/supabase (owner); selltonai and selltonai-modal read the new columns from DB-6 on.
-- Contract:  Additive columns (nullable or with a default), widened checks, three triggers, six indexes. Every
--            existing reader of deals.stage keeps working: the stage of a default-pipeline deal is unchanged.
--            New deals get pipeline_id and pipeline_stage_id from now on; old deals get them in 461 (DB-5).
--            Production: the six indexes on deals need the runbook of contract house rule 8 (no CONCURRENTLY in the
--            runner); stage has 155 deals.
-- Depends:   349, 354, 456 (update_crm_deal), 459, 421 (company_signals).
-- Rollback:  rollback/460_crm-deals-pipeline-columns.rollback.sql
-- ============================================================

SET LOCAL lock_timeout = '10s';

-- 1. Columns ---------------------------------------------------------------------------------------------------
ALTER TABLE public.deals
  ADD COLUMN IF NOT EXISTS pipeline_id UUID REFERENCES public.pipelines(id) ON DELETE RESTRICT,
  ADD COLUMN IF NOT EXISTS pipeline_stage_id UUID REFERENCES public.pipeline_stages(id) ON DELETE RESTRICT,
  ADD COLUMN IF NOT EXISTS expected_close_date DATE,
  ADD COLUMN IF NOT EXISTS source_kind TEXT,
  ADD COLUMN IF NOT EXISTS source_signal_id BIGINT REFERENCES public.company_signals(brain_signal_id) ON DELETE SET NULL,
  ADD COLUMN IF NOT EXISTS next_nurture_at TIMESTAMPTZ,
  ADD COLUMN IF NOT EXISTS last_inbound_at TIMESTAMPTZ,
  ADD COLUMN IF NOT EXISTS last_outbound_at TIMESTAMPTZ,
  ADD COLUMN IF NOT EXISTS people_engaged INTEGER NOT NULL DEFAULT 0,
  ADD COLUMN IF NOT EXISTS last_reply_sentiment TEXT,
  ADD COLUMN IF NOT EXISTS overdue_tasks INTEGER NOT NULL DEFAULT 0;

DO $$
BEGIN
  IF NOT EXISTS (SELECT 1 FROM pg_constraint WHERE conname = 'deals_source_kind_check') THEN
    ALTER TABLE public.deals ADD CONSTRAINT deals_source_kind_check CHECK (
      source_kind IS NULL OR source_kind IN ('play', 'signal', 'inbound', 'manual', 'import', 'crm_sync')
    );
  END IF;
  IF NOT EXISTS (SELECT 1 FROM pg_constraint WHERE conname = 'deals_health_counts_check') THEN
    ALTER TABLE public.deals ADD CONSTRAINT deals_health_counts_check CHECK (people_engaged >= 0 AND overdue_tasks >= 0);
  END IF;
END $$;

COMMENT ON COLUMN public.deals.pipeline_id IS '460: the deal''s pipeline; NULL only on deals written before 460 until 461 backfills them.';
COMMENT ON COLUMN public.deals.pipeline_stage_id IS '460: the pipeline stage; its meaning equals deals.stage while open; kept (the last open stage) when WON or LOST.';
COMMENT ON COLUMN public.deals.source_kind IS '460: play, signal, inbound, manual, import or crm_sync (contract 2.5). creation_source stays as it is.';
COMMENT ON COLUMN public.deals.next_nurture_at IS '460: when the next timed follow-up is due; set by Modal (M-7) from the pipeline''s preferences. NULL = not due by time.';

-- 2. Any three-letter currency ------------------------------------------------------------------------------------
ALTER TABLE public.deals DROP CONSTRAINT IF EXISTS deals_currency_check_v2_next;
ALTER TABLE public.deals ADD CONSTRAINT deals_currency_check_v2_next CHECK (currency ~ '^[A-Z]{3}$') NOT VALID;
ALTER TABLE public.deals VALIDATE CONSTRAINT deals_currency_check_v2_next;
ALTER TABLE public.deals DROP CONSTRAINT IF EXISTS deals_currency_check;
ALTER TABLE public.deals RENAME CONSTRAINT deals_currency_check_v2_next TO deals_currency_check;

ALTER TABLE public.organization_settings DROP CONSTRAINT IF EXISTS organization_settings_default_deal_currency_check_v2_next;
ALTER TABLE public.organization_settings ADD CONSTRAINT organization_settings_default_deal_currency_check_v2_next
  CHECK (default_deal_currency ~ '^[A-Z]{3}$') NOT VALID;
ALTER TABLE public.organization_settings VALIDATE CONSTRAINT organization_settings_default_deal_currency_check_v2_next;
ALTER TABLE public.organization_settings DROP CONSTRAINT IF EXISTS organization_settings_default_deal_currency_check;
ALTER TABLE public.organization_settings
  RENAME CONSTRAINT organization_settings_default_deal_currency_check_v2_next TO organization_settings_default_deal_currency_check;

-- 3. Stage and pipeline stage in step ------------------------------------------------------------------------------
CREATE OR REPLACE FUNCTION public.set_crm_deal_pipeline_fields()
RETURNS TRIGGER
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = public, pg_temp
AS $$
DECLARE
  v_meaning TEXT;
  v_stage_meaning TEXT;
BEGIN
  IF TG_OP = 'INSERT' AND NEW.source_kind IS NULL THEN
    NEW.source_kind := CASE WHEN NEW.creation_source = 'manual' THEN 'manual' ELSE 'play' END;
  END IF;

  IF NEW.pipeline_id IS NULL THEN
    NEW.pipeline_id := public.ensure_crm_default_pipeline(NEW.organization_id);
  ELSIF TG_OP = 'INSERT' OR NEW.pipeline_id IS DISTINCT FROM OLD.pipeline_id THEN
    IF NOT EXISTS (
      SELECT 1 FROM public.pipelines p WHERE p.id = NEW.pipeline_id AND p.organization_id = NEW.organization_id
    ) THEN
      RAISE EXCEPTION 'Pipeline is not in this workspace'
        USING ERRCODE = '23514', DETAIL = 'pipeline_other_workspace';
    END IF;
  END IF;

  IF NEW.pipeline_stage_id IS NOT NULL THEN
    SELECT s.meaning INTO v_stage_meaning
    FROM public.pipeline_stages s
    WHERE s.id = NEW.pipeline_stage_id AND s.pipeline_id = NEW.pipeline_id;
  END IF;

  IF NEW.stage IN ('WON', 'LOST') THEN
    -- Closed: the last open stage stays; a stage of another pipeline is dropped to the pipeline's stage for the
    -- last open meaning when known.
    IF NEW.pipeline_stage_id IS NOT NULL AND v_stage_meaning IS NULL THEN
      NEW.pipeline_stage_id := CASE
        WHEN TG_OP = 'UPDATE' AND OLD.stage NOT IN ('WON', 'LOST')
          THEN public.crm_pipeline_stage_for_meaning(NEW.pipeline_id, public.crm_stage_meaning(OLD.stage))
        ELSE NULL
      END;
    END IF;
    RETURN NEW;
  END IF;

  v_meaning := public.crm_stage_meaning(NEW.stage);

  IF TG_OP = 'UPDATE'
     AND NEW.pipeline_stage_id IS DISTINCT FROM OLD.pipeline_stage_id
     AND NEW.pipeline_stage_id IS NOT NULL
     AND NEW.stage IS NOT DISTINCT FROM OLD.stage THEN
    -- The new way: a stage of the pipeline was chosen; deals.stage follows its meaning.
    IF v_stage_meaning IS NULL THEN
      RAISE EXCEPTION 'Stage is not in the deal''s pipeline'
        USING ERRCODE = '23514', DETAIL = 'stage_other_pipeline';
    END IF;
    NEW.stage := public.crm_meaning_stage(v_stage_meaning);
    RETURN NEW;
  END IF;

  -- The old way (projection, update_crm_deal, Modal): the pipeline's stage for deals.stage's meaning.
  IF v_stage_meaning IS DISTINCT FROM v_meaning THEN
    NEW.pipeline_stage_id := public.crm_pipeline_stage_for_meaning(NEW.pipeline_id, v_meaning);
    SELECT s.meaning INTO v_stage_meaning FROM public.pipeline_stages s WHERE s.id = NEW.pipeline_stage_id;
    -- House rule 9: deals.stage is always the meaning of the pipeline stage (a pipeline that lacks the meaning
    -- holds the deal at its nearest earlier stage).
    IF v_stage_meaning IS NOT NULL THEN
      NEW.stage := public.crm_meaning_stage(v_stage_meaning);
    END IF;
  END IF;

  RETURN NEW;
END;
$$;

DROP TRIGGER IF EXISTS trg_crm_deal_pipeline_sync ON public.deals;
CREATE TRIGGER trg_crm_deal_pipeline_sync
  BEFORE INSERT OR UPDATE ON public.deals
  FOR EACH ROW
  EXECUTE FUNCTION public.set_crm_deal_pipeline_fields();

-- 4. Main person row, lines amount, child scope ---------------------------------------------------------------------
CREATE OR REPLACE FUNCTION public.keep_crm_deal_main_person()
RETURNS TRIGGER
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = public, pg_temp
AS $$
BEGIN
  IF NEW.primary_contact_id IS NOT NULL
     AND (TG_OP = 'INSERT' OR NEW.primary_contact_id IS DISTINCT FROM OLD.primary_contact_id) THEN
    -- Only a person of the deal's own workspace (legacy rows are never allowed to fail a deal write here).
    INSERT INTO public.deal_people (deal_id, organization_id, contact_id, role, added_by)
    SELECT NEW.id, NEW.organization_id, NEW.primary_contact_id, 'other', 'system'
    WHERE EXISTS (
      SELECT 1 FROM public.contacts c WHERE c.id = NEW.primary_contact_id AND c.organization_id = NEW.organization_id
    )
    ON CONFLICT (deal_id, contact_id) DO NOTHING;
  END IF;
  RETURN NEW;
END;
$$;

DROP TRIGGER IF EXISTS trg_crm_deal_main_person ON public.deals;
CREATE TRIGGER trg_crm_deal_main_person
  AFTER INSERT OR UPDATE OF primary_contact_id ON public.deals
  FOR EACH ROW
  EXECUTE FUNCTION public.keep_crm_deal_main_person();

CREATE OR REPLACE FUNCTION public.check_crm_deal_child_scope()
RETURNS TRIGGER
LANGUAGE plpgsql
SET search_path = public, pg_temp
AS $$
BEGIN
  IF NOT EXISTS (SELECT 1 FROM public.deals d WHERE d.id = NEW.deal_id AND d.organization_id = NEW.organization_id) THEN
    RAISE EXCEPTION 'Deal is not in this workspace' USING ERRCODE = '23514', DETAIL = 'deal_other_workspace';
  END IF;
  -- One branch per table: plpgsql resolves NEW's fields even inside a false AND, so no field is read on a table
  -- that lacks it.
  IF TG_TABLE_NAME = 'deal_lines' THEN
    IF NEW.offer_id IS NOT NULL AND NOT EXISTS (
      SELECT 1 FROM public.offers o WHERE o.id = NEW.offer_id AND o.organization_id = NEW.organization_id
    ) THEN
      RAISE EXCEPTION 'Offer is not in this workspace' USING ERRCODE = '23514', DETAIL = 'offer_other_workspace';
    END IF;
  ELSIF TG_TABLE_NAME = 'deal_label_links' THEN
    IF NOT EXISTS (
      SELECT 1 FROM public.deal_labels l WHERE l.id = NEW.label_id AND l.organization_id = NEW.organization_id
    ) THEN
      RAISE EXCEPTION 'Label is not in this workspace' USING ERRCODE = '23514', DETAIL = 'label_other_workspace';
    END IF;
  ELSIF TG_TABLE_NAME = 'deal_people' THEN
    IF NOT EXISTS (
      SELECT 1 FROM public.contacts c WHERE c.id = NEW.contact_id AND c.organization_id = NEW.organization_id
    ) THEN
      RAISE EXCEPTION 'Person is not in this workspace' USING ERRCODE = '23514', DETAIL = 'contact_other_workspace';
    END IF;
  END IF;
  RETURN NEW;
END;
$$;

DROP TRIGGER IF EXISTS trg_crm_deal_child_scope ON public.deal_lines;
CREATE TRIGGER trg_crm_deal_child_scope BEFORE INSERT OR UPDATE ON public.deal_lines
  FOR EACH ROW EXECUTE FUNCTION public.check_crm_deal_child_scope();
DROP TRIGGER IF EXISTS trg_crm_deal_child_scope ON public.deal_people;
CREATE TRIGGER trg_crm_deal_child_scope BEFORE INSERT OR UPDATE ON public.deal_people
  FOR EACH ROW EXECUTE FUNCTION public.check_crm_deal_child_scope();
DROP TRIGGER IF EXISTS trg_crm_deal_child_scope ON public.deal_label_links;
CREATE TRIGGER trg_crm_deal_child_scope BEFORE INSERT OR UPDATE ON public.deal_label_links
  FOR EACH ROW EXECUTE FUNCTION public.check_crm_deal_child_scope();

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

DROP TRIGGER IF EXISTS trg_crm_deal_lines_amount ON public.deal_lines;
CREATE TRIGGER trg_crm_deal_lines_amount
  AFTER INSERT OR UPDATE OR DELETE ON public.deal_lines
  FOR EACH ROW
  EXECUTE FUNCTION public.sum_crm_deal_lines();

-- 5. Indexes (plan 9.1) ---------------------------------------------------------------------------------------------
CREATE UNIQUE INDEX IF NOT EXISTS idx_deals_one_open_per_company_pipeline
  ON public.deals (organization_id, company_id, pipeline_id) WHERE closed_at IS NULL;
CREATE INDEX IF NOT EXISTS idx_deals_board
  ON public.deals (organization_id, pipeline_id, pipeline_stage_id, stage_updated_at DESC);
CREATE INDEX IF NOT EXISTS idx_deals_owner_pipeline_open
  ON public.deals (organization_id, owner_user_id, pipeline_id) WHERE closed_at IS NULL;
CREATE INDEX IF NOT EXISTS idx_deals_pipeline_closed
  ON public.deals (organization_id, pipeline_id, closed_at);
CREATE INDEX IF NOT EXISTS idx_deals_expected_close_open
  ON public.deals (organization_id, expected_close_date) WHERE closed_at IS NULL;
CREATE INDEX IF NOT EXISTS idx_deals_next_nurture_due
  ON public.deals (next_nurture_at) WHERE closed_at IS NULL AND nurture_enabled;

-- 6. update_crm_deal (456's body plus expected_close_date and any currency) and create_crm_deal (354's body, any
--    currency) ----------------------------------------------------------------------------------------------------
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

  -- 460: any three-letter code (contract 5.3).
  IF COALESCE(p_currency, '') !~ '^[A-Z]{3}$' THEN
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

COMMENT ON FUNCTION public.update_crm_deal(UUID, TEXT, TEXT, JSONB) IS
  'Service-role-only atomic deal mutation. 456: a close to WON or LOST needs close_reason_code. 460: any three-letter currency; expected_close_date.';

REVOKE ALL ON FUNCTION public.update_crm_deal(UUID, TEXT, TEXT, JSONB) FROM PUBLIC, anon, authenticated;
GRANT EXECUTE ON FUNCTION public.update_crm_deal(UUID, TEXT, TEXT, JSONB) TO service_role;
REVOKE ALL ON FUNCTION public.create_crm_deal(TEXT, UUID, UUID, UUID, TEXT, TEXT, TEXT, NUMERIC, TEXT, TEXT)
  FROM PUBLIC, anon, authenticated;
GRANT EXECUTE ON FUNCTION public.create_crm_deal(TEXT, UUID, UUID, UUID, TEXT, TEXT, TEXT, NUMERIC, TEXT, TEXT)
  TO service_role;
REVOKE ALL ON FUNCTION public.set_crm_deal_pipeline_fields() FROM PUBLIC, anon, authenticated;
REVOKE ALL ON FUNCTION public.keep_crm_deal_main_person() FROM PUBLIC, anon, authenticated;
REVOKE ALL ON FUNCTION public.check_crm_deal_child_scope() FROM PUBLIC, anon, authenticated;
REVOKE ALL ON FUNCTION public.sum_crm_deal_lines() FROM PUBLIC, anon, authenticated;
