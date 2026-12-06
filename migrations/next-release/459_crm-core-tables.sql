-- ============================================================
-- Migration: 459_crm-core-tables
-- Date:      2026-12-01
-- Purpose:   CRM build DB-4, part 1 (PLAN_SELLTON_CRM_CORE_2026_11_30 section 2 and 4.1, C9, C11, C16, C30;
--            contract docs/CONTRACT_CRM.md 2.1, 2.2, 2.6, 5.1, 5.2, 5.4). The core model's new tables:
--              offers, offer_files, pipelines, pipeline_stages, pipeline_offers, pipeline_materials, deal_lines,
--              deal_people, deal_labels, deal_label_links; campaigns.deal_pipeline_id and campaigns.deal_offer_id.
--            Helpers: crm_stage_meaning(stage) and crm_meaning_stage(meaning) between deals.stage and a meaning,
--            crm_meaning_probability(meaning), ensure_crm_default_pipeline(org): the workspace's "Sales" pipeline
--            with today's six stages (made once, idempotent; DB-5 and the deal trigger of 460 call it).
--            crm_deal_has_contact (457) also reads deal_people now (contract 3.4 item 1).
-- Projects:  selltonai-database/supabase (owner); selltonai (W-4 to W-7) and selltonai-modal (M-3 onward) read and
--            write these tables with the service role; LANE I maps Pipedrive pipelines, stages, products and
--            labels onto them.
-- Contract:  Additive. Ten new tables, two nullable columns on campaigns, five new functions, one replaced
--            (crm_deal_has_contact, same signature). No existing row changes.
-- Depends:   349 (deals), 457 (crm_deal_has_contact), public.organization_files, public.campaigns.
-- Rollback:  rollback/459_crm-core-tables.rollback.sql
-- ============================================================

SET LOCAL lock_timeout = '10s';

-- ------------------------------------------------------------
-- Meanings (contract 2.1)
-- ------------------------------------------------------------
CREATE OR REPLACE FUNCTION public.crm_stage_meaning(p_stage TEXT)
RETURNS TEXT
LANGUAGE sql
IMMUTABLE
PARALLEL SAFE
AS $$
  SELECT CASE UPPER(COALESCE(p_stage, ''))
    WHEN 'LEAD' THEN 'lead'
    WHEN 'MEETING_REQUESTED' THEN 'meeting_requested'
    WHEN 'MEETING_BOOKED' THEN 'meeting_booked'
    WHEN 'PRESENTATION' THEN 'presentation'
    WHEN 'NEGOTIATION' THEN 'negotiation'
    WHEN 'AGREEMENT' THEN 'agreement'
    ELSE NULL
  END;
$$;

CREATE OR REPLACE FUNCTION public.crm_meaning_stage(p_meaning TEXT)
RETURNS TEXT
LANGUAGE sql
IMMUTABLE
PARALLEL SAFE
AS $$
  SELECT CASE LOWER(COALESCE(p_meaning, ''))
    WHEN 'lead' THEN 'LEAD'
    WHEN 'meeting_requested' THEN 'MEETING_REQUESTED'
    WHEN 'meeting_booked' THEN 'MEETING_BOOKED'
    WHEN 'presentation' THEN 'PRESENTATION'
    WHEN 'negotiation' THEN 'NEGOTIATION'
    WHEN 'agreement' THEN 'AGREEMENT'
    ELSE NULL
  END;
$$;

CREATE OR REPLACE FUNCTION public.crm_meaning_probability(p_meaning TEXT)
RETURNS INTEGER
LANGUAGE sql
IMMUTABLE
PARALLEL SAFE
AS $$
  SELECT CASE LOWER(COALESCE(p_meaning, ''))
    WHEN 'lead' THEN 10
    WHEN 'meeting_requested' THEN 20
    WHEN 'meeting_booked' THEN 30
    WHEN 'presentation' THEN 50
    WHEN 'negotiation' THEN 70
    WHEN 'agreement' THEN 90
    ELSE NULL
  END;
$$;

