-- ============================================================
-- Migration: 469_crm-pipeline-rollups-lessons
-- Date:      2026-12-01
-- Purpose:   CRM build DB-11, part 1 (core plan 5.3 and 5.5, C33, C34, C35; A to Z plan 9.5 and 10.4 DB-11, C69;
--            contract docs/CONTRACT_CRM.md 6.4).
--              1. pipeline_daily_stats: per pipeline, day, stage_key (a stage id, or 'won', 'lost', 'total') and
--                 currency: open count and value (the snapshot at the refresh), entered, left, won and lost count
--                 and value. refresh_crm_pipeline_stats(p_organization_id, p_pipeline_id, p_day) rewrites one day
--                 of one pipeline (Modal's nightly pass, right after midnight UTC, for pipelines with a change).
--              2. pipeline_lessons and pipeline_lesson_lines (C33, C34): the lessons of a pipeline, or of the
--                 workspace (pipeline_id NULL), each line with its deals (3 or more); a hidden line is read by no
--                 writer and stays hidden when the same line is built again.
--                 save_crm_pipeline_lessons, set_crm_lesson_line_hidden, crm_pipeline_lessons (the read; writers
--                 never get hidden lines), crm_lessons_due (pipelines due today: own weekday from the id, 10 or
--                 more closed deals, a close since the last build).
-- Projects:  selltonai-database/supabase (owner); selltonai-modal (M-11 builds the lessons, the nightly refresh);
--            selltonai app (W-9 reports, W-11 lessons in the Knowledge Brain).
-- Contract:  Additive. Three tables, six functions. No change to an existing table or function.
-- Depends:   467 (deal_records), 459 (pipelines, pipeline_stages), 460 (pipeline_id on deals), 464 (pipeline_move
--            activities), 349 (deal_activities).
-- Rollback:  rollback/469_crm-pipeline-rollups-lessons.rollback.sql
-- ============================================================

SET LOCAL lock_timeout = '10s';

-- ------------------------------------------------------------
-- 1. pipeline_daily_stats (contract 6.4)
-- ------------------------------------------------------------
CREATE TABLE IF NOT EXISTS public.pipeline_daily_stats (
  organization_id TEXT NOT NULL REFERENCES public.organization(id) ON DELETE CASCADE,
  pipeline_id UUID NOT NULL REFERENCES public.pipelines(id) ON DELETE CASCADE,
  day DATE NOT NULL,
  stage_key TEXT NOT NULL,
  currency TEXT NOT NULL,
  open_count INTEGER NOT NULL DEFAULT 0,
  open_value NUMERIC NOT NULL DEFAULT 0,
  entered INTEGER NOT NULL DEFAULT 0,
  "left" INTEGER NOT NULL DEFAULT 0,
  won_count INTEGER NOT NULL DEFAULT 0,
  won_value NUMERIC NOT NULL DEFAULT 0,
  lost_count INTEGER NOT NULL DEFAULT 0,
  lost_value NUMERIC NOT NULL DEFAULT 0,
  refreshed_at TIMESTAMPTZ NOT NULL DEFAULT NOW(),
  PRIMARY KEY (pipeline_id, day, stage_key, currency)
);
CREATE INDEX IF NOT EXISTS idx_pipeline_daily_stats_org_day ON public.pipeline_daily_stats (organization_id, day);

-- ------------------------------------------------------------
-- 2. Lessons (contract 6.4)
-- ------------------------------------------------------------
CREATE TABLE IF NOT EXISTS public.pipeline_lessons (
  id UUID PRIMARY KEY DEFAULT gen_random_uuid(),
  organization_id TEXT NOT NULL REFERENCES public.organization(id) ON DELETE CASCADE,
  pipeline_id UUID REFERENCES public.pipelines(id) ON DELETE CASCADE,
  built_at TIMESTAMPTZ NOT NULL DEFAULT NOW(),
  closed_deals INTEGER NOT NULL DEFAULT 0,
  organization_file_id UUID REFERENCES public.organization_files(id) ON DELETE SET NULL,
  last_closed_at TIMESTAMPTZ,
  CONSTRAINT pipeline_lessons_closed_deals_check CHECK (closed_deals >= 0),
  CONSTRAINT pipeline_lessons_one_per_pipeline UNIQUE NULLS NOT DISTINCT (organization_id, pipeline_id)
);

CREATE TABLE IF NOT EXISTS public.pipeline_lesson_lines (
  id UUID PRIMARY KEY DEFAULT gen_random_uuid(),
  organization_id TEXT NOT NULL REFERENCES public.organization(id) ON DELETE CASCADE,
  lesson_id UUID NOT NULL REFERENCES public.pipeline_lessons(id) ON DELETE CASCADE,
  position INTEGER NOT NULL,
  line TEXT NOT NULL,
  deal_count INTEGER NOT NULL,
  deal_ids UUID[] NOT NULL,
  hidden BOOLEAN NOT NULL DEFAULT FALSE,
  hidden_by_user_id TEXT REFERENCES public."user"(id) ON DELETE SET NULL,
  hidden_at TIMESTAMPTZ,
  created_at TIMESTAMPTZ NOT NULL DEFAULT NOW(),
  CONSTRAINT pipeline_lesson_lines_line_check CHECK (BTRIM(line) <> '' AND LENGTH(line) <= 500),
  CONSTRAINT pipeline_lesson_lines_deal_count_check CHECK (deal_count >= 3 AND deal_count = CARDINALITY(deal_ids)),
  CONSTRAINT pipeline_lesson_lines_position_key UNIQUE (lesson_id, position)
);

ALTER TABLE public.pipeline_daily_stats ENABLE ROW LEVEL SECURITY;
ALTER TABLE public.pipeline_lessons ENABLE ROW LEVEL SECURITY;
ALTER TABLE public.pipeline_lesson_lines ENABLE ROW LEVEL SECURITY;
REVOKE ALL ON public.pipeline_daily_stats FROM anon, authenticated;
REVOKE ALL ON public.pipeline_lessons FROM anon, authenticated;
REVOKE ALL ON public.pipeline_lesson_lines FROM anon, authenticated;
GRANT ALL ON public.pipeline_daily_stats TO service_role;
GRANT ALL ON public.pipeline_lessons TO service_role;
GRANT ALL ON public.pipeline_lesson_lines TO service_role;

-- ------------------------------------------------------------
-- 3. refresh_crm_pipeline_stats(p_organization_id, p_pipeline_id, p_day) returns integer (rows written)
--    The day is a UTC day. Open numbers are the deals open at the refresh, by their stage; entered and left count
--    the day's stage changes, new deals and pipeline moves; won and lost read deal_records closed that day.
--    The 'total' rows: open numbers of the pipeline, deals created in or moved into it (entered), moved out (left),
--    won and lost. A deal without an amount counts with value 0. Refusals: 22023 input_invalid; P0002
--    pipeline_not_found.
-- ------------------------------------------------------------
CREATE OR REPLACE FUNCTION public.refresh_crm_pipeline_stats(
  p_organization_id TEXT,
  p_pipeline_id UUID,
  p_day DATE DEFAULT ((NOW() AT TIME ZONE 'UTC')::DATE - 1)
)
RETURNS INTEGER
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = public, pg_temp
AS $$
DECLARE
  v_from TIMESTAMPTZ;
  v_to TIMESTAMPTZ;
  v_count INTEGER;
BEGIN
  IF p_day IS NULL THEN
    RAISE EXCEPTION 'A day is required' USING ERRCODE = '22023', DETAIL = 'input_invalid';
  END IF;
  IF NOT EXISTS (
    SELECT 1 FROM public.pipelines p WHERE p.id = p_pipeline_id AND p.organization_id = p_organization_id
  ) THEN
    RAISE EXCEPTION 'Pipeline not found' USING ERRCODE = 'P0002', DETAIL = 'pipeline_not_found';
  END IF;

  v_from := p_day::TIMESTAMP AT TIME ZONE 'UTC';
  v_to := (p_day + 1)::TIMESTAMP AT TIME ZONE 'UTC';

  DELETE FROM public.pipeline_daily_stats s WHERE s.pipeline_id = p_pipeline_id AND s.day = p_day;

  INSERT INTO public.pipeline_daily_stats (
    organization_id, pipeline_id, day, stage_key, currency, open_count, open_value, entered, "left",
    won_count, won_value, lost_count, lost_value, refreshed_at
  )
  WITH open_deals AS (
    SELECT d.pipeline_stage_id::TEXT AS stage_key, d.currency, COUNT(*)::INTEGER AS n, SUM(COALESCE(d.amount, 0)) AS v
    FROM public.deals d
    WHERE d.organization_id = p_organization_id AND d.pipeline_id = p_pipeline_id AND d.closed_at IS NULL
      AND d.pipeline_stage_id IS NOT NULL
    GROUP BY d.pipeline_stage_id, d.currency
  ),
  day_events AS (
    -- stage moves inside this pipeline (the deal is in it now); Won and Lost have no stage (the won and lost rows)
    SELECT a.activity_type, a.metadata, d.currency, d.pipeline_id AS deal_pipeline_id
    FROM public.deal_activities a
    JOIN public.deals d ON d.id = a.deal_id
    WHERE a.organization_id = p_organization_id
      AND a.created_at >= v_from AND a.created_at < v_to
      AND a.activity_type IN ('deal_created', 'stage_change', 'pipeline_move')
      AND (d.pipeline_id = p_pipeline_id
           OR (a.activity_type = 'pipeline_move' AND a.metadata->>'from_pipeline_id' = p_pipeline_id::TEXT))
  ),
  moves AS (
    SELECT (CASE WHEN public.crm_stage_meaning(e.metadata->>'stage') IS NOT NULL
            THEN public.crm_pipeline_stage_for_meaning(p_pipeline_id, public.crm_stage_meaning(e.metadata->>'stage')) END)::TEXT AS stage_key,
           e.currency, 1 AS entered, 0 AS left_n,
           CASE WHEN public.crm_stage_meaning(e.metadata->>'stage') IS NOT NULL THEN 1 ELSE 0 END AS total_in, 0 AS total_out
    FROM day_events e
    WHERE e.activity_type = 'deal_created' AND e.deal_pipeline_id = p_pipeline_id
    UNION ALL
    SELECT (CASE WHEN public.crm_stage_meaning(e.metadata->>'to') IS NOT NULL
            THEN public.crm_pipeline_stage_for_meaning(p_pipeline_id, public.crm_stage_meaning(e.metadata->>'to')) END)::TEXT,
           e.currency, 1, 0, 0, 0
    FROM day_events e
    WHERE e.activity_type = 'stage_change' AND e.deal_pipeline_id = p_pipeline_id
    UNION ALL
    SELECT (CASE WHEN public.crm_stage_meaning(e.metadata->>'from') IS NOT NULL
            THEN public.crm_pipeline_stage_for_meaning(p_pipeline_id, public.crm_stage_meaning(e.metadata->>'from')) END)::TEXT,
           e.currency, 0, 1, 0, 0
    FROM day_events e
    WHERE e.activity_type = 'stage_change' AND e.deal_pipeline_id = p_pipeline_id
    UNION ALL
    SELECT e.metadata->>'to_stage_id', e.currency, 1, 0, 1, 0
    FROM day_events e
    WHERE e.activity_type = 'pipeline_move' AND e.metadata->>'to_pipeline_id' = p_pipeline_id::TEXT
    UNION ALL
    SELECT e.metadata->>'from_stage_id', e.currency, 0, 1, 0, 1
    FROM day_events e
    WHERE e.activity_type = 'pipeline_move' AND e.metadata->>'from_pipeline_id' = p_pipeline_id::TEXT
  ),
  closes AS (
    SELECT r.outcome, COALESCE(r.currency, 'USD') AS currency, COUNT(*)::INTEGER AS n, SUM(COALESCE(r.amount, 0)) AS v
    FROM public.deal_records r
    WHERE r.organization_id = p_organization_id AND r.pipeline_id = p_pipeline_id
      AND r.closed_at >= v_from AND r.closed_at < v_to
    GROUP BY r.outcome, COALESCE(r.currency, 'USD')
  ),
  parts AS (
    SELECT o.stage_key, o.currency, o.n AS open_count, o.v AS open_value, 0 AS entered, 0 AS left_n,
           0 AS won_count, 0::NUMERIC AS won_value, 0 AS lost_count, 0::NUMERIC AS lost_value
    FROM open_deals o
    UNION ALL
    SELECT 'total', o.currency, o.n, o.v, 0, 0, 0, 0, 0, 0 FROM open_deals o
    UNION ALL
    SELECT m.stage_key, m.currency, 0, 0, m.entered, m.left_n, 0, 0, 0, 0 FROM moves m WHERE m.stage_key IS NOT NULL
    UNION ALL
    SELECT 'total', m.currency, 0, 0, m.total_in, m.total_out, 0, 0, 0, 0 FROM moves m WHERE m.total_in + m.total_out > 0
    UNION ALL
    SELECT c.outcome, c.currency, 0, 0, 0, 0,
           CASE WHEN c.outcome = 'won' THEN c.n ELSE 0 END, CASE WHEN c.outcome = 'won' THEN c.v ELSE 0 END,
           CASE WHEN c.outcome = 'lost' THEN c.n ELSE 0 END, CASE WHEN c.outcome = 'lost' THEN c.v ELSE 0 END
    FROM closes c
    UNION ALL
    SELECT 'total', c.currency, 0, 0, 0, 0,
           CASE WHEN c.outcome = 'won' THEN c.n ELSE 0 END, CASE WHEN c.outcome = 'won' THEN c.v ELSE 0 END,
           CASE WHEN c.outcome = 'lost' THEN c.n ELSE 0 END, CASE WHEN c.outcome = 'lost' THEN c.v ELSE 0 END
    FROM closes c
  )
  SELECT p_organization_id, p_pipeline_id, p_day, parts.stage_key, parts.currency,
         SUM(parts.open_count)::INTEGER, SUM(parts.open_value), SUM(parts.entered)::INTEGER, SUM(parts.left_n)::INTEGER,
         SUM(parts.won_count)::INTEGER, SUM(parts.won_value), SUM(parts.lost_count)::INTEGER, SUM(parts.lost_value),
         NOW()
  FROM parts
  GROUP BY parts.stage_key, parts.currency;

  GET DIAGNOSTICS v_count = ROW_COUNT;
  RETURN v_count;
END;
$$;

-- ------------------------------------------------------------
-- 4. save_crm_pipeline_lessons(p_organization_id, p_pipeline_id, p_closed_deals, p_last_closed_at,
--    p_organization_file_id, p_lines) returns pipeline_lessons
--    p_pipeline_id NULL = the workspace summary. p_lines: [{"line": text 1 to 500, "deal_ids": [uuid, ...]}], at
--    most 30, in order; each with 3 or more distinct closed deals of the workspace that have a record (of this
--    pipeline when one is given). The lines replace the earlier ones; a line whose text (trimmed, any case) was
--    hidden stays hidden. Refusals: 22023 lines_invalid (HINT index), line_too_few_deals (HINT index),
--    deal_not_in_scope (HINT index); P0002 pipeline_not_found, file_not_found.
-- ------------------------------------------------------------
CREATE OR REPLACE FUNCTION public.save_crm_pipeline_lessons(
  p_organization_id TEXT,
  p_pipeline_id UUID,
  p_closed_deals INTEGER,
  p_last_closed_at TIMESTAMPTZ,
  p_organization_file_id UUID,
  p_lines JSONB
)
RETURNS public.pipeline_lessons
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = public, pg_temp
AS $$
DECLARE
  v_lesson public.pipeline_lessons;
  v_item RECORD;
  v_ids UUID[];
  v_hidden JSONB;
BEGIN
  IF p_lines IS NULL OR JSONB_TYPEOF(p_lines) <> 'array' OR JSONB_ARRAY_LENGTH(p_lines) > 30
     OR p_closed_deals IS NULL OR p_closed_deals < 0 THEN
    RAISE EXCEPTION 'Lines must be a JSON array of at most 30 and closed deals 0 or more'
      USING ERRCODE = '22023', DETAIL = 'lines_invalid';
  END IF;
  IF NOT EXISTS (SELECT 1 FROM public.organization o WHERE o.id = p_organization_id) THEN
    RAISE EXCEPTION 'Workspace not found' USING ERRCODE = 'P0002', DETAIL = 'workspace_not_found';
  END IF;
  IF p_pipeline_id IS NOT NULL AND NOT EXISTS (
    SELECT 1 FROM public.pipelines p WHERE p.id = p_pipeline_id AND p.organization_id = p_organization_id
  ) THEN
    RAISE EXCEPTION 'Pipeline not found' USING ERRCODE = 'P0002', DETAIL = 'pipeline_not_found';
  END IF;
  IF p_organization_file_id IS NOT NULL AND NOT EXISTS (
    SELECT 1 FROM public.organization_files f WHERE f.id = p_organization_file_id AND f.organization_id = p_organization_id
  ) THEN
    RAISE EXCEPTION 'Knowledge base file not found' USING ERRCODE = 'P0002', DETAIL = 'file_not_found';
  END IF;

  -- Check every line before writing anything.
  FOR v_item IN SELECT e.value, e.ordinality - 1 AS idx FROM JSONB_ARRAY_ELEMENTS(p_lines) WITH ORDINALITY AS e(value, ordinality) LOOP
    IF JSONB_TYPEOF(v_item.value) <> 'object' OR JSONB_TYPEOF(v_item.value->'line') <> 'string'
       OR JSONB_TYPEOF(v_item.value->'deal_ids') <> 'array'
       OR BTRIM(v_item.value->>'line') = '' OR LENGTH(BTRIM(v_item.value->>'line')) > 500 THEN
      RAISE EXCEPTION 'A lesson line needs a text of 1 to 500 characters and a deal list'
        USING ERRCODE = '22023', DETAIL = 'lines_invalid', HINT = JSONB_BUILD_OBJECT('index', v_item.idx)::TEXT;
    END IF;
    BEGIN
      SELECT ARRAY_AGG(DISTINCT x::UUID) INTO v_ids FROM JSONB_ARRAY_ELEMENTS_TEXT(v_item.value->'deal_ids') AS x;
    EXCEPTION WHEN invalid_text_representation THEN
      RAISE EXCEPTION 'A deal id is not a uuid'
        USING ERRCODE = '22023', DETAIL = 'lines_invalid', HINT = JSONB_BUILD_OBJECT('index', v_item.idx)::TEXT;
    END;
    IF COALESCE(CARDINALITY(v_ids), 0) < 3 THEN
      RAISE EXCEPTION 'A lesson line needs 3 or more deals'
        USING ERRCODE = '22023', DETAIL = 'line_too_few_deals', HINT = JSONB_BUILD_OBJECT('index', v_item.idx)::TEXT;
    END IF;
    IF EXISTS (
      SELECT 1 FROM UNNEST(v_ids) AS wanted(id)
      WHERE NOT EXISTS (
        SELECT 1 FROM public.deal_records r
        WHERE r.deal_id = wanted.id AND r.organization_id = p_organization_id
          AND (p_pipeline_id IS NULL OR r.pipeline_id = p_pipeline_id)
      )
    ) THEN
      RAISE EXCEPTION 'A deal of the line is not a closed deal of this pipeline or workspace'
        USING ERRCODE = '22023', DETAIL = 'deal_not_in_scope', HINT = JSONB_BUILD_OBJECT('index', v_item.idx)::TEXT;
    END IF;
  END LOOP;

  INSERT INTO public.pipeline_lessons AS l (organization_id, pipeline_id, built_at, closed_deals, organization_file_id, last_closed_at)
  VALUES (p_organization_id, p_pipeline_id, NOW(), p_closed_deals, p_organization_file_id, p_last_closed_at)
  ON CONFLICT ON CONSTRAINT pipeline_lessons_one_per_pipeline DO UPDATE SET
    built_at = EXCLUDED.built_at,
    closed_deals = EXCLUDED.closed_deals,
    organization_file_id = EXCLUDED.organization_file_id,
    last_closed_at = EXCLUDED.last_closed_at
  RETURNING * INTO v_lesson;

  -- Remember the hidden lines (by trimmed text, any case), then replace the set.
  SELECT COALESCE(JSONB_OBJECT_AGG(h.k, JSONB_BUILD_OBJECT('by', h.by_user, 'at', h.at)), '{}'::JSONB) INTO v_hidden
  FROM (
    SELECT DISTINCT ON (LOWER(BTRIM(ll.line))) LOWER(BTRIM(ll.line)) AS k, ll.hidden_by_user_id AS by_user, ll.hidden_at AS at
    FROM public.pipeline_lesson_lines ll
    WHERE ll.lesson_id = v_lesson.id AND ll.hidden
    ORDER BY LOWER(BTRIM(ll.line)), ll.hidden_at DESC NULLS LAST
  ) h;

  DELETE FROM public.pipeline_lesson_lines ll WHERE ll.lesson_id = v_lesson.id;

  INSERT INTO public.pipeline_lesson_lines (organization_id, lesson_id, position, line, deal_count, deal_ids, hidden,
                                            hidden_by_user_id, hidden_at)
  SELECT p_organization_id, v_lesson.id, (e.ordinality - 1)::INTEGER, BTRIM(e.value->>'line'),
         CARDINALITY(ids.deal_ids), ids.deal_ids,
         v_hidden ? LOWER(BTRIM(e.value->>'line')),
         v_hidden->LOWER(BTRIM(e.value->>'line'))->>'by',
         (v_hidden->LOWER(BTRIM(e.value->>'line'))->>'at')::TIMESTAMPTZ
  FROM JSONB_ARRAY_ELEMENTS(p_lines) WITH ORDINALITY AS e(value, ordinality)
  CROSS JOIN LATERAL (
    SELECT ARRAY_AGG(DISTINCT x::UUID ORDER BY x::UUID) AS deal_ids FROM JSONB_ARRAY_ELEMENTS_TEXT(e.value->'deal_ids') AS x
  ) ids;

  RETURN v_lesson;
END;
$$;

-- ------------------------------------------------------------
-- 5. set_crm_lesson_line_hidden(p_organization_id, p_line_id, p_actor_user_id, p_hidden) (C34 "Hide this line")
--    Refusal: P0002 line_not_found.
-- ------------------------------------------------------------
CREATE OR REPLACE FUNCTION public.set_crm_lesson_line_hidden(
  p_organization_id TEXT,
  p_line_id UUID,
  p_actor_user_id TEXT,
  p_hidden BOOLEAN
)
RETURNS public.pipeline_lesson_lines
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = public, pg_temp
AS $$
DECLARE
  v_line public.pipeline_lesson_lines;
BEGIN
  IF p_hidden IS NULL THEN
    RAISE EXCEPTION 'hidden is true or false' USING ERRCODE = '22023', DETAIL = 'input_invalid';
  END IF;
  UPDATE public.pipeline_lesson_lines ll
  SET hidden = p_hidden,
      hidden_by_user_id = CASE WHEN p_hidden THEN (SELECT u.id FROM public."user" u WHERE u.id = p_actor_user_id) END,
      hidden_at = CASE WHEN p_hidden THEN NOW() END
  WHERE ll.id = p_line_id AND ll.organization_id = p_organization_id
  RETURNING * INTO v_line;
  IF NOT FOUND THEN
    RAISE EXCEPTION 'Lesson line not found' USING ERRCODE = 'P0002', DETAIL = 'line_not_found';
  END IF;
  RETURN v_line;
END;
$$;

-- ------------------------------------------------------------
-- 6. crm_pipeline_lessons(p_organization_id, p_pipeline_ids, p_include_summary, p_include_hidden) returns jsonb
--    [{pipeline_id (null = workspace summary), lesson_id, built_at, closed_deals, last_closed_at,
--      organization_file_id, lines: [{id, position, line, deal_count, deal_ids, hidden}]}]. Writers call it with
--    p_include_hidden false (the default): a hidden line is absent (C34). The Knowledge Brain passes true.
-- ------------------------------------------------------------
CREATE OR REPLACE FUNCTION public.crm_pipeline_lessons(
  p_organization_id TEXT,
  p_pipeline_ids UUID[],
  p_include_summary BOOLEAN DEFAULT TRUE,
  p_include_hidden BOOLEAN DEFAULT FALSE
)
RETURNS JSONB
LANGUAGE sql
STABLE
SECURITY DEFINER
SET search_path = public, pg_temp
AS $$
  SELECT COALESCE(JSONB_AGG(JSONB_BUILD_OBJECT(
           'pipeline_id', l.pipeline_id,
           'lesson_id', l.id,
           'built_at', l.built_at,
           'closed_deals', l.closed_deals,
           'last_closed_at', l.last_closed_at,
           'organization_file_id', l.organization_file_id,
           'lines', COALESCE((
             SELECT JSONB_AGG(JSONB_BUILD_OBJECT('id', ll.id, 'position', ll.position, 'line', ll.line,
                                                 'deal_count', ll.deal_count, 'deal_ids', TO_JSONB(ll.deal_ids),
                                                 'hidden', ll.hidden) ORDER BY ll.position)
             FROM public.pipeline_lesson_lines ll
             WHERE ll.lesson_id = l.id AND (COALESCE(p_include_hidden, FALSE) OR NOT ll.hidden)
           ), '[]'::JSONB)
         ) ORDER BY l.pipeline_id NULLS FIRST), '[]'::JSONB)
  FROM public.pipeline_lessons l
  WHERE l.organization_id = p_organization_id
    AND (l.pipeline_id = ANY (COALESCE(p_pipeline_ids, '{}'::UUID[]))
         OR (l.pipeline_id IS NULL AND COALESCE(p_include_summary, TRUE)));
$$;

-- ------------------------------------------------------------
-- 7. crm_lessons_due(p_organization_id, p_now) returns (pipeline_id, closed_deals, last_closed_at, due_isodow)
--    The pipelines (not archived) whose weekday (from their id, 1 Monday to 7 Sunday) is p_now's UTC weekday, with 10
--    or more closed deals with a record, and a close after the last build (C33, C69). M-11 builds each, then the
--    workspace summary.
-- ------------------------------------------------------------
CREATE OR REPLACE FUNCTION public.crm_pipeline_lessons_isodow(p_pipeline_id UUID)
RETURNS INTEGER
LANGUAGE sql
IMMUTABLE
SET search_path = public, pg_temp
AS $$
  SELECT (('x' || SUBSTR(MD5(p_pipeline_id::TEXT), 1, 7))::BIT(28)::INTEGER % 7) + 1;
$$;

CREATE OR REPLACE FUNCTION public.crm_lessons_due(p_organization_id TEXT, p_now TIMESTAMPTZ DEFAULT NOW())
RETURNS TABLE (pipeline_id UUID, closed_deals INTEGER, last_closed_at TIMESTAMPTZ, due_isodow INTEGER)
LANGUAGE sql
STABLE
SECURITY DEFINER
SET search_path = public, pg_temp
AS $$
  SELECT p.id, stats.n, stats.last_closed, public.crm_pipeline_lessons_isodow(p.id)
  FROM public.pipelines p
  CROSS JOIN LATERAL (
    SELECT COUNT(*)::INTEGER AS n, MAX(r.closed_at) AS last_closed
    FROM public.deal_records r
    WHERE r.organization_id = p_organization_id AND r.pipeline_id = p.id AND r.closed_at <= p_now
  ) stats
  LEFT JOIN public.pipeline_lessons l ON l.organization_id = p_organization_id AND l.pipeline_id = p.id
  WHERE p.organization_id = p_organization_id
    AND p.state <> 'archived'
    AND public.crm_pipeline_lessons_isodow(p.id) = EXTRACT(ISODOW FROM (p_now AT TIME ZONE 'UTC'))::INTEGER
    AND stats.n >= 10
    AND stats.last_closed > COALESCE(l.last_closed_at, '-infinity'::TIMESTAMPTZ)
  ORDER BY p.sort_order, p.id;
$$;

-- ------------------------------------------------------------
-- Comments, grants
-- ------------------------------------------------------------
COMMENT ON TABLE public.pipeline_daily_stats IS
  '469 (CRM DB-11, C69): daily rollup per pipeline, stage and currency; written by refresh_crm_pipeline_stats.';
COMMENT ON TABLE public.pipeline_lessons IS
  '469 (CRM DB-11, C33): the lessons of a pipeline (pipeline_id NULL = the workspace summary).';
COMMENT ON TABLE public.pipeline_lesson_lines IS
  '469 (CRM DB-11, C33, C34): one lesson line with its 3 or more deals; a hidden line is read by no writer.';

REVOKE ALL ON FUNCTION public.refresh_crm_pipeline_stats(TEXT, UUID, DATE) FROM PUBLIC, anon, authenticated;
REVOKE ALL ON FUNCTION public.save_crm_pipeline_lessons(TEXT, UUID, INTEGER, TIMESTAMPTZ, UUID, JSONB) FROM PUBLIC, anon, authenticated;
REVOKE ALL ON FUNCTION public.set_crm_lesson_line_hidden(TEXT, UUID, TEXT, BOOLEAN) FROM PUBLIC, anon, authenticated;
REVOKE ALL ON FUNCTION public.crm_pipeline_lessons(TEXT, UUID[], BOOLEAN, BOOLEAN) FROM PUBLIC, anon, authenticated;
REVOKE ALL ON FUNCTION public.crm_pipeline_lessons_isodow(UUID) FROM PUBLIC, anon, authenticated;
REVOKE ALL ON FUNCTION public.crm_lessons_due(TEXT, TIMESTAMPTZ) FROM PUBLIC, anon, authenticated;
GRANT EXECUTE ON FUNCTION public.refresh_crm_pipeline_stats(TEXT, UUID, DATE) TO service_role;
GRANT EXECUTE ON FUNCTION public.save_crm_pipeline_lessons(TEXT, UUID, INTEGER, TIMESTAMPTZ, UUID, JSONB) TO service_role;
GRANT EXECUTE ON FUNCTION public.set_crm_lesson_line_hidden(TEXT, UUID, TEXT, BOOLEAN) TO service_role;
GRANT EXECUTE ON FUNCTION public.crm_pipeline_lessons(TEXT, UUID[], BOOLEAN, BOOLEAN) TO service_role;
GRANT EXECUTE ON FUNCTION public.crm_pipeline_lessons_isodow(UUID) TO service_role;
GRANT EXECUTE ON FUNCTION public.crm_lessons_due(TEXT, TIMESTAMPTZ) TO service_role;
