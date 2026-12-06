-- ============================================================
-- Migration: 466_crm-next-nurture-claim
-- Date:      2026-12-01
-- Purpose:   CRM build DB-9 (A to Z plan 9.3, 9.4 and 10.4 DB-9; C67; contract docs/CONTRACT_CRM.md 6.2).
--            deals.next_nurture_at (460) is set by Modal at every touch from the pipeline's preferences (M-7); NULL
--            means not due by time. Its partial index idx_deals_next_nurture_due (460: next_nurture_at where open
--            and nurture_enabled) serves both functions.
--              1. crm_due_nurture_workspaces(p_now, p_limit): the workspaces with due deals and how many, oldest due
--                 first; the dispatcher queues one followup_pass job per workspace. It spans workspaces (named
--                 exception to contract house rule 5, like crm_claim_jobs of 480).
--              2. claim_crm_due_deals(p_organization_id, p_now, p_limit): the due deals of one workspace, locked with
--                 FOR UPDATE SKIP LOCKED, oldest due first; each claimed deal's next_nurture_at moves 15 minutes on,
--                 so a pass that crashes is retried, and two passes never take one deal. updated_at is kept.
--            Due = open, nurture_enabled, next_nurture_at <= p_now, not snoozed at p_now, and the pipeline's
--            followups_enabled (a pulled pipeline starts false, D17).
-- Projects:  selltonai-database/supabase (owner); selltonai-modal (M-7: the dispatcher and the followup_pass job).
-- Contract:  Additive. Two functions; no column, no index, no data change.
-- Depends:   460 (next_nurture_at and its index), 459 (pipelines.followups_enabled), 461 (prepare_crm_deal_update
--            keeps updated_at while app.crm_keep_updated_at is on), 480 (crm_jobs, for the dispatcher).
-- Rollback:  rollback/466_crm-next-nurture-claim.rollback.sql
-- ============================================================

SET LOCAL lock_timeout = '10s';

CREATE OR REPLACE FUNCTION public.crm_due_nurture_workspaces(
  p_now TIMESTAMPTZ DEFAULT NOW(),
  p_limit INTEGER DEFAULT 500
)
RETURNS TABLE (organization_id TEXT, due_count BIGINT, oldest_due_at TIMESTAMPTZ)
LANGUAGE plpgsql
STABLE
SECURITY DEFINER
SET search_path = public, pg_temp
AS $$
BEGIN
  IF p_now IS NULL OR p_limit IS NULL OR p_limit < 1 OR p_limit > 5000 THEN
    RAISE EXCEPTION 'p_now and a limit of 1 to 5000 are required' USING ERRCODE = '22023', DETAIL = 'input_invalid';
  END IF;

  RETURN QUERY
  SELECT d.organization_id, COUNT(*), MIN(d.next_nurture_at)
  FROM public.deals d
  JOIN public.pipelines p ON p.id = d.pipeline_id
  WHERE d.next_nurture_at <= p_now
    AND d.closed_at IS NULL
    AND d.nurture_enabled
    AND (d.snoozed_until IS NULL OR d.snoozed_until <= p_now)
    AND p.followups_enabled
  GROUP BY d.organization_id
  ORDER BY MIN(d.next_nurture_at), d.organization_id
  LIMIT p_limit;
END;
$$;

COMMENT ON FUNCTION public.crm_due_nurture_workspaces(TIMESTAMPTZ, INTEGER) IS
  '466 (DB-9, C67): workspaces with deals due for a follow-up (open, nurture on, next_nurture_at <= p_now, not snoozed, pipeline follow-ups on), oldest due first, with the count. Spans workspaces: the dispatcher only.';

CREATE OR REPLACE FUNCTION public.claim_crm_due_deals(
  p_organization_id TEXT,
  p_now TIMESTAMPTZ DEFAULT NOW(),
  p_limit INTEGER DEFAULT 50
)
RETURNS SETOF UUID
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = public, pg_temp
AS $$
DECLARE
  v_keep TEXT := current_setting('app.crm_keep_updated_at', TRUE);
BEGIN
  IF p_organization_id IS NULL OR p_now IS NULL OR p_limit IS NULL OR p_limit < 1 OR p_limit > 500 THEN
    RAISE EXCEPTION 'Workspace, p_now and a limit of 1 to 500 are required'
      USING ERRCODE = '22023', DETAIL = 'input_invalid';
  END IF;

  -- The claim is bookkeeping, not a change a person made: updated_at stays (461's switch).
  PERFORM set_config('app.crm_keep_updated_at', 'on', TRUE);

  RETURN QUERY
  WITH due AS (
    SELECT d.id
    FROM public.deals d
    JOIN public.pipelines p ON p.id = d.pipeline_id
    WHERE d.organization_id = p_organization_id
      AND d.next_nurture_at <= p_now
      AND d.closed_at IS NULL
      AND d.nurture_enabled
      AND (d.snoozed_until IS NULL OR d.snoozed_until <= p_now)
      AND p.followups_enabled
    ORDER BY d.next_nurture_at, d.id
    LIMIT p_limit
    FOR UPDATE OF d SKIP LOCKED
  )
  UPDATE public.deals d
  SET next_nurture_at = p_now + INTERVAL '15 minutes'
  FROM due
  WHERE d.id = due.id
  RETURNING d.id;

  PERFORM set_config('app.crm_keep_updated_at', COALESCE(v_keep, ''), TRUE);
END;
$$;

COMMENT ON FUNCTION public.claim_crm_due_deals(TEXT, TIMESTAMPTZ, INTEGER) IS
  '466 (DB-9, C67): claims up to p_limit due deals of one workspace (FOR UPDATE SKIP LOCKED, oldest due first) and moves each one''s next_nurture_at to p_now + 15 minutes, so a crashed pass retries and two passes never take one deal. Modal sets the real next time after its touch (M-7).';

REVOKE ALL ON FUNCTION public.crm_due_nurture_workspaces(TIMESTAMPTZ, INTEGER) FROM PUBLIC, anon, authenticated;
REVOKE ALL ON FUNCTION public.claim_crm_due_deals(TEXT, TIMESTAMPTZ, INTEGER) FROM PUBLIC, anon, authenticated;
GRANT EXECUTE ON FUNCTION public.crm_due_nurture_workspaces(TIMESTAMPTZ, INTEGER) TO service_role;
GRANT EXECUTE ON FUNCTION public.claim_crm_due_deals(TEXT, TIMESTAMPTZ, INTEGER) TO service_role;
