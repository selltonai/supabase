-- ============================================================
-- Migration: 477_crm-usage-limits
-- Date:      2026-12-02
-- Purpose:   CRM build, limits per workspace (A to Z plan 9.4, C68; contract 6.5). Shape agreed by the main session
--            2026-12-02 (lane M builds against it):
--              1. crm_usage_counters: one row per (organization_id, kind, window_start). kind followup_draft and
--                 record_summary count per UTC day (window_start = the day's 00:00 UTC), export_hour per UTC hour
--                 (window_start = the hour's start). Service role only, RLS on, no policy.
--              2. crm_usage_window(p_kind, p_at) returns timestamptz: the window a moment falls in.
--              3. bump_crm_usage(p_organization_id, p_kind, p_limit, p_at default now()) returns boolean: one
--                 INSERT ... ON CONFLICT DO UPDATE count + 1 WHERE count < p_limit; true = counted (the caller may go
--                 on), false = the limit is reached and nothing was counted. Concurrent callers never pass the limit
--                 (the row lock of the conflict update orders them). p_limit 0 or less is always false.
--              4. crm_usage_counts(p_organization_id, p_at default now()) returns jsonb: {followup_draft,
--                 record_summary, export_hour} counts of the current windows (0 when no row), for the visible line.
--              5. purge_crm_usage_counters(p_now default now(), p_days default 30) returns integer: deletes windows
--                 that started more than p_days before p_now; lane M calls it in its nightly job.
--            Not counters here (they read their own tables): lessons (469's crm_lessons_due gives each pipeline one
--            weekday, so at most one build a week) and running imports (483's crm_imports with status waiting or
--            running, index idx_crm_imports_org_running). The limit values are Modal constants (200, 500, 5 an hour; 3
--            running imports).
-- Projects:  selltonai-database/supabase (owner); selltonai-modal M calls the functions with the service role.
-- Contract:  Additive. One table, four functions; no change to any existing object.
-- Depends:   the organization table.
-- Rollback:  rollback/477_crm-usage-limits.rollback.sql
-- ============================================================

SET LOCAL lock_timeout = '10s';

CREATE TABLE IF NOT EXISTS public.crm_usage_counters (
  organization_id TEXT NOT NULL REFERENCES public.organization(id) ON DELETE CASCADE,
  kind TEXT NOT NULL,
  window_start TIMESTAMPTZ NOT NULL,
  count INTEGER NOT NULL DEFAULT 0,
  updated_at TIMESTAMPTZ NOT NULL DEFAULT NOW(),
  PRIMARY KEY (organization_id, kind, window_start),
  CONSTRAINT crm_usage_counters_kind_check CHECK (kind IN ('followup_draft', 'record_summary', 'export_hour')),
  CONSTRAINT crm_usage_counters_count_check CHECK (count >= 0)
);

CREATE INDEX IF NOT EXISTS idx_crm_usage_counters_window ON public.crm_usage_counters (window_start);

ALTER TABLE public.crm_usage_counters ENABLE ROW LEVEL SECURITY;
REVOKE ALL ON TABLE public.crm_usage_counters FROM PUBLIC, anon, authenticated;
GRANT ALL ON TABLE public.crm_usage_counters TO service_role;

COMMENT ON TABLE public.crm_usage_counters IS
  '477 (C68): per workspace counters of followup_draft and record_summary per UTC day and export_hour per UTC hour; '
  'written by bump_crm_usage only; windows older than 30 days purged by purge_crm_usage_counters.';

CREATE OR REPLACE FUNCTION public.crm_usage_window(p_kind TEXT, p_at TIMESTAMPTZ)
RETURNS TIMESTAMPTZ
LANGUAGE plpgsql
IMMUTABLE
SET search_path = public, pg_temp
AS $$
BEGIN
  IF p_at IS NULL THEN
    RAISE EXCEPTION 'p_at is required' USING ERRCODE = '22023', DETAIL = 'input_invalid', HINT = '{"field": "p_at"}';
  END IF;
  IF p_kind IN ('followup_draft', 'record_summary') THEN
    RETURN DATE_TRUNC('day', p_at AT TIME ZONE 'UTC') AT TIME ZONE 'UTC';
  ELSIF p_kind = 'export_hour' THEN
    RETURN DATE_TRUNC('hour', p_at AT TIME ZONE 'UTC') AT TIME ZONE 'UTC';
  END IF;
  RAISE EXCEPTION 'Unknown usage kind %', p_kind USING ERRCODE = '22023', DETAIL = 'input_invalid', HINT = '{"field": "p_kind"}';
END;
$$;

CREATE OR REPLACE FUNCTION public.bump_crm_usage(
  p_organization_id TEXT,
  p_kind TEXT,
  p_limit INTEGER,
  p_at TIMESTAMPTZ DEFAULT NOW()
)
RETURNS BOOLEAN
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = public, pg_temp
AS $$
DECLARE
  v_window TIMESTAMPTZ;
  v_count INTEGER;
BEGIN
  IF NULLIF(BTRIM(p_organization_id), '') IS NULL THEN
    RAISE EXCEPTION 'p_organization_id is required' USING ERRCODE = '22023', DETAIL = 'input_invalid', HINT = '{"field": "p_organization_id"}';
  END IF;
  IF p_limit IS NULL THEN
    RAISE EXCEPTION 'p_limit is required' USING ERRCODE = '22023', DETAIL = 'input_invalid', HINT = '{"field": "p_limit"}';
  END IF;
  v_window := public.crm_usage_window(p_kind, p_at);
  IF p_limit <= 0 THEN
    RETURN FALSE;
  END IF;

  INSERT INTO public.crm_usage_counters AS c (organization_id, kind, window_start, count, updated_at)
  VALUES (p_organization_id, p_kind, v_window, 1, NOW())
  ON CONFLICT (organization_id, kind, window_start) DO UPDATE
    SET count = c.count + 1,
        updated_at = NOW()
    WHERE c.count < p_limit
  RETURNING c.count INTO v_count;

  RETURN v_count IS NOT NULL;
END;
$$;

CREATE OR REPLACE FUNCTION public.crm_usage_counts(p_organization_id TEXT, p_at TIMESTAMPTZ DEFAULT NOW())
RETURNS JSONB
LANGUAGE sql
STABLE
SECURITY DEFINER
SET search_path = public, pg_temp
AS $$
  SELECT JSONB_BUILD_OBJECT(
    'followup_draft', COALESCE((SELECT c.count FROM public.crm_usage_counters c
                                WHERE c.organization_id = p_organization_id AND c.kind = 'followup_draft'
                                  AND c.window_start = public.crm_usage_window('followup_draft', p_at)), 0),
    'record_summary', COALESCE((SELECT c.count FROM public.crm_usage_counters c
                                WHERE c.organization_id = p_organization_id AND c.kind = 'record_summary'
                                  AND c.window_start = public.crm_usage_window('record_summary', p_at)), 0),
    'export_hour', COALESCE((SELECT c.count FROM public.crm_usage_counters c
                             WHERE c.organization_id = p_organization_id AND c.kind = 'export_hour'
                               AND c.window_start = public.crm_usage_window('export_hour', p_at)), 0)
  );
$$;

CREATE OR REPLACE FUNCTION public.purge_crm_usage_counters(p_now TIMESTAMPTZ DEFAULT NOW(), p_days INTEGER DEFAULT 30)
RETURNS INTEGER
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = public, pg_temp
AS $$
DECLARE
  v_rows INTEGER;
BEGIN
  IF p_now IS NULL OR p_days IS NULL OR p_days < 1 THEN
    RAISE EXCEPTION 'p_now and p_days >= 1 are required' USING ERRCODE = '22023', DETAIL = 'input_invalid', HINT = '{"field": "p_days"}';
  END IF;
  DELETE FROM public.crm_usage_counters WHERE window_start < p_now - MAKE_INTERVAL(days => p_days);
  GET DIAGNOSTICS v_rows = ROW_COUNT;
  RETURN v_rows;
END;
$$;

COMMENT ON FUNCTION public.bump_crm_usage(TEXT, TEXT, INTEGER, TIMESTAMPTZ) IS
  '477 (C68): counts one use of p_kind in its window when the count is under p_limit; true = counted, false = limit '
  'reached and nothing counted.';

REVOKE ALL ON FUNCTION public.crm_usage_window(TEXT, TIMESTAMPTZ) FROM PUBLIC, anon, authenticated;
REVOKE ALL ON FUNCTION public.bump_crm_usage(TEXT, TEXT, INTEGER, TIMESTAMPTZ) FROM PUBLIC, anon, authenticated;
REVOKE ALL ON FUNCTION public.crm_usage_counts(TEXT, TIMESTAMPTZ) FROM PUBLIC, anon, authenticated;
REVOKE ALL ON FUNCTION public.purge_crm_usage_counters(TIMESTAMPTZ, INTEGER) FROM PUBLIC, anon, authenticated;
GRANT EXECUTE ON FUNCTION public.crm_usage_window(TEXT, TIMESTAMPTZ) TO service_role;
GRANT EXECUTE ON FUNCTION public.bump_crm_usage(TEXT, TEXT, INTEGER, TIMESTAMPTZ) TO service_role;
GRANT EXECUTE ON FUNCTION public.crm_usage_counts(TEXT, TIMESTAMPTZ) TO service_role;
GRANT EXECUTE ON FUNCTION public.purge_crm_usage_counters(TIMESTAMPTZ, INTEGER) TO service_role;
