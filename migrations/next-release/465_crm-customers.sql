-- ============================================================
-- Migration: 465_crm-customers
-- Date:      2026-12-01
-- Purpose:   CRM build DB-8 (PLAN_SELLTON_CRM_CORE_2026_11_30 4.6, C14, C15; A to Z plan 10.4 DB-8; contract
--            docs/CONTRACT_CRM.md 5.5 and 5.7). A company becomes a customer when a deal is Won, or by hand, and
--            stops being one by hand. Customers are left out of new-business plays.
--              1. companies: is_customer (default false), customer_since, customer_source (won_deal, manual,
--                 crm_sync, import, onboarding), customer_ended_at; index (organization_id) where is_customer.
--              2. company_offers: the offers a customer owns (one open row per company and offer), with the deal
--                 that sold it, since, the renewal date of a recurring offer, and the end.
--              3. Trigger on deals: a deal that becomes Won marks its company a customer (C14; since = the close
--                 date; source won_deal, or import or crm_sync for a deal of that source) and adds an owned offer for
--                 each of its lines with an offer. A company already a customer keeps its since and source.
--              4. set_crm_company_customer(org, company, actor, is_customer, source): by hand (manual, onboarding)
--                 or by a connector (crm_sync, import). Off sets customer_ended_at; owned offers are kept.
--              5. crm_scope_excludes_customers(org, campaign, company_ids): the customers among the companies when
--                 the play's pipeline is new_business (C15); none for an upsell or renewal play.
--              6. Backfill: every company with a Won deal becomes a customer, since its first Won close.
-- Projects:  selltonai-database/supabase (owner); selltonai (W-8: Customers tab, chip, owned offers, onboarding
--            question) and selltonai-modal (M-5: campaign_scope.py calls crm_scope_excludes_customers).
-- Contract:  Additive. Four nullable or defaulted columns on companies, one table, one trigger, three functions.
--            The backfill writes only the four new columns.
-- Depends:   459 (offers, deal_lines), 460, 461 (deals.source_kind, pipeline_id NOT NULL), 462 (one open deal per
--            pipeline; DB-8 follows DB-6 in plan 10.4).
-- Rollback:  rollback/465_crm-customers.rollback.sql
-- ============================================================

SET LOCAL lock_timeout = '10s';

-- 1. Customer columns on companies ------------------------------------------------------------------------------
ALTER TABLE public.companies ADD COLUMN IF NOT EXISTS is_customer BOOLEAN NOT NULL DEFAULT FALSE;
ALTER TABLE public.companies ADD COLUMN IF NOT EXISTS customer_since DATE;
ALTER TABLE public.companies ADD COLUMN IF NOT EXISTS customer_source TEXT;
ALTER TABLE public.companies ADD COLUMN IF NOT EXISTS customer_ended_at DATE;

DO $$
BEGIN
  IF NOT EXISTS (SELECT 1 FROM pg_constraint WHERE conname = 'companies_customer_source_check') THEN
    ALTER TABLE public.companies ADD CONSTRAINT companies_customer_source_check CHECK (
      customer_source IS NULL OR customer_source IN ('won_deal', 'manual', 'crm_sync', 'import', 'onboarding')
    ) NOT VALID;
    ALTER TABLE public.companies VALIDATE CONSTRAINT companies_customer_source_check;
  END IF;
END $$;

CREATE INDEX IF NOT EXISTS idx_companies_customers
  ON public.companies (organization_id) WHERE is_customer;

-- 2. Owned offers ------------------------------------------------------------------------------------------------
CREATE TABLE IF NOT EXISTS public.company_offers (
  id UUID PRIMARY KEY DEFAULT gen_random_uuid(),
  organization_id TEXT NOT NULL REFERENCES public.organization(id) ON DELETE CASCADE,
  company_id UUID NOT NULL REFERENCES public.companies(id) ON DELETE CASCADE,
  offer_id UUID NOT NULL REFERENCES public.offers(id) ON DELETE RESTRICT,
  deal_id UUID REFERENCES public.deals(id) ON DELETE SET NULL,
  since DATE NOT NULL DEFAULT CURRENT_DATE,
  renewal_date DATE,
  ended_at DATE,
  source TEXT NOT NULL DEFAULT 'manual',
  created_at TIMESTAMPTZ NOT NULL DEFAULT NOW(),
  CONSTRAINT company_offers_source_check CHECK (source IN ('won_deal', 'manual', 'crm_sync', 'import', 'onboarding')),
  CONSTRAINT company_offers_ended_check CHECK (ended_at IS NULL OR ended_at >= since)
);

