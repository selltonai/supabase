-- ============================================================
-- Migration: 470_crm-report-functions
-- Date:      2026-12-01
-- Purpose:   CRM build DB-11, part 2 (core plan 5.3, C35; A to Z plan 9.5 and 10.4 DB-11, C69; contract
--            docs/CONTRACT_CRM.md 6.4). Three fixed reports, numbers in SQL, no model:
--              1. crm_deal_report(p_organization_id, p_deal_id): the drawer's Report tab.
--              2. crm_pipeline_report(p_organization_id, p_pipeline_id, p_from, p_to): the Pipeline report page.
--                 Open numbers are live (the board index); history reads deal_records closed in the period and the
--                 daily rollup (469).
--              3. crm_workspace_cards(p_organization_id): one dashboard card per active pipeline; open numbers from
--                 the latest rollup day (live when the pipeline has none yet), win rate this quarter from deal_records.
-- Projects:  selltonai-database/supabase (owner); selltonai app (W-9 reads them).
-- Contract:  Additive. Three functions. No change to an existing table or function.
-- Depends:   467 (deal_records, crm_deal_stage_path), 468 (pipeline_stage_stats, crm_deal_health), 469
--            (pipeline_daily_stats), 456 (close_reasons), 459 (pipelines, stages, offers, deal_people), the tasks
--            table (due_date, completed_at, status, task_type).
-- Rollback:  rollback/470_crm-report-functions.rollback.sql
-- ============================================================

SET LOCAL lock_timeout = '10s';

-- ------------------------------------------------------------
-- 1. crm_deal_report(p_organization_id, p_deal_id) returns jsonb
--    {deal_id, stage_path: [{meaning, stage_id, entered_at, days, stage_median_days}] (the median when its sample
--     is 5 or more), touches: {emails_out, linkedin_out, calls, meetings, emails_in, linkedin_in},
--     replies: {count, by_sentiment {sentiment: count}}, people: {engaged, total}, tasks: {done, open, overdue,
--     cancelled}, signals: {count, recent: [{at, title}] up to 10}, value_changes: [{at, from_amount, to_amount,
--     from_currency, to_currency}] up to 20, expected_close_changes: [{at, metadata}] up to 20,
--     health: {state, facts} (open deals), record: the deal_records row (closed deals)}.
--    Emails out: email_out, crm_email_out, owner_email. Calls: call_connected. Meetings: tasks of type meeting not
--    cancelled. Refusal: P0002 deal_not_found.
-- ------------------------------------------------------------
CREATE OR REPLACE FUNCTION public.crm_deal_report(p_organization_id TEXT, p_deal_id UUID)
RETURNS JSONB
LANGUAGE plpgsql
STABLE
SECURITY DEFINER
SET search_path = public, pg_temp
AS $$
DECLARE
  d public.deals;
  v_result JSONB;
