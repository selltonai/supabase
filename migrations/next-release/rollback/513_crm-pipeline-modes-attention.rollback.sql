-- Rollback of 513_crm-pipeline-modes-attention. followups_enabled keeps its value, so follow-ups go on as the mode left
-- them; the modes and the set-aside marks are lost.
SET LOCAL lock_timeout = '10s';

-- 466's bodies again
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

DROP FUNCTION IF EXISTS public.dismiss_crm_attention(TEXT, UUID, TEXT, BOOLEAN, BOOLEAN);
DROP FUNCTION IF EXISTS public.crm_attention_counts(TEXT, TEXT, TEXT, UUID);
DROP FUNCTION IF EXISTS public.crm_pipeline_attention(TEXT, UUID, TEXT, TEXT, TEXT, TIMESTAMPTZ, UUID, INTEGER);
DROP VIEW IF EXISTS public.crm_attention_deals;
DROP TABLE IF EXISTS public.crm_attention_dismissals;
DROP INDEX IF EXISTS public.idx_deals_open_quiet;
DROP FUNCTION IF EXISTS public.set_crm_pipeline_mode(TEXT, UUID, TEXT, TEXT);
DROP TRIGGER IF EXISTS trg_crm_pipeline_followups_start ON public.pipelines;
DROP TRIGGER IF EXISTS trg_crm_pipeline_mode ON public.pipelines;
DROP FUNCTION IF EXISTS public.crm_run_followup_starts(INTEGER, TIMESTAMPTZ);
DROP FUNCTION IF EXISTS public.crm_pipeline_followups_start();
DROP TABLE IF EXISTS public.crm_followup_starts;
DROP FUNCTION IF EXISTS public.crm_pipeline_mode_sync();
ALTER TABLE public.pipelines DROP CONSTRAINT IF EXISTS pipelines_mode_followups_check;
ALTER TABLE public.pipelines DROP CONSTRAINT IF EXISTS pipelines_mode_check;
ALTER TABLE public.pipelines ALTER COLUMN followups_enabled SET DEFAULT TRUE;
ALTER TABLE public.pipelines
  DROP COLUMN IF EXISTS mode_set_by_user_id,
  DROP COLUMN IF EXISTS mode_set_at,
  DROP COLUMN IF EXISTS mode;