-- ------------------------------------------------------------
-- Offers (contract 5.1)
-- ------------------------------------------------------------
CREATE TABLE IF NOT EXISTS public.offers (
  id UUID PRIMARY KEY DEFAULT gen_random_uuid(),
  organization_id TEXT NOT NULL REFERENCES public.organization(id) ON DELETE CASCADE,
  name TEXT NOT NULL,
  description TEXT,
  price NUMERIC(14, 2),
  currency TEXT,
  billing TEXT NOT NULL DEFAULT 'one_off',
  renewal_months INTEGER,
  is_active BOOLEAN NOT NULL DEFAULT TRUE,
  sort_order INTEGER NOT NULL DEFAULT 0,
  source TEXT NOT NULL DEFAULT 'sellton',
  created_at TIMESTAMPTZ NOT NULL DEFAULT NOW(),
  updated_at TIMESTAMPTZ NOT NULL DEFAULT NOW(),
  CONSTRAINT offers_name_check CHECK (BTRIM(name) <> '' AND LENGTH(name) <= 200),
  CONSTRAINT offers_description_check CHECK (description IS NULL OR LENGTH(description) <= 2000),
  CONSTRAINT offers_price_check CHECK (price IS NULL OR price >= 0),
  CONSTRAINT offers_currency_check CHECK (currency IS NULL OR currency ~ '^[A-Z]{3}$'),
  CONSTRAINT offers_price_needs_currency CHECK (price IS NULL OR currency IS NOT NULL),
  CONSTRAINT offers_billing_check CHECK (billing IN ('one_off', 'recurring')),
  CONSTRAINT offers_renewal_check CHECK (
    (billing = 'recurring' AND (renewal_months IS NULL OR renewal_months BETWEEN 1 AND 60))
    OR (billing = 'one_off' AND renewal_months IS NULL)
  ),
  CONSTRAINT offers_source_check CHECK (source IN ('sellton', 'import', 'crm_sync'))
);
CREATE UNIQUE INDEX IF NOT EXISTS idx_offers_org_name ON public.offers (organization_id, LOWER(name));
CREATE INDEX IF NOT EXISTS idx_offers_org_list ON public.offers (organization_id, is_active, sort_order);

CREATE TABLE IF NOT EXISTS public.offer_files (
  offer_id UUID NOT NULL REFERENCES public.offers(id) ON DELETE CASCADE,
  organization_id TEXT NOT NULL REFERENCES public.organization(id) ON DELETE CASCADE,
  organization_file_id UUID NOT NULL REFERENCES public.organization_files(id) ON DELETE CASCADE,
  kind TEXT NOT NULL DEFAULT 'document',
  created_at TIMESTAMPTZ NOT NULL DEFAULT NOW(),
  PRIMARY KEY (offer_id, organization_file_id),
  CONSTRAINT offer_files_kind_check CHECK (kind IN ('document', 'material'))
);
CREATE INDEX IF NOT EXISTS idx_offer_files_file ON public.offer_files (organization_file_id);

-- ------------------------------------------------------------
-- Pipelines and stages (contract 2.2, 5.2)
-- ------------------------------------------------------------
CREATE TABLE IF NOT EXISTS public.pipelines (
  id UUID PRIMARY KEY DEFAULT gen_random_uuid(),
  organization_id TEXT NOT NULL REFERENCES public.organization(id) ON DELETE CASCADE,
  name TEXT NOT NULL,
  kind TEXT NOT NULL DEFAULT 'new_business',
  state TEXT NOT NULL DEFAULT 'active',
  is_default BOOLEAN NOT NULL DEFAULT FALSE,
  ai_context TEXT,
  ai_context_drafted_at TIMESTAMPTZ,
  followups_enabled BOOLEAN NOT NULL DEFAULT TRUE,
  sort_order INTEGER NOT NULL DEFAULT 0,
  source TEXT NOT NULL DEFAULT 'sellton',
  closed_to_new_at TIMESTAMPTZ,
  archived_at TIMESTAMPTZ,
  created_by_user_id TEXT REFERENCES public."user"(id) ON DELETE SET NULL,
  created_at TIMESTAMPTZ NOT NULL DEFAULT NOW(),
  updated_at TIMESTAMPTZ NOT NULL DEFAULT NOW(),
  CONSTRAINT pipelines_name_check CHECK (BTRIM(name) <> '' AND LENGTH(name) <= 80),
  CONSTRAINT pipelines_kind_check CHECK (kind IN ('new_business', 'upsell', 'renewal')),
  CONSTRAINT pipelines_state_check CHECK (state IN ('active', 'closed_to_new', 'archived')),
  CONSTRAINT pipelines_default_is_active CHECK (NOT is_default OR state = 'active'),
  CONSTRAINT pipelines_ai_context_check CHECK (ai_context IS NULL OR LENGTH(ai_context) <= 4000),
  CONSTRAINT pipelines_source_check CHECK (source IN ('sellton', 'import', 'crm_sync'))
);
CREATE UNIQUE INDEX IF NOT EXISTS idx_pipelines_org_name ON public.pipelines (organization_id, LOWER(name));
CREATE UNIQUE INDEX IF NOT EXISTS idx_pipelines_one_default ON public.pipelines (organization_id) WHERE is_default;
CREATE INDEX IF NOT EXISTS idx_pipelines_org_state ON public.pipelines (organization_id, state, sort_order);