BEGIN
  SELECT * INTO d FROM public.deals deal WHERE deal.id = p_deal_id AND deal.organization_id = p_organization_id;
  IF NOT FOUND THEN
    RAISE EXCEPTION 'Deal not found' USING ERRCODE = 'P0002', DETAIL = 'deal_not_found';
  END IF;

  SELECT JSONB_BUILD_OBJECT(
    'deal_id', d.id,
    'stage_path', COALESCE((
      SELECT JSONB_AGG(item.value || JSONB_BUILD_OBJECT('stage_median_days',
               (SELECT CASE WHEN s.sample_size >= 5 THEN s.median_days END
                FROM public.pipeline_stage_stats s
                WHERE s.pipeline_stage_id = (item.value->>'stage_id')::UUID AND s.organization_id = d.organization_id))
             ORDER BY item.ordinality)
      FROM JSONB_ARRAY_ELEMENTS(public.crm_deal_stage_path(d.id)) WITH ORDINALITY AS item(value, ordinality)
    ), '[]'::JSONB),
    'touches', (
      SELECT JSONB_BUILD_OBJECT(
        'emails_out', COUNT(*) FILTER (WHERE a.activity_type IN ('email_out', 'crm_email_out', 'owner_email')),
        'linkedin_out', COUNT(*) FILTER (WHERE a.activity_type = 'linkedin_out'),
        'calls', COUNT(*) FILTER (WHERE a.activity_type = 'call_connected'),
        'meetings', (SELECT COUNT(*) FROM public.tasks t
                     WHERE t.deal_id = d.id AND t.organization_id = d.organization_id
                       AND t.task_type::TEXT = 'meeting' AND t.status::TEXT <> 'cancelled'),
        'emails_in', COUNT(*) FILTER (WHERE a.activity_type IN ('email_in', 'crm_email_in')),
        'linkedin_in', COUNT(*) FILTER (WHERE a.activity_type = 'linkedin_in'))
      FROM public.deal_activities a WHERE a.deal_id = d.id
    ),
    'replies', (
      SELECT JSONB_BUILD_OBJECT(
        'count', COALESCE(SUM(x.n), 0),
        'by_sentiment', COALESCE(JSONB_OBJECT_AGG(x.sentiment, x.n) FILTER (WHERE x.sentiment IS NOT NULL), '{}'::JSONB))
      FROM (
        SELECT COALESCE(LOWER(NULLIF(BTRIM(a.metadata->>'sentiment'), '')), 'unknown') AS sentiment, COUNT(*) AS n
        FROM public.deal_activities a
        WHERE a.deal_id = d.id AND a.activity_type IN ('email_in', 'crm_email_in', 'linkedin_in')
        GROUP BY 1
      ) x
    ),
    'people', JSONB_BUILD_OBJECT(
      'engaged', d.people_engaged,
      'total', (SELECT COUNT(*) FROM public.deal_people dp WHERE dp.deal_id = d.id)),
    'tasks', (
      SELECT JSONB_BUILD_OBJECT(
        'done', COUNT(*) FILTER (WHERE t.status::TEXT = 'completed'),
        'open', COUNT(*) FILTER (WHERE t.status::TEXT IN ('pending', 'in_progress', 'scheduled', 'in_review')),
        'overdue', COUNT(*) FILTER (WHERE t.status::TEXT IN ('pending', 'in_progress', 'scheduled', 'in_review')
                                      AND t.due_date < NOW()),
        'cancelled', COUNT(*) FILTER (WHERE t.status::TEXT = 'cancelled'))
      FROM public.tasks t WHERE t.deal_id = d.id AND t.organization_id = d.organization_id
    ),
    'signals', JSONB_BUILD_OBJECT(
      'count', (SELECT COUNT(*) FROM public.deal_activities a WHERE a.deal_id = d.id AND a.activity_type = 'signal'),
      'recent', COALESCE((
        SELECT JSONB_AGG(JSONB_BUILD_OBJECT('at', s.created_at, 'title', s.title) ORDER BY s.created_at DESC, s.id DESC)
        FROM (SELECT a.* FROM public.deal_activities a WHERE a.deal_id = d.id AND a.activity_type = 'signal'
              ORDER BY a.created_at DESC, a.id DESC LIMIT 10) s
      ), '[]'::JSONB)),
    'value_changes', COALESCE((
      SELECT JSONB_AGG(JSONB_BUILD_OBJECT('at', v.created_at,
               'from_amount', v.metadata->'from_amount', 'to_amount', v.metadata->'to_amount',
               'from_currency', v.metadata->'from_currency', 'to_currency', v.metadata->'to_currency')
             ORDER BY v.created_at DESC, v.id DESC)
      FROM (SELECT a.* FROM public.deal_activities a WHERE a.deal_id = d.id AND a.activity_type = 'amount_change'
            ORDER BY a.created_at DESC, a.id DESC LIMIT 20) v
    ), '[]'::JSONB),
    'expected_close_changes', COALESCE((
      SELECT JSONB_AGG(JSONB_BUILD_OBJECT('at', v.created_at, 'metadata', v.metadata) ORDER BY v.created_at DESC, v.id DESC)
      FROM (SELECT a.* FROM public.deal_activities a WHERE a.deal_id = d.id AND a.activity_type = 'expected_close_change'
            ORDER BY a.created_at DESC, a.id DESC LIMIT 20) v
    ), '[]'::JSONB),
    'health', (
      SELECT JSONB_BUILD_OBJECT('state', h.state, 'facts', h.facts)
      FROM public.crm_deal_health(d.organization_id, ARRAY[d.id]) h
    ),
    'record', (SELECT TO_JSONB(r) - 'organization_id' FROM public.deal_records r WHERE r.deal_id = d.id)
  ) INTO v_result;

  RETURN v_result;
