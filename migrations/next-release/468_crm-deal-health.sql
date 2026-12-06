-- ============================================================
-- Migration: 468_crm-deal-health
-- Date:      2026-12-01
-- Purpose:   CRM build DB-10, part 2 (core plan 5.5 "Deal health", C32; A to Z plan 9.5 and 10.4 DB-10; contract
--            docs/CONTRACT_CRM.md 6.3 and section 13 item 6).
--              1. pipeline_stage_stats: per pipeline stage, the median days deals spent in it and the sample size,
--                 from the stage paths of deal_records (467) closed in the last p_days (default 365).
--              2. refresh_crm_stage_stats(p_organization_id, p_pipeline_id, p_now, p_days): refreshes one pipeline
--                 (M-10's nightly pass calls it for pipelines with a close that day).
--              3. crm_deal_health(p_organization_id, p_deal_ids, p_now): arithmetic on the deal row and its stage's
--                 median only (no model, no activity read): on_track, slowing or at_risk with the facts.
--                 at_risk: days in stage over 2 times the stage median (sample 5 or more), or no two-way touch in
--                          30 days, or the last reply negative.
--                 slowing: days in stage over the median (sample 5 or more), or no two-way touch in 14 days, or an
--                          overdue task.
--                 The deal columns are 460's (last_inbound_at, last_outbound_at, people_engaged,
--                 last_reply_sentiment, overdue_tasks; written by Modal) and 349's stage_updated_at.
-- Projects:  selltonai-database/supabase (owner); selltonai-modal (M-10 refreshes the stats, the deal writer reads
--            health); selltonai app (W-11 board card and drawer).
-- Contract:  Additive. One table, two functions. No change to an existing table or function.
-- Depends:   467 (deal_records.stage_path), 459 (pipeline_stages), 460 (health columns), 349 (stage_updated_at).
-- Rollback:  rollback/468_crm-deal-health.rollback.sql
-- ============================================================

SET LOCAL lock_timeout = '10s';

CREATE TABLE IF NOT EXISTS public.pipeline_stage_stats (
  pipeline_stage_id UUID PRIMARY KEY REFERENCES public.pipeline_stages(id) ON DELETE CASCADE,
  organization_id TEXT NOT NULL REFERENCES public.organization(id) ON DELETE CASCADE,
  pipeline_id UUID NOT NULL REFERENCES public.pipelines(id) ON DELETE CASCADE,
  median_days NUMERIC(8, 1),
  sample_size INTEGER NOT NULL DEFAULT 0,
  refreshed_at TIMESTAMPTZ NOT NULL DEFAULT NOW(),
  CONSTRAINT pipeline_stage_stats_sample_check CHECK (sample_size >= 0)
);
CREATE INDEX IF NOT EXISTS idx_pipeline_stage_stats_pipeline ON public.pipeline_stage_stats (pipeline_id);

ALTER TABLE public.pipeline_stage_stats ENABLE ROW LEVEL SECURITY;
REVOKE ALL ON public.pipeline_stage_stats FROM anon, authenticated;
GRANT ALL ON public.pipeline_stage_stats TO service_role;

COMMENT ON TABLE public.pipeline_stage_stats IS
  '468 (CRM DB-10, C32): median days in each stage from the closed deals'' stage paths; read by crm_deal_health.';

-- ------------------------------------------------------------
-- refresh_crm_stage_stats(p_organization_id, p_pipeline_id, p_now, p_days) returns integer (stages written)
-- Every stage of the pipeline gets a row; a stage with no sample has median NULL and sample 0.
-- Refusals: 22023 input_invalid (p_days 1 to 3650); P0002 pipeline_not_found.
-- ------------------------------------------------------------
CREATE OR REPLACE FUNCTION public.refresh_crm_stage_stats(
  p_organization_id TEXT,
  p_pipeline_id UUID,
  p_now TIMESTAMPTZ DEFAULT NOW(),
  p_days INTEGER DEFAULT 365
)
RETURNS INTEGER
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = public, pg_temp
AS $$
DECLARE
  v_count INTEGER;
