-- ============================================================
-- Migration: 463_crm-holds-per-pipeline
-- Date:      2026-12-01
-- Purpose:   CRM build DB-6, second half (PLAN_SELLTON_CRM_CORE_2026_11_30 4.3, 4.5, 4.8; C12, C38; A to Z plan 10.4
--            DB-6; contract docs/CONTRACT_CRM.md 5.7).
--              1. deal_hold_companies (452) gains p_pipeline_id UUID DEFAULT NULL, the pipeline of the play being
--                 filled, and four columns: pipeline_id, company_held, hold_reason, held_contact_ids.
--                 With a pipeline: a company is held from that pipeline as today (an open deal, or a deal closed
--                 within 365 days); from another pipeline only by an open deal at Negotiation or Agreement
--                 ('late_stage') or a Lost deal within 90 days ('lost_recently'); any other open deal of another
--                 pipeline holds only its people (company_held false, 'deal_people').
--                 Without a pipeline: today's answer (every open deal, every deal closed within 365 days).
--                 Both: a deal closed by age frees at once (452, Q2); a closed deal of an archived pipeline no longer
--                 holds for 365 days, only a Lost one for 90 (C38). Before any archive the answer without a pipeline
--                 is row for row 452's, with the new columns added.
--              2. crm_company_open_deal_owners(org, company_ids): one row per company and deal owner with that
--                 owner's open deals, so a signal reaches each owner once (plan 4.3 last line).
--            The signals scope (signal_scope_companies, 441) reads "the company has a deal" as a UNION of company
--            ids and needs no change: a company with deals in two pipelines is watched once.
-- Projects:  selltonai-database/supabase (owner); selltonai-modal (deal_hold.py, campaign_scope.py, M-5; the signal
--            router, M-4) and selltonai (src/lib/play-availability.ts, W-3) pass the play's pipeline.
-- Contract:  deal_hold_companies keeps its name, its first three arguments and its first seven columns; callers that
--            pass no pipeline get today's rows. The three-argument form is dropped so a call by name finds one
--            function. One new function.
-- Depends:   452, 459 (pipelines, deal_people), 460, 461 (pipeline_id NOT NULL), 462.
-- Rollback:  rollback/463_crm-holds-per-pipeline.rollback.sql
-- ============================================================

SET LOCAL lock_timeout = '10s';

DROP FUNCTION IF EXISTS public.deal_hold_companies(TEXT, UUID[], TIMESTAMPTZ);

CREATE OR REPLACE FUNCTION public.deal_hold_companies(
  p_organization_id TEXT,
  p_company_ids UUID[] DEFAULT NULL,
  p_now TIMESTAMPTZ DEFAULT NOW(),
  p_pipeline_id UUID DEFAULT NULL
)
RETURNS TABLE (
  company_id UUID,
  deal_id UUID,
  deal_name TEXT,
  stage TEXT,
  closed_at TIMESTAMPTZ,
  free_on TIMESTAMPTZ,
  primary_contact_id UUID,
  pipeline_id UUID,
  company_held BOOLEAN,
  hold_reason TEXT,
  held_contact_ids UUID[]
)
LANGUAGE plpgsql
STABLE
SECURITY DEFINER
SET search_path = public, pg_temp
AS $$
BEGIN
  IF p_pipeline_id IS NOT NULL AND NOT EXISTS (
    SELECT 1 FROM public.pipelines p WHERE p.id = p_pipeline_id AND p.organization_id = p_organization_id
  ) THEN
    RAISE EXCEPTION 'Pipeline not found' USING ERRCODE = 'P0002', DETAIL = 'pipeline_not_found';
  END IF;

  RETURN QUERY
  WITH deal_rows AS (
    SELECT d.company_id, d.id, d.name, d.stage, d.closed_at, d.primary_contact_id, d.stage_contact_id,
           d.pipeline_id, d.updated_at,
           (p_pipeline_id IS NULL OR d.pipeline_id = p_pipeline_id) AS same_pipeline,
           COALESCE(p.state = 'archived', FALSE) AS archived,
           (d.closed_at IS NOT NULL AND EXISTS (
             SELECT 1
             FROM public.deal_activities a
             WHERE a.deal_id = d.id
               AND a.activity_type = 'aged_close'
               AND a.created_at >= d.closed_at - INTERVAL '1 minute'
           )) AS aged
    FROM public.deals d
    LEFT JOIN public.pipelines p ON p.id = d.pipeline_id
    WHERE d.organization_id = p_organization_id
      AND (p_company_ids IS NULL OR d.company_id = ANY (p_company_ids))
      AND (d.closed_at IS NULL OR d.closed_at > p_now - INTERVAL '365 days')
  ),
  judged AS (
    SELECT r.*,
           CASE
             WHEN r.closed_at IS NULL AND r.same_pipeline THEN 'open_deal'
             WHEN r.closed_at IS NULL AND r.stage IN ('NEGOTIATION', 'AGREEMENT') THEN 'late_stage'
             WHEN r.closed_at IS NULL THEN 'deal_people'
             WHEN r.aged THEN NULL
             WHEN r.same_pipeline AND NOT r.archived THEN 'closed_deal'
             WHEN r.stage = 'LOST' AND r.closed_at > p_now - INTERVAL '90 days' THEN 'lost_recently'
             ELSE NULL
           END AS reason
    FROM deal_rows r
  )
  SELECT j.company_id,
         j.id,
         j.name,
         j.stage,
         j.closed_at,
         CASE j.reason
           WHEN 'closed_deal' THEN j.closed_at + INTERVAL '365 days'
           WHEN 'lost_recently' THEN j.closed_at + INTERVAL '90 days'
           ELSE NULL
         END,
         j.primary_contact_id,
         j.pipeline_id,
         j.reason <> 'deal_people',
         j.reason,
         ARRAY(
           SELECT DISTINCT person.contact_id
           FROM (
             SELECT dp.contact_id FROM public.deal_people dp WHERE dp.deal_id = j.id
             UNION ALL SELECT j.primary_contact_id
             UNION ALL SELECT j.stage_contact_id
           ) person
           WHERE person.contact_id IS NOT NULL
           ORDER BY person.contact_id
         )
  FROM judged j
  WHERE j.reason IS NOT NULL
  ORDER BY j.company_id, (j.reason <> 'deal_people') DESC, j.closed_at NULLS FIRST, j.updated_at DESC;