END;
$$;

-- ------------------------------------------------------------
-- 2. crm_pipeline_report(p_organization_id, p_pipeline_id, p_from, p_to) returns jsonb
--    p_from and p_to are UTC days, both included (at most 3 years apart). Sections:
--    open (live): by_stage [{stage_id, name, meaning, position, probability, currency, count, value,
--      weighted_value}], forecast [{month 'YYYY-MM', currency, count, value, weighted_value}] by expected close
--      date, stuck {count, deals: [{deal_id, name, stage_id, days_in_stage, stage_median_days}] up to 50} (over
--      the stage median, sample 5 or more).
--    history (deal_records closed in the period): won, lost, win_rate (won / (won + lost), 3 decimals),
--      avg_cycle_days_won, won_value [{currency, value, avg}], loss_reasons and win_reasons [{code, label, count}],
--      competitors [{name, count}], by_owner, by_source [{key, won, lost}], by_offer [{offer_id, name, won, lost}],
--      conversion [{stage_id, name, position, reached, moved_on}] (records whose stage path reached the stage,
--      and of those the ones that reached a later stage or were won).
--    trend: the rollup's 'total' rows of the period [{day, currency, open_count, open_value, entered, left,
--      won_count, won_value, lost_count, lost_value}].
--    owners: [{owner_user_id, open_deals, tasks_done (completed in the period, by completed_at, else updated_at), tasks_overdue (now)}],
--    untouched: [{deal_id, name, owner_user_id, days_since_activity}] up to 50, open deals by last activity.
--    Refusals: 22023 input_invalid; P0002 pipeline_not_found.
-- ------------------------------------------------------------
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
    JOIN public.pipeline_stage_stats s ON s.pipeline_stage_id = o.pipeline_stage_id AND s.organization_id = p_organization_id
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