CREATE TABLE IF NOT EXISTS public.pipeline_stages (
  id UUID PRIMARY KEY DEFAULT gen_random_uuid(),
  organization_id TEXT NOT NULL REFERENCES public.organization(id) ON DELETE CASCADE,
  pipeline_id UUID NOT NULL REFERENCES public.pipelines(id) ON DELETE CASCADE,
  name TEXT NOT NULL,
  meaning TEXT NOT NULL,
  position INTEGER NOT NULL,
  probability INTEGER NOT NULL,
  created_at TIMESTAMPTZ NOT NULL DEFAULT NOW(),
  updated_at TIMESTAMPTZ NOT NULL DEFAULT NOW(),
  CONSTRAINT pipeline_stages_name_check CHECK (BTRIM(name) <> '' AND LENGTH(name) <= 60),
  CONSTRAINT pipeline_stages_meaning_check CHECK (
    meaning IN ('lead', 'meeting_requested', 'meeting_booked', 'presentation', 'negotiation', 'agreement')
  ),
  CONSTRAINT pipeline_stages_position_check CHECK (position >= 0),
  CONSTRAINT pipeline_stages_probability_check CHECK (probability BETWEEN 0 AND 100),
  CONSTRAINT pipeline_stages_position_key UNIQUE (pipeline_id, position) DEFERRABLE INITIALLY DEFERRED
);
CREATE INDEX IF NOT EXISTS idx_pipeline_stages_pipeline_meaning ON public.pipeline_stages (pipeline_id, meaning, position);

CREATE TABLE IF NOT EXISTS public.pipeline_offers (
  pipeline_id UUID NOT NULL REFERENCES public.pipelines(id) ON DELETE CASCADE,
  offer_id UUID NOT NULL REFERENCES public.offers(id) ON DELETE CASCADE,
  organization_id TEXT NOT NULL REFERENCES public.organization(id) ON DELETE CASCADE,
  created_at TIMESTAMPTZ NOT NULL DEFAULT NOW(),
  PRIMARY KEY (pipeline_id, offer_id)
);
CREATE INDEX IF NOT EXISTS idx_pipeline_offers_offer ON public.pipeline_offers (offer_id);

CREATE TABLE IF NOT EXISTS public.pipeline_materials (
  pipeline_id UUID NOT NULL REFERENCES public.pipelines(id) ON DELETE CASCADE,
  organization_file_id UUID NOT NULL REFERENCES public.organization_files(id) ON DELETE CASCADE,
  organization_id TEXT NOT NULL REFERENCES public.organization(id) ON DELETE CASCADE,
  position INTEGER NOT NULL DEFAULT 0,
  created_at TIMESTAMPTZ NOT NULL DEFAULT NOW(),
  PRIMARY KEY (pipeline_id, organization_file_id)
);

-- C30: the pipeline (and offer) a play's deals go to; NULL on a play made before phase 2 = the default pipeline.
ALTER TABLE public.campaigns
  ADD COLUMN IF NOT EXISTS deal_pipeline_id UUID REFERENCES public.pipelines(id) ON DELETE RESTRICT,
  ADD COLUMN IF NOT EXISTS deal_offer_id UUID REFERENCES public.offers(id) ON DELETE SET NULL;
CREATE INDEX IF NOT EXISTS idx_campaigns_deal_pipeline ON public.campaigns (deal_pipeline_id) WHERE deal_pipeline_id IS NOT NULL;

