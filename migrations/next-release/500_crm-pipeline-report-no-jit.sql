-- ============================================================
-- Migration: 500_crm-pipeline-report-no-jit (lane DB's range 500 to 519, main session 2026-12-02)
-- Date:      2026-12-02
-- Purpose:   CRM build, DB-13 finding (A to Z plan 9.9: a pipeline report under 1 s). At 100,000 deals the pipeline
--            report of the 20,000-deal workspace took 2,247 ms, of which 2,165 ms was JIT compilation: the planner's
--            estimates for two of its statements (history 513,861, trend and owners 6,338,300) pass the JIT
--            thresholds, while the plans themselves run in about 100 ms (auto_explain, reads/crm_scale/
--            DB13_EXPLAIN_REPORT_2026_12_02.log). crm_pipeline_report gets SET jit = off, so it never compiles,
--            whatever the server's jit setting is. Then (134.5 ms) its stuck-deals join still scanned
--            pipeline_stage_stats in full three times (matched by stage and workspace only); it now also matches the
--            pipeline, so 468's idx_pipeline_stage_stats_pipeline serves it. The other two 470 functions do not reach the JIT thresholds at
--            this size (survey with auto_explain on every statement, reads/crm_scale/DB13_JIT_SURVEY_2026_12_02.log:
--            crm_deal_report slowest statement 10 ms, crm_workspace_cards 55 ms, no JIT), so they keep the server's
--            setting.
-- Projects:  selltonai-database/supabase (owner); selltonai W-9 calls the report.
-- Contract:  Same signature and answer. 470's body with SET jit = off and one join narrowed to the pipeline.
-- Depends:   470.
-- Rollback:  rollback/500_crm-pipeline-report-no-jit.rollback.sql
-- ============================================================

SET LOCAL lock_timeout = '10s';

-- 470's crm_pipeline_report with two changes, both marked "500": SET jit = off, and the stuck-deals join reads
-- the stage stats of this pipeline only (same rows: a stage belongs to one pipeline).
CREATE OR REPLACE FUNCTION public.crm_pipeline_report(
  p_organization_id TEXT,
  p_pipeline_id UUID,
  p_from DATE,
  p_to DATE
)
RETURNS JSONB
LANGUAGE plpgsql
STABLE
SECURITY DEFINER
SET search_path = public, pg_temp
-- 500: never JIT-compiled (its estimates pass the thresholds at scale; the work is about 0.1 s).
SET jit = off
AS $$
DECLARE
  v_from TIMESTAMPTZ;
  v_to TIMESTAMPTZ;
  v_now TIMESTAMPTZ := NOW();
  v_open JSONB;
  v_history JSONB;
  v_other JSONB;
BEGIN
  IF p_from IS NULL OR p_to IS NULL OR p_to < p_from OR p_to - p_from > 1096 THEN
    RAISE EXCEPTION 'A period of up to 3 years is required' USING ERRCODE = '22023', DETAIL = 'input_invalid';
  END IF;
  IF NOT EXISTS (
    SELECT 1 FROM public.pipelines p WHERE p.id = p_pipeline_id AND p.organization_id = p_organization_id
  ) THEN
    RAISE EXCEPTION 'Pipeline not found' USING ERRCODE = 'P0002', DETAIL = 'pipeline_not_found';
  END IF;
  v_from := p_from::TIMESTAMP AT TIME ZONE 'UTC';
  v_to := (p_to + 1)::TIMESTAMP AT TIME ZONE 'UTC';

  -- Open, live.
  WITH open_deals AS (
    SELECT d.* FROM public.deals d
    WHERE d.organization_id = p_organization_id AND d.pipeline_id = p_pipeline_id AND d.closed_at IS NULL
  ),
  stuck AS (
    SELECT o.id, o.name, o.pipeline_stage_id,
           ROUND((EXTRACT(EPOCH FROM (v_now - o.stage_updated_at)) / 86400.0)::NUMERIC, 1) AS days_in_stage,
           s.median_days
    FROM open_deals o
    -- 500: the pipeline too, so the stats are read by 468's idx_pipeline_stage_stats_pipeline, not scanned in full.
    JOIN public.pipeline_stage_stats s ON s.pipeline_stage_id = o.pipeline_stage_id AND s.organization_id = p_organization_id
      AND s.pipeline_id = p_pipeline_id
    WHERE s.sample_size >= 5 AND s.median_days IS NOT NULL
      AND o.stage_updated_at < v_now - MAKE_INTERVAL(secs => (s.median_days * 86400)::DOUBLE PRECISION)
  )
  SELECT JSONB_BUILD_OBJECT(
    'by_stage', COALESCE((
      SELECT JSONB_AGG(JSONB_BUILD_OBJECT('stage_id', st.id, 'name', st.name, 'meaning', st.meaning,
               'position', st.position, 'probability', st.probability, 'currency', g.currency, 'count', g.n,
               'value', g.v, 'weighted_value', ROUND(g.v * st.probability / 100.0, 2))
             ORDER BY st.position, g.currency)
      FROM (SELECT o.pipeline_stage_id, o.currency, COUNT(*) AS n, SUM(COALESCE(o.amount, 0)) AS v
            FROM open_deals o GROUP BY o.pipeline_stage_id, o.currency) g
      JOIN public.pipeline_stages st ON st.id = g.pipeline_stage_id
    ), '[]'::JSONB),
    'forecast', COALESCE((
      SELECT JSONB_AGG(JSONB_BUILD_OBJECT('month', f.month, 'currency', f.currency, 'count', f.n, 'value', f.v,
               'weighted_value', f.w) ORDER BY f.month, f.currency)
      FROM (
        SELECT TO_CHAR(o.expected_close_date, 'YYYY-MM') AS month, o.currency, COUNT(*) AS n,
               SUM(COALESCE(o.amount, 0)) AS v,
               ROUND(SUM(COALESCE(o.amount, 0) * COALESCE(st.probability, 0) / 100.0), 2) AS w
        FROM open_deals o LEFT JOIN public.pipeline_stages st ON st.id = o.pipeline_stage_id
        WHERE o.expected_close_date IS NOT NULL
        GROUP BY 1, 2
      ) f
    ), '[]'::JSONB),
    'stuck', JSONB_BUILD_OBJECT(
      'count', (SELECT COUNT(*) FROM stuck),
      'deals', COALESCE((
        SELECT JSONB_AGG(JSONB_BUILD_OBJECT('deal_id', x.id, 'name', x.name, 'stage_id', x.pipeline_stage_id,
                 'days_in_stage', x.days_in_stage, 'stage_median_days', x.median_days)
               ORDER BY x.days_in_stage - x.median_days DESC, x.id)
        FROM (SELECT * FROM stuck ORDER BY days_in_stage - median_days DESC, id LIMIT 50) x
      ), '[]'::JSONB))
  ) INTO v_open;

  -- History: closed in the period.
  WITH recs AS (
    SELECT r.* FROM public.deal_records r
    WHERE r.organization_id = p_organization_id AND r.pipeline_id = p_pipeline_id
      AND r.closed_at >= v_from AND r.closed_at < v_to
  )
  SELECT JSONB_BUILD_OBJECT(
    'won', (SELECT COUNT(*) FROM recs WHERE outcome = 'won'),
    'lost', (SELECT COUNT(*) FROM recs WHERE outcome = 'lost'),
    'win_rate', (SELECT CASE WHEN COUNT(*) > 0 THEN ROUND(COUNT(*) FILTER (WHERE outcome = 'won')::NUMERIC / COUNT(*), 3) END FROM recs),
    'avg_cycle_days_won', (SELECT ROUND(AVG(cycle_days)::NUMERIC, 1) FROM recs WHERE outcome = 'won'),
    'won_value', COALESCE((
      SELECT JSONB_AGG(JSONB_BUILD_OBJECT('currency', w.currency, 'value', w.v, 'avg', w.a) ORDER BY w.currency)
      FROM (SELECT COALESCE(currency, 'USD') AS currency, SUM(COALESCE(amount, 0)) AS v, ROUND(AVG(COALESCE(amount, 0)), 2) AS a
            FROM recs WHERE outcome = 'won' GROUP BY 1) w
    ), '[]'::JSONB),
    'loss_reasons', COALESCE((
      SELECT JSONB_AGG(JSONB_BUILD_OBJECT('code', x.code, 'label', x.label, 'count', x.n) ORDER BY x.n DESC, x.code)
      FROM (SELECT r.close_reason_code AS code, MIN(cr.label) AS label, COUNT(*) AS n
            FROM recs r LEFT JOIN public.close_reasons cr
              ON cr.organization_id = p_organization_id AND cr.outcome = 'lost' AND cr.code = r.close_reason_code
            WHERE r.outcome = 'lost' AND r.close_reason_code IS NOT NULL GROUP BY r.close_reason_code) x
    ), '[]'::JSONB),
    'win_reasons', COALESCE((
      SELECT JSONB_AGG(JSONB_BUILD_OBJECT('code', x.code, 'label', x.label, 'count', x.n) ORDER BY x.n DESC, x.code)
      FROM (SELECT r.close_reason_code AS code, MIN(cr.label) AS label, COUNT(*) AS n
            FROM recs r LEFT JOIN public.close_reasons cr
              ON cr.organization_id = p_organization_id AND cr.outcome = 'won' AND cr.code = r.close_reason_code
            WHERE r.outcome = 'won' AND r.close_reason_code IS NOT NULL GROUP BY r.close_reason_code) x
    ), '[]'::JSONB),
    'competitors', COALESCE((
      SELECT JSONB_AGG(JSONB_BUILD_OBJECT('name', x.name, 'count', x.n) ORDER BY x.n DESC, x.name)
      FROM (SELECT MIN(BTRIM(competitor)) AS name, COUNT(*) AS n FROM recs
            WHERE NULLIF(BTRIM(competitor), '') IS NOT NULL GROUP BY LOWER(BTRIM(competitor))) x
    ), '[]'::JSONB),
    'by_owner', COALESCE((
      SELECT JSONB_AGG(JSONB_BUILD_OBJECT('key', x.k, 'won', x.won, 'lost', x.lost) ORDER BY x.k NULLS LAST)
      FROM (SELECT owner_user_id AS k, COUNT(*) FILTER (WHERE outcome = 'won') AS won,
                   COUNT(*) FILTER (WHERE outcome = 'lost') AS lost FROM recs GROUP BY owner_user_id) x
    ), '[]'::JSONB),
    'by_source', COALESCE((
      SELECT JSONB_AGG(JSONB_BUILD_OBJECT('key', x.k, 'won', x.won, 'lost', x.lost) ORDER BY x.k NULLS LAST)
      FROM (SELECT source_kind AS k, COUNT(*) FILTER (WHERE outcome = 'won') AS won,
                   COUNT(*) FILTER (WHERE outcome = 'lost') AS lost FROM recs GROUP BY source_kind) x
    ), '[]'::JSONB),
    'by_offer', COALESCE((
      SELECT JSONB_AGG(JSONB_BUILD_OBJECT('offer_id', x.offer_id, 'name', x.name, 'won', x.won, 'lost', x.lost)
             ORDER BY x.won + x.lost DESC, x.name)
      FROM (
        SELECT ro.offer_id, COALESCE(MIN(o.name), MIN(ro.name)) AS name,
               COUNT(DISTINCT ro.deal_id) FILTER (WHERE ro.outcome = 'won') AS won,
               COUNT(DISTINCT ro.deal_id) FILTER (WHERE ro.outcome = 'lost') AS lost
        FROM (
          SELECT r.deal_id, r.outcome, (line.value->>'offer_id')::UUID AS offer_id, line.value->>'name' AS name
          FROM recs r CROSS JOIN LATERAL JSONB_ARRAY_ELEMENTS(r.lines) AS line(value)
          WHERE line.value->>'offer_id' IS NOT NULL
        ) ro
        LEFT JOIN public.offers o ON o.id = ro.offer_id AND o.organization_id = p_organization_id
        GROUP BY ro.offer_id
      ) x
    ), '[]'::JSONB),
    'conversion', COALESCE((
      SELECT JSONB_AGG(JSONB_BUILD_OBJECT('stage_id', c.id, 'name', c.name, 'position', c.position,
               'reached', c.reached, 'moved_on', c.moved_on) ORDER BY c.position)
      FROM (
        SELECT st.id, st.name, st.position,
               COUNT(r.deal_id) FILTER (WHERE path.reached) AS reached,
               COUNT(r.deal_id) FILTER (WHERE path.reached AND (r.outcome = 'won' OR path.later)) AS moved_on
        FROM public.pipeline_stages st
        LEFT JOIN recs r ON TRUE
        LEFT JOIN LATERAL (
          SELECT BOOL_OR((item.value->>'stage_id')::UUID = st.id) AS reached,
                 BOOL_OR(later_st.position > st.position) AS later
          FROM JSONB_ARRAY_ELEMENTS(r.stage_path) AS item(value)
          LEFT JOIN public.pipeline_stages later_st ON later_st.id = (item.value->>'stage_id')::UUID
        ) path ON TRUE
        WHERE st.pipeline_id = p_pipeline_id AND st.organization_id = p_organization_id
        GROUP BY st.id, st.name, st.position
      ) c
    ), '[]'::JSONB)
  ) INTO v_history;

  SELECT JSONB_BUILD_OBJECT(
    'trend', COALESCE((
      SELECT JSONB_AGG(JSONB_BUILD_OBJECT('day', s.day, 'currency', s.currency, 'open_count', s.open_count,
               'open_value', s.open_value, 'entered', s.entered, 'left', s."left", 'won_count', s.won_count,
               'won_value', s.won_value, 'lost_count', s.lost_count, 'lost_value', s.lost_value)
             ORDER BY s.day, s.currency)
      FROM public.pipeline_daily_stats s
      WHERE s.pipeline_id = p_pipeline_id AND s.organization_id = p_organization_id
        AND s.stage_key = 'total' AND s.day BETWEEN p_from AND p_to
    ), '[]'::JSONB),
    'owners', COALESCE((
      SELECT JSONB_AGG(JSONB_BUILD_OBJECT('owner_user_id', x.owner, 'open_deals', x.open_deals,
               'tasks_done', x.done, 'tasks_overdue', x.overdue) ORDER BY x.owner NULLS LAST)
      FROM (
        SELECT owners.owner,
               (SELECT COUNT(*) FROM public.deals d
                WHERE d.organization_id = p_organization_id AND d.pipeline_id = p_pipeline_id AND d.closed_at IS NULL
                  AND d.owner_user_id IS NOT DISTINCT FROM owners.owner) AS open_deals,
               (SELECT COUNT(*) FROM public.tasks t JOIN public.deals d ON d.id = t.deal_id
                WHERE t.organization_id = p_organization_id AND d.pipeline_id = p_pipeline_id
                  AND t.assigned_to_user_id IS NOT DISTINCT FROM owners.owner
                  AND t.status::TEXT = 'completed'
                  AND COALESCE(t.completed_at, t.updated_at) >= v_from AND COALESCE(t.completed_at, t.updated_at) < v_to) AS done,
               (SELECT COUNT(*) FROM public.tasks t JOIN public.deals d ON d.id = t.deal_id
                WHERE t.organization_id = p_organization_id AND d.pipeline_id = p_pipeline_id
                  AND t.assigned_to_user_id IS NOT DISTINCT FROM owners.owner
                  AND t.status::TEXT IN ('pending', 'in_progress', 'scheduled', 'in_review')
                  AND t.due_date < v_now) AS overdue
        FROM (
          SELECT DISTINCT d.owner_user_id AS owner FROM public.deals d
          WHERE d.organization_id = p_organization_id AND d.pipeline_id = p_pipeline_id AND d.closed_at IS NULL
          UNION
          SELECT DISTINCT t.assigned_to_user_id FROM public.tasks t JOIN public.deals d ON d.id = t.deal_id
          WHERE t.organization_id = p_organization_id AND d.pipeline_id = p_pipeline_id
            AND t.status::TEXT IN ('pending', 'in_progress', 'scheduled', 'in_review', 'completed')
        ) owners
      ) x
    ), '[]'::JSONB),
    'untouched', COALESCE((
      SELECT JSONB_AGG(JSONB_BUILD_OBJECT('deal_id', x.id, 'name', x.name, 'owner_user_id', x.owner_user_id,
               'days_since_activity', x.days) ORDER BY x.days DESC, x.id)
      FROM (
        SELECT d.id, d.name, d.owner_user_id,
               ROUND((EXTRACT(EPOCH FROM (v_now - d.last_activity_at)) / 86400.0)::NUMERIC, 1) AS days
        FROM public.deals d
        WHERE d.organization_id = p_organization_id AND d.pipeline_id = p_pipeline_id AND d.closed_at IS NULL
        ORDER BY d.last_activity_at, d.id
        LIMIT 50
      ) x
    ), '[]'::JSONB)
  ) INTO v_other;

  RETURN JSONB_BUILD_OBJECT('pipeline_id', p_pipeline_id, 'from', p_from, 'to', p_to,
                            'open', v_open, 'history', v_history) || v_other;
END;
$$;

COMMENT ON FUNCTION public.crm_pipeline_report(TEXT, UUID, DATE, DATE) IS
  '470 (CRM DB-11, C35): the Pipeline report: open live, history from deal_records, trend from the rollup, owners.';

REVOKE ALL ON FUNCTION public.crm_pipeline_report(TEXT, UUID, DATE, DATE) FROM PUBLIC, anon, authenticated;
GRANT EXECUTE ON FUNCTION public.crm_pipeline_report(TEXT, UUID, DATE, DATE) TO service_role;