END;
$$;

COMMENT ON FUNCTION public.deal_hold_companies(TEXT, UUID[], TIMESTAMPTZ, UUID) IS
  '452, per pipeline by 463 (C12, C38): with p_pipeline_id, held from that pipeline by an open deal or one closed within 365 days; from another pipeline by an open deal at Negotiation or Agreement or a Lost deal within 90 days; another open deal holds only its people (company_held false). Without a pipeline, today''s rule. A deal closed by age frees at once; a closed deal of an archived pipeline holds only as Lost within 90 days. hold_reason: open_deal, closed_deal, late_stage, lost_recently, deal_people.';

-- Each owner of an open deal once (plan 4.3: a signal goes to the owner of each open deal once).
CREATE OR REPLACE FUNCTION public.crm_company_open_deal_owners(
  p_organization_id TEXT,
  p_company_ids UUID[]
)
RETURNS TABLE (
  company_id UUID,
  owner_user_id TEXT,
  deal_id UUID,
  deal_ids UUID[]
)
LANGUAGE sql
STABLE
SECURITY DEFINER
SET search_path = public, pg_temp
AS $$
  SELECT d.company_id,
         d.owner_user_id,
         (ARRAY_AGG(d.id ORDER BY d.last_activity_at DESC NULLS LAST, d.stage_updated_at DESC NULLS LAST, d.id))[1],
         ARRAY_AGG(d.id ORDER BY d.last_activity_at DESC NULLS LAST, d.stage_updated_at DESC NULLS LAST, d.id)
  FROM public.deals d
  WHERE d.organization_id = p_organization_id
    AND d.company_id = ANY (COALESCE(p_company_ids, ARRAY[]::UUID[]))
    AND d.closed_at IS NULL
  GROUP BY d.company_id, d.owner_user_id
  ORDER BY d.company_id, d.owner_user_id NULLS LAST;
$$;

COMMENT ON FUNCTION public.crm_company_open_deal_owners(TEXT, UUID[]) IS
  '463 (DB-6, plan 4.3): one row per company and owner of its open deals; deal_id = that owner''s deal with the latest activity, deal_ids = all of them. A deal without an owner gives one row with owner_user_id NULL.';

REVOKE ALL ON FUNCTION public.deal_hold_companies(TEXT, UUID[], TIMESTAMPTZ, UUID) FROM PUBLIC, anon, authenticated;
REVOKE ALL ON FUNCTION public.crm_company_open_deal_owners(TEXT, UUID[]) FROM PUBLIC, anon, authenticated;
GRANT EXECUTE ON FUNCTION public.deal_hold_companies(TEXT, UUID[], TIMESTAMPTZ, UUID) TO service_role;
GRANT EXECUTE ON FUNCTION public.crm_company_open_deal_owners(TEXT, UUID[]) TO service_role;