-- ------------------------------------------------------------
-- Deal lines, people, labels (contract 2.6, 5.4)
-- ------------------------------------------------------------
CREATE TABLE IF NOT EXISTS public.deal_lines (
  id UUID PRIMARY KEY DEFAULT gen_random_uuid(),
  organization_id TEXT NOT NULL REFERENCES public.organization(id) ON DELETE CASCADE,
  deal_id UUID NOT NULL REFERENCES public.deals(id) ON DELETE CASCADE,
  offer_id UUID REFERENCES public.offers(id) ON DELETE SET NULL,
  name TEXT NOT NULL,
  quantity NUMERIC(14, 3) NOT NULL DEFAULT 1,
  unit_price NUMERIC(14, 2) NOT NULL DEFAULT 0,
  discount_percent NUMERIC(5, 2) NOT NULL DEFAULT 0,
  position INTEGER NOT NULL DEFAULT 0,
  created_at TIMESTAMPTZ NOT NULL DEFAULT NOW(),
  updated_at TIMESTAMPTZ NOT NULL DEFAULT NOW(),
  CONSTRAINT deal_lines_name_check CHECK (BTRIM(name) <> '' AND LENGTH(name) <= 200),
  CONSTRAINT deal_lines_quantity_check CHECK (quantity > 0),
  CONSTRAINT deal_lines_unit_price_check CHECK (unit_price >= 0),
  CONSTRAINT deal_lines_discount_check CHECK (discount_percent BETWEEN 0 AND 100)
);
CREATE INDEX IF NOT EXISTS idx_deal_lines_deal ON public.deal_lines (deal_id, position);
CREATE INDEX IF NOT EXISTS idx_deal_lines_org_offer ON public.deal_lines (organization_id, offer_id) WHERE offer_id IS NOT NULL;

CREATE TABLE IF NOT EXISTS public.deal_people (
  deal_id UUID NOT NULL REFERENCES public.deals(id) ON DELETE CASCADE,
  organization_id TEXT NOT NULL REFERENCES public.organization(id) ON DELETE CASCADE,
  contact_id UUID NOT NULL REFERENCES public.contacts(id) ON DELETE CASCADE,
  role TEXT NOT NULL DEFAULT 'other',
  added_by TEXT NOT NULL DEFAULT 'system',
  created_at TIMESTAMPTZ NOT NULL DEFAULT NOW(),
  PRIMARY KEY (deal_id, contact_id),
  CONSTRAINT deal_people_role_check CHECK (
    role IN ('decision_maker', 'champion', 'user', 'influencer', 'blocker', 'other')
  ),
  CONSTRAINT deal_people_added_by_check CHECK (added_by IN ('system', 'user', 'import', 'crm_sync'))
);
CREATE INDEX IF NOT EXISTS idx_deal_people_org_contact ON public.deal_people (organization_id, contact_id);

CREATE TABLE IF NOT EXISTS public.deal_labels (
  id UUID PRIMARY KEY DEFAULT gen_random_uuid(),
  organization_id TEXT NOT NULL REFERENCES public.organization(id) ON DELETE CASCADE,
  name TEXT NOT NULL,
  color TEXT,
  sort_order INTEGER NOT NULL DEFAULT 0,
  is_active BOOLEAN NOT NULL DEFAULT TRUE,
  source TEXT NOT NULL DEFAULT 'sellton',
  created_at TIMESTAMPTZ NOT NULL DEFAULT NOW(),
  updated_at TIMESTAMPTZ NOT NULL DEFAULT NOW(),
  CONSTRAINT deal_labels_name_check CHECK (BTRIM(name) <> '' AND LENGTH(name) <= 40),
  CONSTRAINT deal_labels_color_check CHECK (color IS NULL OR color ~ '^#[0-9a-f]{6}$'),
  CONSTRAINT deal_labels_source_check CHECK (source IN ('sellton', 'import', 'crm_sync'))
);
CREATE UNIQUE INDEX IF NOT EXISTS idx_deal_labels_org_name ON public.deal_labels (organization_id, LOWER(name));