BEGIN
  IF p_now IS NULL OR p_days IS NULL OR p_days < 1 OR p_days > 3650 THEN
    RAISE EXCEPTION 'p_now and p_days of 1 to 3650 are required' USING ERRCODE = '22023', DETAIL = 'input_invalid';
  END IF;
  IF NOT EXISTS (
    SELECT 1 FROM public.pipelines p WHERE p.id = p_pipeline_id AND p.organization_id = p_organization_id
  ) THEN
    RAISE EXCEPTION 'Pipeline not found' USING ERRCODE = 'P0002', DETAIL = 'pipeline_not_found';
  END IF;

  INSERT INTO public.pipeline_stage_stats AS s (pipeline_stage_id, organization_id, pipeline_id, median_days, sample_size, refreshed_at)
  SELECT st.id, p_organization_id, p_pipeline_id,
         ROUND((PERCENTILE_CONT(0.5) WITHIN GROUP (ORDER BY visit.days))::NUMERIC, 1),
         COUNT(visit.days)::INTEGER,
         p_now
  FROM public.pipeline_stages st
  LEFT JOIN (
    SELECT (item.value->>'stage_id')::UUID AS stage_id, (item.value->>'days')::NUMERIC AS days
    FROM public.deal_records r
    CROSS JOIN LATERAL JSONB_ARRAY_ELEMENTS(r.stage_path) AS item(value)
    WHERE r.organization_id = p_organization_id
      AND r.pipeline_id = p_pipeline_id
      AND r.closed_at > p_now - MAKE_INTERVAL(days => p_days)
      AND r.closed_at <= p_now
      AND item.value->>'stage_id' IS NOT NULL
      AND item.value->>'days' IS NOT NULL
  ) visit ON visit.stage_id = st.id
  WHERE st.pipeline_id = p_pipeline_id AND st.organization_id = p_organization_id
  GROUP BY st.id
  ON CONFLICT (pipeline_stage_id) DO UPDATE SET
    median_days = EXCLUDED.median_days,
    sample_size = EXCLUDED.sample_size,
    refreshed_at = EXCLUDED.refreshed_at;
  GET DIAGNOSTICS v_count = ROW_COUNT;
  RETURN v_count;
END;
$$;