CREATE UNIQUE INDEX IF NOT EXISTS idx_company_offers_one_open
  ON public.company_offers (company_id, offer_id) WHERE ended_at IS NULL;
CREATE INDEX IF NOT EXISTS idx_company_offers_renewal
  ON public.company_offers (organization_id, renewal_date) WHERE ended_at IS NULL;
CREATE INDEX IF NOT EXISTS idx_company_offers_company
  ON public.company_offers (organization_id, company_id);
CREATE INDEX IF NOT EXISTS idx_company_offers_offer
  ON public.company_offers (offer_id);
CREATE INDEX IF NOT EXISTS idx_company_offers_deal
  ON public.company_offers (deal_id) WHERE deal_id IS NOT NULL;

ALTER TABLE public.company_offers ENABLE ROW LEVEL SECURITY;
REVOKE ALL ON public.company_offers FROM anon, authenticated;
GRANT ALL ON public.company_offers TO service_role;

-- Company, offer and deal in the row's workspace (as 460's check_crm_deal_child_scope).
CREATE OR REPLACE FUNCTION public.check_crm_company_offer_scope()
RETURNS TRIGGER
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = public, pg_temp
AS $$
BEGIN
  IF NOT EXISTS (
    SELECT 1 FROM public.companies c WHERE c.id = NEW.company_id AND c.organization_id = NEW.organization_id
  ) THEN
    RAISE EXCEPTION 'Company is not in this workspace' USING ERRCODE = '23514', DETAIL = 'company_other_workspace';
  END IF;
  IF NOT EXISTS (
    SELECT 1 FROM public.offers o WHERE o.id = NEW.offer_id AND o.organization_id = NEW.organization_id
  ) THEN
    RAISE EXCEPTION 'Offer is not in this workspace' USING ERRCODE = '23514', DETAIL = 'offer_other_workspace';
  END IF;
  IF NEW.deal_id IS NOT NULL AND NOT EXISTS (
    SELECT 1 FROM public.deals d WHERE d.id = NEW.deal_id AND d.organization_id = NEW.organization_id
  ) THEN
    RAISE EXCEPTION 'Deal is not in this workspace' USING ERRCODE = '23514', DETAIL = 'deal_other_workspace';
  END IF;
  RETURN NEW;
END;
$$;

DROP TRIGGER IF EXISTS trg_crm_company_offer_scope ON public.company_offers;
CREATE TRIGGER trg_crm_company_offer_scope
  BEFORE INSERT OR UPDATE OF organization_id, company_id, offer_id, deal_id ON public.company_offers
  FOR EACH ROW
  EXECUTE FUNCTION public.check_crm_company_offer_scope();

-- 3. A Won deal makes a customer (C14) ---------------------------------------------------------------------------
-- Shared by the trigger and the backfill: marks the company and adds the owned offers of the deal's lines.
CREATE OR REPLACE FUNCTION public.crm_mark_customer_from_won_deal(p_deal_id UUID)
RETURNS VOID
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = public, pg_temp
AS $$
DECLARE
  v_deal public.deals;
  v_since DATE;
  v_source TEXT;
BEGIN
  SELECT * INTO v_deal FROM public.deals WHERE id = p_deal_id;
  IF NOT FOUND OR v_deal.stage <> 'WON' OR v_deal.company_id IS NULL THEN
    RETURN;
  END IF;

  v_since := COALESCE(v_deal.closed_at, NOW())::DATE;
  v_source := CASE v_deal.source_kind WHEN 'import' THEN 'import' WHEN 'crm_sync' THEN 'crm_sync' ELSE 'won_deal' END;

  -- A company already a customer keeps its since and source; one that ended is a customer again from this win.
  UPDATE public.companies c
  SET is_customer = TRUE,
      customer_since = CASE WHEN c.is_customer THEN COALESCE(c.customer_since, v_since) ELSE v_since END,
      customer_source = CASE WHEN c.is_customer THEN COALESCE(c.customer_source, v_source) ELSE v_source END,
      customer_ended_at = NULL
  WHERE c.id = v_deal.company_id
    AND c.organization_id = v_deal.organization_id
    AND (NOT c.is_customer OR c.customer_since IS NULL OR c.customer_source IS NULL OR c.customer_ended_at IS NOT NULL);

  INSERT INTO public.company_offers (organization_id, company_id, offer_id, deal_id, since, renewal_date, source)
  SELECT DISTINCT ON (l.offer_id)
         v_deal.organization_id,
         v_deal.company_id,
         l.offer_id,
         v_deal.id,
         v_since,
         CASE WHEN o.billing = 'recurring' AND o.renewal_months IS NOT NULL
              THEN (v_since + MAKE_INTERVAL(months => o.renewal_months))::DATE END,
         v_source
  FROM public.deal_lines l
  JOIN public.offers o ON o.id = l.offer_id AND o.organization_id = v_deal.organization_id
  WHERE l.deal_id = v_deal.id
    AND l.offer_id IS NOT NULL
  ORDER BY l.offer_id, l.position, l.id
  ON CONFLICT (company_id, offer_id) WHERE ended_at IS NULL DO NOTHING;