CREATE TABLE IF NOT EXISTS public.deal_label_links (
  deal_id UUID NOT NULL REFERENCES public.deals(id) ON DELETE CASCADE,
  label_id UUID NOT NULL REFERENCES public.deal_labels(id) ON DELETE CASCADE,
  organization_id TEXT NOT NULL REFERENCES public.organization(id) ON DELETE CASCADE,
  created_at TIMESTAMPTZ NOT NULL DEFAULT NOW(),
  PRIMARY KEY (deal_id, label_id)
);
CREATE INDEX IF NOT EXISTS idx_deal_label_links_label ON public.deal_label_links (label_id, deal_id);

-- ------------------------------------------------------------
-- Security pattern (contract 1.4) on every new table
-- ------------------------------------------------------------
DO $$
DECLARE
  v_table TEXT;
BEGIN
  FOREACH v_table IN ARRAY ARRAY['offers', 'offer_files', 'pipelines', 'pipeline_stages', 'pipeline_offers',
                                  'pipeline_materials', 'deal_lines', 'deal_people', 'deal_labels', 'deal_label_links']
  LOOP
    EXECUTE FORMAT('ALTER TABLE public.%I ENABLE ROW LEVEL SECURITY', v_table);
    EXECUTE FORMAT('REVOKE ALL ON TABLE public.%I FROM anon, authenticated', v_table);
    EXECUTE FORMAT('GRANT ALL ON TABLE public.%I TO service_role', v_table);
  END LOOP;
END $$;

-- ------------------------------------------------------------
-- The default pipeline "Sales" with today's six stages (contract 5.2; DB-5 and 460's deal trigger call it)
-- ------------------------------------------------------------
CREATE OR REPLACE FUNCTION public.ensure_crm_default_pipeline(p_organization_id TEXT)
RETURNS UUID
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = public, pg_temp
AS $$
DECLARE
  v_pipeline_id UUID;
BEGIN
  IF p_organization_id IS NULL THEN
    RETURN NULL;
  END IF;

  SELECT p.id INTO v_pipeline_id
  FROM public.pipelines p
  WHERE p.organization_id = p_organization_id AND p.is_default;

  IF v_pipeline_id IS NOT NULL THEN
    RETURN v_pipeline_id;
  END IF;

  IF NOT EXISTS (SELECT 1 FROM public.organization o WHERE o.id = p_organization_id) THEN
    RETURN NULL;
  END IF;

  -- Serialise the first creation per workspace (two deals of a new workspace may arrive at once).
  PERFORM pg_advisory_xact_lock(HASHTEXT('crm_default_pipeline:' || p_organization_id));

  SELECT p.id INTO v_pipeline_id
  FROM public.pipelines p
  WHERE p.organization_id = p_organization_id AND p.is_default;

  IF v_pipeline_id IS NOT NULL THEN
    RETURN v_pipeline_id;
  END IF;

  -- A workspace that already has a pipeline named "Sales" (not default) gets it made the default.
  SELECT p.id INTO v_pipeline_id
  FROM public.pipelines p
  WHERE p.organization_id = p_organization_id AND LOWER(p.name) = 'sales' AND p.state = 'active';

  IF v_pipeline_id IS NOT NULL THEN
    UPDATE public.pipelines SET is_default = TRUE, updated_at = NOW() WHERE id = v_pipeline_id;
    RETURN v_pipeline_id;
  END IF;

  INSERT INTO public.pipelines (organization_id, name, kind, state, is_default, sort_order, source)
  VALUES (p_organization_id, 'Sales', 'new_business', 'active', TRUE, 0, 'sellton')
  RETURNING id INTO v_pipeline_id;

  INSERT INTO public.pipeline_stages (organization_id, pipeline_id, name, meaning, position, probability)
  SELECT p_organization_id, v_pipeline_id, seed.name, seed.meaning, seed.position,
         public.crm_meaning_probability(seed.meaning)
  FROM (VALUES
    ('Lead', 'lead', 0),
    ('Meeting requested', 'meeting_requested', 1),
    ('Meeting booked', 'meeting_booked', 2),
    ('Presentation', 'presentation', 3),
    ('Negotiation', 'negotiation', 4),
    ('Agreement', 'agreement', 5)
  ) AS seed(name, meaning, position);

  RETURN v_pipeline_id;
END;
$$;