-- ------------------------------------------------------------
-- crm_deal_health(p_organization_id, p_deal_ids, p_now) returns (deal_id, state, facts)
-- One row per open deal of this workspace in the list (closed and other workspaces' deals give no row).
-- facts: days_in_stage, stage_median_days, stage_sample_size, days_since_two_way, two_way_from ('reply' from
-- last_inbound_at, else 'created' from the deal's created_at), days_since_outbound, last_reply_sentiment,
-- overdue_tasks, people_engaged, reasons (codes of every rule that fired, at_risk ones first).
-- Refusals: 22023 input_invalid (NULL list, more than 500 ids, NULL p_now).
-- ------------------------------------------------------------
CREATE OR REPLACE FUNCTION public.crm_deal_health(
  p_organization_id TEXT,
  p_deal_ids UUID[],
  p_now TIMESTAMPTZ DEFAULT NOW()
)
RETURNS TABLE (deal_id UUID, state TEXT, facts JSONB)
LANGUAGE plpgsql
STABLE
SECURITY DEFINER
SET search_path = public, pg_temp
AS $$
BEGIN
  IF p_deal_ids IS NULL OR CARDINALITY(p_deal_ids) > 500 OR p_now IS NULL THEN
    RAISE EXCEPTION 'At most 500 deal ids and p_now are required' USING ERRCODE = '22023', DETAIL = 'input_invalid';
  END IF;

  RETURN QUERY
  WITH base AS (
    SELECT d.id,
           ROUND((EXTRACT(EPOCH FROM (p_now - d.stage_updated_at)) / 86400.0)::NUMERIC, 1) AS days_in_stage,
           CASE WHEN COALESCE(s.sample_size, 0) >= 5 THEN s.median_days END AS median_days,
           COALESCE(s.sample_size, 0) AS sample_size,
           ROUND((EXTRACT(EPOCH FROM (p_now - COALESCE(d.last_inbound_at, d.created_at))) / 86400.0)::NUMERIC, 1) AS days_two_way,
           CASE WHEN d.last_inbound_at IS NOT NULL THEN 'reply' ELSE 'created' END AS two_way_from,
           ROUND((EXTRACT(EPOCH FROM (p_now - d.last_outbound_at)) / 86400.0)::NUMERIC, 1) AS days_outbound,
           LOWER(NULLIF(BTRIM(d.last_reply_sentiment), '')) AS sentiment,
           d.overdue_tasks,
           d.people_engaged
    FROM public.deals d
    LEFT JOIN public.pipeline_stage_stats s
      ON s.pipeline_stage_id = d.pipeline_stage_id AND s.organization_id = d.organization_id
    WHERE d.organization_id = p_organization_id
      AND d.id = ANY (p_deal_ids)
      AND d.closed_at IS NULL
  ),
  judged AS (
    SELECT b.*,
           ARRAY_REMOVE(ARRAY[
             CASE WHEN b.median_days IS NOT NULL AND b.days_in_stage > 2 * b.median_days THEN 'stage_over_2x_median' END,
             CASE WHEN b.days_two_way > 30 THEN 'no_two_way_30_days' END,
             CASE WHEN b.sentiment = 'negative' THEN 'last_reply_negative' END
           ], NULL) AS risk,
           ARRAY_REMOVE(ARRAY[
             CASE WHEN b.median_days IS NOT NULL AND b.days_in_stage > b.median_days
                       AND NOT (b.days_in_stage > 2 * b.median_days) THEN 'stage_over_median' END,
             CASE WHEN b.days_two_way > 14 AND NOT (b.days_two_way > 30) THEN 'no_two_way_14_days' END,
             CASE WHEN b.overdue_tasks > 0 THEN 'overdue_tasks' END
           ], NULL) AS slow
    FROM base b
  )
  SELECT j.id,
         CASE WHEN CARDINALITY(j.risk) > 0 THEN 'at_risk'
              WHEN CARDINALITY(j.slow) > 0 THEN 'slowing'
              ELSE 'on_track' END,
         JSONB_BUILD_OBJECT(
           'days_in_stage', j.days_in_stage,
           'stage_median_days', j.median_days,
           'stage_sample_size', j.sample_size,
           'days_since_two_way', j.days_two_way,
           'two_way_from', j.two_way_from,
           'days_since_outbound', j.days_outbound,
           'last_reply_sentiment', j.sentiment,
           'overdue_tasks', j.overdue_tasks,
           'people_engaged', j.people_engaged,
           'reasons', TO_JSONB(j.risk || j.slow)
         )
  FROM judged j
  ORDER BY j.id;
END;
$$;

COMMENT ON FUNCTION public.refresh_crm_stage_stats(TEXT, UUID, TIMESTAMPTZ, INTEGER) IS
  '468 (CRM DB-10): median days per stage of one pipeline from deal_records closed in the last p_days.';
COMMENT ON FUNCTION public.crm_deal_health(TEXT, UUID[], TIMESTAMPTZ) IS
  '468 (CRM DB-10, C32): on_track, slowing or at_risk with the facts, for up to 500 open deals; contract 13 item 6.';

REVOKE ALL ON FUNCTION public.refresh_crm_stage_stats(TEXT, UUID, TIMESTAMPTZ, INTEGER) FROM PUBLIC, anon, authenticated;
REVOKE ALL ON FUNCTION public.crm_deal_health(TEXT, UUID[], TIMESTAMPTZ) FROM PUBLIC, anon, authenticated;
GRANT EXECUTE ON FUNCTION public.refresh_crm_stage_stats(TEXT, UUID, TIMESTAMPTZ, INTEGER) TO service_role;
GRANT EXECUTE ON FUNCTION public.crm_deal_health(TEXT, UUID[], TIMESTAMPTZ) TO service_role;