END;
$$;

COMMENT ON FUNCTION public.crm_mark_customer_from_won_deal(UUID) IS
  '465 (C14): a Won deal marks its company a customer (since the close date; source won_deal, import or crm_sync by the deal''s source_kind; an existing customer keeps since and source) and adds an owned offer per offer on its lines (a recurring offer gets its renewal date). Idempotent.';

CREATE OR REPLACE FUNCTION public.crm_deal_won_customer()
RETURNS TRIGGER
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = public, pg_temp
AS $$
BEGIN
  IF NEW.stage = 'WON' AND (TG_OP = 'INSERT' OR OLD.stage IS DISTINCT FROM 'WON') THEN
    PERFORM public.crm_mark_customer_from_won_deal(NEW.id);
  END IF;
  RETURN NULL;
END;
$$;

DROP TRIGGER IF EXISTS trg_crm_deal_won_customer ON public.deals;
CREATE TRIGGER trg_crm_deal_won_customer
  AFTER INSERT OR UPDATE OF stage ON public.deals
  FOR EACH ROW
  EXECUTE FUNCTION public.crm_deal_won_customer();

-- 4. By hand or by a connector -----------------------------------------------------------------------------------
CREATE OR REPLACE FUNCTION public.set_crm_company_customer(
  p_organization_id TEXT,
  p_company_id UUID,
  p_actor_user_id TEXT,
  p_is_customer BOOLEAN,
  p_source TEXT DEFAULT 'manual'
)
RETURNS JSONB
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = public, pg_temp
AS $$
DECLARE
  v_company RECORD;
BEGIN
  IF p_organization_id IS NULL OR p_company_id IS NULL OR p_is_customer IS NULL THEN
    RAISE EXCEPTION 'Workspace, company and the customer flag are required'
      USING ERRCODE = '22023', DETAIL = 'input_missing';
  END IF;
  IF COALESCE(p_source, 'manual') NOT IN ('manual', 'onboarding', 'crm_sync', 'import') THEN
    RAISE EXCEPTION 'Unsupported customer source' USING ERRCODE = '22023', DETAIL = 'source_invalid',
      HINT = JSONB_BUILD_OBJECT('source', p_source)::TEXT;
  END IF;
  IF p_actor_user_id IS NOT NULL AND NOT EXISTS (
    SELECT 1 FROM public.user_organizations uo
    WHERE uo.organization_id = p_organization_id AND uo.user_id = p_actor_user_id
  ) THEN
    RAISE EXCEPTION 'Actor is not a workspace member' USING ERRCODE = '23514', DETAIL = 'actor_other_workspace';
  END IF;

  SELECT c.id, c.is_customer INTO v_company
  FROM public.companies c
  WHERE c.id = p_company_id AND c.organization_id = p_organization_id
  FOR UPDATE;
  IF NOT FOUND THEN
    RAISE EXCEPTION 'Company not found' USING ERRCODE = 'P0002', DETAIL = 'company_not_found';
  END IF;

  IF p_is_customer AND NOT v_company.is_customer THEN
    UPDATE public.companies
    SET is_customer = TRUE,
        customer_since = CURRENT_DATE,
        customer_source = COALESCE(p_source, 'manual'),
        customer_ended_at = NULL
    WHERE id = p_company_id;
  ELSIF NOT p_is_customer AND v_company.is_customer THEN
    UPDATE public.companies
    SET is_customer = FALSE,
        customer_ended_at = CURRENT_DATE
    WHERE id = p_company_id;
  END IF;

  RETURN (
    SELECT JSONB_BUILD_OBJECT(
      'company_id', c.id, 'is_customer', c.is_customer, 'customer_since', c.customer_since,
      'customer_source', c.customer_source, 'customer_ended_at', c.customer_ended_at,
      'changed', c.is_customer IS DISTINCT FROM v_company.is_customer
    )
    FROM public.companies c WHERE c.id = p_company_id
  );