-- ------------------------------------------------------------
-- 3. crm_workspace_cards(p_organization_id) returns jsonb
--    [{pipeline_id, name, kind, is_default, open: [{currency, count, value}], open_as_of (the rollup day, or
--      'live'), quarter: {won, lost, win_rate}, stuck, overdue_tasks}] for the active pipelines in their order.
--    stuck counts open deals over their stage median (sample 5 or more); overdue_tasks sums the open deals'
--    overdue_tasks column (460, kept by Modal).
-- ------------------------------------------------------------
CREATE OR REPLACE FUNCTION public.crm_workspace_cards(p_organization_id TEXT)
RETURNS JSONB
LANGUAGE sql
STABLE
SECURITY DEFINER
SET search_path = public, pg_temp
AS $$
  WITH pipes AS (
    SELECT p.* FROM public.pipelines p WHERE p.organization_id = p_organization_id AND p.state = 'active'
  ),
  latest AS (
    SELECT p.id AS pipeline_id,
           (SELECT MAX(s.day) FROM public.pipeline_daily_stats s
            WHERE s.pipeline_id = p.id AND s.organization_id = p_organization_id) AS day
    FROM pipes p
  )
  SELECT COALESCE(JSONB_AGG(JSONB_BUILD_OBJECT(
    'pipeline_id', p.id,
    'name', p.name,
    'kind', p.kind,
    'is_default', p.is_default,
    'open_as_of', COALESCE(l.day::TEXT, 'live'),
    'open', CASE WHEN l.day IS NOT NULL THEN COALESCE((
        SELECT JSONB_AGG(JSONB_BUILD_OBJECT('currency', s.currency, 'count', s.open_count, 'value', s.open_value)
               ORDER BY s.currency)
        FROM public.pipeline_daily_stats s
        WHERE s.pipeline_id = p.id AND s.organization_id = p_organization_id AND s.day = l.day
          AND s.stage_key = 'total' AND s.open_count > 0
      ), '[]'::JSONB)
      ELSE COALESCE((
        SELECT JSONB_AGG(JSONB_BUILD_OBJECT('currency', g.currency, 'count', g.n, 'value', g.v) ORDER BY g.currency)
        FROM (SELECT d.currency, COUNT(*) AS n, SUM(COALESCE(d.amount, 0)) AS v FROM public.deals d
              WHERE d.organization_id = p_organization_id AND d.pipeline_id = p.id AND d.closed_at IS NULL
              GROUP BY d.currency) g
      ), '[]'::JSONB) END,
    'quarter', (
      SELECT JSONB_BUILD_OBJECT(
        'won', COUNT(*) FILTER (WHERE r.outcome = 'won'),
        'lost', COUNT(*) FILTER (WHERE r.outcome = 'lost'),
        'win_rate', CASE WHEN COUNT(*) > 0 THEN ROUND(COUNT(*) FILTER (WHERE r.outcome = 'won')::NUMERIC / COUNT(*), 3) END)
      FROM public.deal_records r
      WHERE r.organization_id = p_organization_id AND r.pipeline_id = p.id
        AND r.closed_at >= DATE_TRUNC('quarter', NOW() AT TIME ZONE 'UTC') AT TIME ZONE 'UTC'
    ),
    'stuck', (
      SELECT COUNT(*) FROM public.deals d
      JOIN public.pipeline_stage_stats s ON s.pipeline_stage_id = d.pipeline_stage_id AND s.organization_id = p_organization_id
      WHERE d.organization_id = p_organization_id AND d.pipeline_id = p.id AND d.closed_at IS NULL
        AND s.sample_size >= 5 AND s.median_days IS NOT NULL
        AND d.stage_updated_at < NOW() - MAKE_INTERVAL(secs => (s.median_days * 86400)::DOUBLE PRECISION)
    ),
    'overdue_tasks', (
      SELECT COALESCE(SUM(d.overdue_tasks), 0) FROM public.deals d
      WHERE d.organization_id = p_organization_id AND d.pipeline_id = p.id AND d.closed_at IS NULL
    )
  ) ORDER BY p.sort_order, p.id), '[]'::JSONB)
  FROM pipes p
  JOIN latest l ON l.pipeline_id = p.id;
$$;

COMMENT ON FUNCTION public.crm_deal_report(TEXT, UUID) IS
  '470 (CRM DB-11, C35): the drawer''s Report tab: stage path against medians, touches, replies, tasks, signals, value moves, health, record.';
COMMENT ON FUNCTION public.crm_pipeline_report(TEXT, UUID, DATE, DATE) IS
  '470 (CRM DB-11, C35): the Pipeline report: open live, history from deal_records, trend from the rollup, owners.';
COMMENT ON FUNCTION public.crm_workspace_cards(TEXT) IS
  '470 (CRM DB-11, C35): one dashboard card per active pipeline.';

REVOKE ALL ON FUNCTION public.crm_deal_report(TEXT, UUID) FROM PUBLIC, anon, authenticated;
REVOKE ALL ON FUNCTION public.crm_pipeline_report(TEXT, UUID, DATE, DATE) FROM PUBLIC, anon, authenticated;
REVOKE ALL ON FUNCTION public.crm_workspace_cards(TEXT) FROM PUBLIC, anon, authenticated;
GRANT EXECUTE ON FUNCTION public.crm_deal_report(TEXT, UUID) TO service_role;
GRANT EXECUTE ON FUNCTION public.crm_pipeline_report(TEXT, UUID, DATE, DATE) TO service_role;
GRANT EXECUTE ON FUNCTION public.crm_workspace_cards(TEXT) TO service_role;