COMMENT ON FUNCTION public.ensure_crm_default_pipeline(TEXT) IS
  '459 (CRM DB-4): the workspace''s default pipeline id; makes "Sales" with today''s six stages (meanings lead to agreement, probabilities 10 to 90) the first time. Idempotent.';

-- The stage of a pipeline for a meaning: the first stage with that meaning, else the nearest earlier meaning,
-- else the pipeline's first stage (contract 4.8 rule for moves; used by 460's trigger and DB-5).
CREATE OR REPLACE FUNCTION public.crm_pipeline_stage_for_meaning(p_pipeline_id UUID, p_meaning TEXT)
RETURNS UUID
LANGUAGE sql
STABLE
SECURITY DEFINER
SET search_path = public, pg_temp
AS $$
  SELECT s.id
  FROM public.pipeline_stages s
  WHERE s.pipeline_id = p_pipeline_id
  ORDER BY
    CASE
      WHEN s.meaning = p_meaning THEN 0
      WHEN public.crm_deal_stage_level(public.crm_meaning_stage(s.meaning))
           < public.crm_deal_stage_level(public.crm_meaning_stage(p_meaning)) THEN 1
      ELSE 2
    END,
    CASE
      WHEN public.crm_deal_stage_level(public.crm_meaning_stage(s.meaning))
           < public.crm_deal_stage_level(public.crm_meaning_stage(p_meaning))
      THEN -public.crm_deal_stage_level(public.crm_meaning_stage(s.meaning))
      ELSE 0
    END,
    s.position
  LIMIT 1;
$$;

-- 457's deal person, now also a deal_people row (contract 3.4 item 1).
CREATE OR REPLACE FUNCTION public.crm_deal_has_contact(p_deal_id UUID, p_contact_id UUID)
RETURNS BOOLEAN
LANGUAGE sql
STABLE
SECURITY DEFINER
SET search_path = public, pg_temp
AS $$
  SELECT EXISTS (
    SELECT 1 FROM public.deals d
    WHERE d.id = p_deal_id
      AND (d.primary_contact_id = p_contact_id OR d.stage_contact_id = p_contact_id)
  )
  OR EXISTS (
    SELECT 1 FROM public.deal_people dp
    WHERE dp.deal_id = p_deal_id
      AND dp.contact_id = p_contact_id
  )
  OR EXISTS (
    SELECT 1 FROM public.deal_activities a
    WHERE a.deal_id = p_deal_id
      AND a.contact_id = p_contact_id
      AND a.activity_type IN ('email_out', 'linkedin_out', 'note', 'call_connected', 'linkedin_connected', 'task_completed')
  )
  OR EXISTS (
    SELECT 1 FROM public.tasks t
    WHERE t.deal_id = p_deal_id
      AND t.contact_id = p_contact_id
  );
$$;

REVOKE ALL ON FUNCTION public.crm_stage_meaning(TEXT) FROM PUBLIC, anon, authenticated;
REVOKE ALL ON FUNCTION public.crm_meaning_stage(TEXT) FROM PUBLIC, anon, authenticated;
REVOKE ALL ON FUNCTION public.crm_meaning_probability(TEXT) FROM PUBLIC, anon, authenticated;
REVOKE ALL ON FUNCTION public.ensure_crm_default_pipeline(TEXT) FROM PUBLIC, anon, authenticated;
REVOKE ALL ON FUNCTION public.crm_pipeline_stage_for_meaning(UUID, TEXT) FROM PUBLIC, anon, authenticated;
REVOKE ALL ON FUNCTION public.crm_deal_has_contact(UUID, UUID) FROM PUBLIC, anon, authenticated;
GRANT EXECUTE ON FUNCTION public.crm_stage_meaning(TEXT) TO service_role;
GRANT EXECUTE ON FUNCTION public.crm_meaning_stage(TEXT) TO service_role;
GRANT EXECUTE ON FUNCTION public.crm_meaning_probability(TEXT) TO service_role;
GRANT EXECUTE ON FUNCTION public.ensure_crm_default_pipeline(TEXT) TO service_role;
GRANT EXECUTE ON FUNCTION public.crm_pipeline_stage_for_meaning(UUID, TEXT) TO service_role;
GRANT EXECUTE ON FUNCTION public.crm_deal_has_contact(UUID, UUID) TO service_role;