END;
$$;

COMMENT ON FUNCTION public.set_crm_company_customer(TEXT, UUID, TEXT, BOOLEAN, TEXT) IS
  '465 (C14): a company marked a customer by hand (manual), from the onboarding question (onboarding) or by a connector (crm_sync, import), or no longer a customer (customer_ended_at today; owned offers are kept). Setting the same value again changes nothing. Returns the four columns and changed.';

-- 5. Customers out of new-business plays (C15) --------------------------------------------------------------------
CREATE OR REPLACE FUNCTION public.crm_scope_excludes_customers(
  p_organization_id TEXT,
  p_campaign_id UUID,
  p_company_ids UUID[] DEFAULT NULL
)
RETURNS UUID[]
LANGUAGE plpgsql
STABLE
SECURITY DEFINER
SET search_path = public, pg_temp
AS $$
DECLARE
  v_campaign_found BOOLEAN;
  v_kind TEXT;
BEGIN
  SELECT TRUE, p.kind INTO v_campaign_found, v_kind
  FROM public.campaigns cp
  LEFT JOIN public.pipelines p
    ON p.organization_id = cp.organization_id
   AND (p.id = cp.deal_pipeline_id OR (cp.deal_pipeline_id IS NULL AND p.is_default))
  WHERE cp.id = p_campaign_id AND cp.organization_id = p_organization_id;

  IF v_campaign_found IS NULL THEN
    RAISE EXCEPTION 'Play not found' USING ERRCODE = 'P0002', DETAIL = 'campaign_not_found';
  END IF;

  -- A play with no pipeline yet in a workspace with no pipeline reads as new business (the default "Sales").
  IF COALESCE(v_kind, 'new_business') <> 'new_business' THEN
    RETURN ARRAY[]::UUID[];
  END IF;

  RETURN ARRAY(
    SELECT c.id
    FROM public.companies c
    WHERE c.organization_id = p_organization_id
      AND c.is_customer
      AND (p_company_ids IS NULL OR c.id = ANY (p_company_ids))
    ORDER BY c.id
  );
END;
$$;

COMMENT ON FUNCTION public.crm_scope_excludes_customers(TEXT, UUID, UUID[]) IS
  '465 (C15): the customers among p_company_ids (all customers when NULL) that a play must leave out: its pipeline (deal_pipeline_id, else the default) is new_business. An upsell or renewal play leaves none out.';

-- 6. Backfill: every company with a Won deal is a customer (C14 holds for deals won before this migration) ---------
DO $$
DECLARE
  v_deal RECORD;
BEGIN
  FOR v_deal IN
    SELECT d.id
    FROM public.deals d
    WHERE d.stage = 'WON'
    ORDER BY d.organization_id, d.company_id, d.closed_at NULLS LAST, d.id
  LOOP
    PERFORM public.crm_mark_customer_from_won_deal(v_deal.id);
  END LOOP;
END $$;

-- Grants (contract house rule 4) ---------------------------------------------------------------------------------
REVOKE ALL ON FUNCTION public.check_crm_company_offer_scope() FROM PUBLIC, anon, authenticated;
REVOKE ALL ON FUNCTION public.crm_mark_customer_from_won_deal(UUID) FROM PUBLIC, anon, authenticated;
REVOKE ALL ON FUNCTION public.crm_deal_won_customer() FROM PUBLIC, anon, authenticated;
REVOKE ALL ON FUNCTION public.set_crm_company_customer(TEXT, UUID, TEXT, BOOLEAN, TEXT) FROM PUBLIC, anon, authenticated;
REVOKE ALL ON FUNCTION public.crm_scope_excludes_customers(TEXT, UUID, UUID[]) FROM PUBLIC, anon, authenticated;
GRANT EXECUTE ON FUNCTION public.set_crm_company_customer(TEXT, UUID, TEXT, BOOLEAN, TEXT) TO service_role;
GRANT EXECUTE ON FUNCTION public.crm_scope_excludes_customers(TEXT, UUID, UUID[]) TO service_role;
GRANT EXECUTE ON FUNCTION public.crm_mark_customer_from_won_deal(UUID) TO service_role;
