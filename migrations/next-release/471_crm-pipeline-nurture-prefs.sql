-- ============================================================
-- Migration: 471_crm-pipeline-nurture-prefs
-- Date:      2026-12-01
-- Purpose:   CRM build DB-12 (A to Z plan section 6 and 10.4 DB-12; C21 to C23, C57 to C61; core plan 4.8; contract
--            docs/CONTRACT_CRM.md 6.1 and section 13 item 11).
--              1. pipeline_nurture_prefs: one row per pipeline, typed columns (Timing, Channels, Voice). The defaults
--                 are today's fixed values in Modal (deal_nurture_service.py: NURTURE_STALE_DAYS 14,
--                 CADENCE_SLOW_FROM_CYCLE 4, CADENCE_SLOW_DAYS 28, COLD_DAYS 180, AGED_CLOSE_DAYS 365), so a
--                 pipeline nobody edits behaves as today.
--              2. pipeline_quiet_periods: date ranges with no timed follow-up.
--              3. pipeline_account_care: check-in days (90), renewal lead days (60), the upsell rule (on).
--              Rows of 1 and 3 are made with the pipeline (trigger) and for every pipeline that exists now; the
--              reader also makes a missing row, so a missing row always reads as the defaults.
--              4. Functions: crm_pipeline_settings (read, several pipelines at once, for M-8, M-9, M-12 and W-10),
--                 set_crm_pipeline_nurture_prefs, set_crm_pipeline_account_care, add_crm_pipeline_quiet_period,
--                 delete_crm_pipeline_quiet_period. An archived pipeline is read only (as update_crm_pipeline, 464).
--              5. The account care stop (core plan 4.8, contract 13 item 11): when a pipeline is archived, its open
--                 check-in tasks (metadata.reason 'account_checkin', metadata.pipeline_id) are cancelled with
--                 cancelled_reason 'pipeline_archived'. No renewal deal is made in it: 464's guard already refuses a
--                 new deal in a pipeline that is not active.
--            Materials per pipeline are 459's pipeline_materials (edited by update_crm_pipeline, 464). Hidden lesson
--            lines live on their row (DB-11, contract 6.4); no organization_settings flag.
-- Projects:  selltonai-database/supabase (owner); selltonai-modal (M-8, M-9, M-12 read the settings; M-12 writes the
--            check-in task metadata); selltonai app (W-10 reads and saves the settings).
-- Contract:  Additive. Three tables, one trigger on pipelines (insert: the rows; state: the account care stop),
--            nine functions. No change to an existing table, column, function or task.
-- Depends:   459 (pipelines), 464 (pipeline states), the tasks table and its task_status enum.
-- Rollback:  rollback/471_crm-pipeline-nurture-prefs.rollback.sql
-- ============================================================

SET LOCAL lock_timeout = '10s';

-- ------------------------------------------------------------
-- 0. A list of short texts: at most p_max_items, each 1 to p_max_len characters (never_words, never_topics).
-- ------------------------------------------------------------
CREATE OR REPLACE FUNCTION public.crm_text_list_ok(p_items TEXT[], p_max_items INTEGER, p_max_len INTEGER)
RETURNS BOOLEAN
LANGUAGE sql
IMMUTABLE
SET search_path = public, pg_temp
AS $$
  SELECT p_items IS NOT NULL
     AND COALESCE(CARDINALITY(p_items), 0) <= p_max_items
     AND NOT EXISTS (
       SELECT 1 FROM UNNEST(p_items) AS item(v)
       WHERE item.v IS NULL OR BTRIM(item.v) = '' OR LENGTH(item.v) > p_max_len
     );
$$;

-- Trimmed, without blanks and without repeats (case-insensitive, the first kept), in the given order.
CREATE OR REPLACE FUNCTION public.crm_clean_text_list(p_items TEXT[])
RETURNS TEXT[]
LANGUAGE sql
IMMUTABLE
SET search_path = public, pg_temp
AS $$
  SELECT COALESCE(ARRAY_AGG(kept.w ORDER BY kept.n), '{}'::TEXT[])
  FROM (
    SELECT DISTINCT ON (LOWER(BTRIM(item.v))) BTRIM(item.v) AS w, item.n
    FROM UNNEST(COALESCE(p_items, '{}'::TEXT[])) WITH ORDINALITY AS item(v, n)
    WHERE BTRIM(COALESCE(item.v, '')) <> ''
    ORDER BY LOWER(BTRIM(item.v)), item.n
  ) kept;
$$;

-- ------------------------------------------------------------
-- 1. pipeline_nurture_prefs (contract 6.1)
-- ------------------------------------------------------------
CREATE TABLE IF NOT EXISTS public.pipeline_nurture_prefs (
  pipeline_id UUID PRIMARY KEY REFERENCES public.pipelines(id) ON DELETE CASCADE,
  organization_id TEXT NOT NULL REFERENCES public.organization(id) ON DELETE CASCADE,
  early_days INTEGER NOT NULL DEFAULT 14,
  slow_from_cycle INTEGER NOT NULL DEFAULT 4,
  later_days INTEGER NOT NULL DEFAULT 28,
  max_touches INTEGER,
  cold_days INTEGER NOT NULL DEFAULT 180,
  close_days INTEGER NOT NULL DEFAULT 365,
  send_days SMALLINT[] NOT NULL DEFAULT '{1,2,3,4,5}',
  send_start TIME NOT NULL DEFAULT '09:00',
  send_end TIME NOT NULL DEFAULT '17:00',
  timezone_mode TEXT NOT NULL DEFAULT 'owner',
  email_enabled BOOLEAN NOT NULL DEFAULT TRUE,
  linkedin_enabled BOOLEAN NOT NULL DEFAULT TRUE,
  calls_enabled BOOLEAN NOT NULL DEFAULT FALSE,
  channel_order TEXT NOT NULL DEFAULT 'alternate',
  sender_mode TEXT NOT NULL DEFAULT 'deal_owner',
  sender_user_id TEXT REFERENCES public."user"(id) ON DELETE SET NULL,
  tone TEXT NOT NULL DEFAULT 'brand',
  tone_words TEXT,
  formality TEXT NOT NULL DEFAULT 'auto',
  language_mode TEXT NOT NULL DEFAULT 'play',
  language TEXT,
  never_words TEXT[] NOT NULL DEFAULT '{}',
  never_topics TEXT[] NOT NULL DEFAULT '{}',
  updated_by_user_id TEXT REFERENCES public."user"(id) ON DELETE SET NULL,
  created_at TIMESTAMPTZ NOT NULL DEFAULT NOW(),
  updated_at TIMESTAMPTZ NOT NULL DEFAULT NOW(),
  CONSTRAINT pipeline_nurture_prefs_early_days_check CHECK (early_days BETWEEN 1 AND 365),
  CONSTRAINT pipeline_nurture_prefs_slow_from_cycle_check CHECK (slow_from_cycle BETWEEN 1 AND 50),
  CONSTRAINT pipeline_nurture_prefs_later_days_check CHECK (later_days BETWEEN 1 AND 365),
  CONSTRAINT pipeline_nurture_prefs_max_touches_check CHECK (max_touches IS NULL OR max_touches BETWEEN 1 AND 1000),
  CONSTRAINT pipeline_nurture_prefs_cold_days_check CHECK (cold_days BETWEEN 7 AND 1095),
  CONSTRAINT pipeline_nurture_prefs_close_days_check CHECK (close_days BETWEEN 30 AND 1825 AND close_days > cold_days),
  CONSTRAINT pipeline_nurture_prefs_send_days_check CHECK (
    CARDINALITY(send_days) BETWEEN 1 AND 7 AND send_days <@ '{1,2,3,4,5,6,7}'::SMALLINT[]
  ),
  CONSTRAINT pipeline_nurture_prefs_send_hours_check CHECK (send_start < send_end),
  CONSTRAINT pipeline_nurture_prefs_timezone_mode_check CHECK (timezone_mode IN ('owner', 'workspace')),
  CONSTRAINT pipeline_nurture_prefs_channel_order_check CHECK (
    channel_order IN ('alternate', 'email_first', 'linkedin_first')
  ),
  CONSTRAINT pipeline_nurture_prefs_sender_mode_check CHECK (sender_mode IN ('deal_owner', 'named_user')),
  CONSTRAINT pipeline_nurture_prefs_tone_check CHECK (tone IN ('brand', 'direct', 'warm', 'consultative')),
  CONSTRAINT pipeline_nurture_prefs_tone_words_check CHECK (tone_words IS NULL OR LENGTH(tone_words) <= 300),
  CONSTRAINT pipeline_nurture_prefs_formality_check CHECK (formality IN ('auto', 'formal', 'informal')),
  CONSTRAINT pipeline_nurture_prefs_language_check CHECK (
    (language_mode = 'play' AND language IS NULL)
    OR (language_mode = 'fixed' AND language IS NOT NULL AND language ~ '^[a-z]{2}$')
  ),
  CONSTRAINT pipeline_nurture_prefs_never_words_check CHECK (public.crm_text_list_ok(never_words, 30, 60)),
  CONSTRAINT pipeline_nurture_prefs_never_topics_check CHECK (public.crm_text_list_ok(never_topics, 10, 200))
);
CREATE INDEX IF NOT EXISTS idx_pipeline_nurture_prefs_org ON public.pipeline_nurture_prefs (organization_id);

-- ------------------------------------------------------------
-- 2. pipeline_quiet_periods (contract 6.1)
-- ------------------------------------------------------------
CREATE TABLE IF NOT EXISTS public.pipeline_quiet_periods (
  id UUID PRIMARY KEY DEFAULT gen_random_uuid(),
  organization_id TEXT NOT NULL REFERENCES public.organization(id) ON DELETE CASCADE,
  pipeline_id UUID NOT NULL REFERENCES public.pipelines(id) ON DELETE CASCADE,
  starts_on DATE NOT NULL,
  ends_on DATE NOT NULL,
  label TEXT,
  created_by_user_id TEXT REFERENCES public."user"(id) ON DELETE SET NULL,
  created_at TIMESTAMPTZ NOT NULL DEFAULT NOW(),
  CONSTRAINT pipeline_quiet_periods_dates_check CHECK (ends_on >= starts_on),
  CONSTRAINT pipeline_quiet_periods_label_check CHECK (label IS NULL OR LENGTH(label) <= 80)
);
CREATE INDEX IF NOT EXISTS idx_pipeline_quiet_periods_pipeline_ends
  ON public.pipeline_quiet_periods (pipeline_id, ends_on);

-- ------------------------------------------------------------
-- 3. pipeline_account_care (contract 6.1; C21 to C23)
-- ------------------------------------------------------------
CREATE TABLE IF NOT EXISTS public.pipeline_account_care (
  pipeline_id UUID PRIMARY KEY REFERENCES public.pipelines(id) ON DELETE CASCADE,
  organization_id TEXT NOT NULL REFERENCES public.organization(id) ON DELETE CASCADE,
  checkin_days INTEGER NOT NULL DEFAULT 90,
  renewal_lead_days INTEGER NOT NULL DEFAULT 60,
  upsell_rule_enabled BOOLEAN NOT NULL DEFAULT TRUE,
  updated_by_user_id TEXT REFERENCES public."user"(id) ON DELETE SET NULL,
  updated_at TIMESTAMPTZ NOT NULL DEFAULT NOW(),
  CONSTRAINT pipeline_account_care_checkin_days_check CHECK (checkin_days BETWEEN 7 AND 730),
  CONSTRAINT pipeline_account_care_renewal_lead_days_check CHECK (renewal_lead_days BETWEEN 1 AND 365)
);
CREATE INDEX IF NOT EXISTS idx_pipeline_account_care_org ON public.pipeline_account_care (organization_id);

ALTER TABLE public.pipeline_nurture_prefs ENABLE ROW LEVEL SECURITY;
ALTER TABLE public.pipeline_quiet_periods ENABLE ROW LEVEL SECURITY;
ALTER TABLE public.pipeline_account_care ENABLE ROW LEVEL SECURITY;
REVOKE ALL ON public.pipeline_nurture_prefs FROM anon, authenticated;
REVOKE ALL ON public.pipeline_quiet_periods FROM anon, authenticated;
REVOKE ALL ON public.pipeline_account_care FROM anon, authenticated;
GRANT ALL ON public.pipeline_nurture_prefs TO service_role;
GRANT ALL ON public.pipeline_quiet_periods TO service_role;
GRANT ALL ON public.pipeline_account_care TO service_role;

-- ------------------------------------------------------------
-- 4. The rows of a pipeline, made with it; the account care stop when it is archived
-- ------------------------------------------------------------
CREATE OR REPLACE FUNCTION public.crm_pipeline_settings_rows()
RETURNS TRIGGER
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = public, pg_temp
AS $$
BEGIN
  IF TG_OP = 'INSERT' THEN
    INSERT INTO public.pipeline_nurture_prefs (pipeline_id, organization_id)
    VALUES (NEW.id, NEW.organization_id)
    ON CONFLICT (pipeline_id) DO NOTHING;
    INSERT INTO public.pipeline_account_care (pipeline_id, organization_id)
    VALUES (NEW.id, NEW.organization_id)
    ON CONFLICT (pipeline_id) DO NOTHING;
  ELSIF NEW.state = 'archived' AND OLD.state IS DISTINCT FROM 'archived' THEN
    -- Core plan 4.8: account care stops. Open check-in tasks of this pipeline are cancelled (M-12 writes
    -- metadata.reason 'account_checkin' and metadata.pipeline_id on each). A restore does not bring them back.
    UPDATE public.tasks t
    SET status = 'cancelled'::public.task_status,
        updated_at = NOW(),
        metadata = COALESCE(t.metadata, '{}'::JSONB) || JSONB_BUILD_OBJECT(
          'cancelled_reason', 'pipeline_archived',
          'cancelled_at', NOW()
        )
    WHERE t.organization_id = NEW.organization_id
      AND t.metadata->>'reason' = 'account_checkin'
      AND t.metadata->>'pipeline_id' = NEW.id::TEXT
      AND t.status IN (
        'pending'::public.task_status,
        'in_progress'::public.task_status,
        'scheduled'::public.task_status,
        'in_review'::public.task_status
      );
  END IF;
  RETURN NEW;
END;
$$;

DROP TRIGGER IF EXISTS trg_crm_pipeline_settings_rows ON public.pipelines;
CREATE TRIGGER trg_crm_pipeline_settings_rows
  AFTER INSERT OR UPDATE OF state ON public.pipelines
  FOR EACH ROW
  EXECUTE FUNCTION public.crm_pipeline_settings_rows();

-- Every pipeline that exists now gets its rows (the defaults).
INSERT INTO public.pipeline_nurture_prefs (pipeline_id, organization_id)
SELECT p.id, p.organization_id FROM public.pipelines p
ON CONFLICT (pipeline_id) DO NOTHING;
INSERT INTO public.pipeline_account_care (pipeline_id, organization_id)
SELECT p.id, p.organization_id FROM public.pipelines p
ON CONFLICT (pipeline_id) DO NOTHING;

-- ------------------------------------------------------------
-- 5. Read: crm_pipeline_settings(p_organization_id, p_pipeline_ids)
--    One row per pipeline of this workspace in the list: nurture (the prefs row as JSON, without organization_id),
--    account_care (likewise), quiet_periods (every period, oldest start first). A pipeline of another workspace or
--    an unknown id gives no row. A missing prefs or account care row is made first, so it reads as the defaults.
-- ------------------------------------------------------------
CREATE OR REPLACE FUNCTION public.crm_pipeline_settings(p_organization_id TEXT, p_pipeline_ids UUID[])
RETURNS TABLE (pipeline_id UUID, nurture JSONB, account_care JSONB, quiet_periods JSONB)
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = public, pg_temp
AS $$
BEGIN
  IF p_organization_id IS NULL OR p_pipeline_ids IS NULL OR CARDINALITY(p_pipeline_ids) > 500 THEN
    RAISE EXCEPTION 'A workspace and at most 500 pipeline ids are required'
      USING ERRCODE = '22023', DETAIL = 'input_invalid';
  END IF;

  INSERT INTO public.pipeline_nurture_prefs (pipeline_id, organization_id)
  SELECT p.id, p.organization_id FROM public.pipelines p
  WHERE p.organization_id = p_organization_id AND p.id = ANY (p_pipeline_ids)
  ON CONFLICT ON CONSTRAINT pipeline_nurture_prefs_pkey DO NOTHING;
  INSERT INTO public.pipeline_account_care (pipeline_id, organization_id)
  SELECT p.id, p.organization_id FROM public.pipelines p
  WHERE p.organization_id = p_organization_id AND p.id = ANY (p_pipeline_ids)
  ON CONFLICT ON CONSTRAINT pipeline_account_care_pkey DO NOTHING;

  RETURN QUERY
  SELECT p.id,
         TO_JSONB(n) - 'organization_id',
         TO_JSONB(a) - 'organization_id',
         COALESCE((
           SELECT JSONB_AGG(TO_JSONB(q) - 'organization_id' ORDER BY q.starts_on, q.created_at, q.id)
           FROM public.pipeline_quiet_periods q
           WHERE q.organization_id = p_organization_id AND q.pipeline_id = p.id
         ), '[]'::JSONB)
  FROM public.pipelines p
  JOIN public.pipeline_nurture_prefs n ON n.pipeline_id = p.id AND n.organization_id = p_organization_id
  JOIN public.pipeline_account_care a ON a.pipeline_id = p.id AND a.organization_id = p_organization_id
  WHERE p.organization_id = p_organization_id AND p.id = ANY (p_pipeline_ids)
  ORDER BY p.sort_order, p.id;
END;
$$;

-- The pipeline row for an edit: of this workspace, locked, not archived.
CREATE OR REPLACE FUNCTION public.crm_pipeline_for_settings_edit(p_organization_id TEXT, p_pipeline_id UUID)
RETURNS public.pipelines
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = public, pg_temp
AS $$
DECLARE
  v_pipeline public.pipelines;
BEGIN
  SELECT * INTO v_pipeline
  FROM public.pipelines p
  WHERE p.id = p_pipeline_id AND p.organization_id = p_organization_id
  FOR UPDATE;
  IF NOT FOUND THEN
    RAISE EXCEPTION 'Pipeline not found' USING ERRCODE = 'P0002', DETAIL = 'pipeline_not_found';
  END IF;
  IF v_pipeline.state = 'archived' THEN
    RAISE EXCEPTION 'An archived pipeline is read only'
      USING ERRCODE = '23514', DETAIL = 'pipeline_archived', HINT = JSONB_BUILD_OBJECT('pipeline_id', p_pipeline_id)::TEXT;
  END IF;
  RETURN v_pipeline;
END;
$$;

-- ------------------------------------------------------------
-- 6. set_crm_pipeline_nurture_prefs(p_organization_id, p_pipeline_id, p_actor_user_id, p_changes)
--    p_changes keys: the columns of pipeline_nurture_prefs except pipeline_id, organization_id, updated_by_user_id,
--    created_at, updated_at. A key left out keeps its value. Refusals: 22023 changes_invalid, changes_unsupported
--    (HINT fields), value_invalid (HINT field or constraint), sender_not_member; P0002 pipeline_not_found;
--    23514 pipeline_archived. Saved as given after: texts trimmed, never_words and never_topics without blanks
--    and repeats (case-insensitive, first kept), send_days without repeats in order, language lower case;
--    sender_user_id cleared unless named_user, language cleared unless fixed.
-- ------------------------------------------------------------
CREATE OR REPLACE FUNCTION public.set_crm_pipeline_nurture_prefs(
  p_organization_id TEXT,
  p_pipeline_id UUID,
  p_actor_user_id TEXT,
  p_changes JSONB
)
RETURNS public.pipeline_nurture_prefs
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = public, pg_temp
AS $$
DECLARE
  v_pipeline public.pipelines;
  v_row public.pipeline_nurture_prefs;
  v_unknown TEXT[];
  v_constraint TEXT;
BEGIN
  IF p_changes IS NULL OR JSONB_TYPEOF(p_changes) <> 'object' THEN
    RAISE EXCEPTION 'Preference changes must be a JSON object' USING ERRCODE = '22023', DETAIL = 'changes_invalid';
  END IF;

  SELECT ARRAY_AGG(k ORDER BY k) INTO v_unknown
  FROM JSONB_OBJECT_KEYS(p_changes) AS k
  WHERE k NOT IN (
    'early_days', 'slow_from_cycle', 'later_days', 'max_touches', 'cold_days', 'close_days', 'send_days',
    'send_start', 'send_end', 'timezone_mode', 'email_enabled', 'linkedin_enabled', 'calls_enabled',
    'channel_order', 'sender_mode', 'sender_user_id', 'tone', 'tone_words', 'formality', 'language_mode',
    'language', 'never_words', 'never_topics'
  );
  IF v_unknown IS NOT NULL THEN
    RAISE EXCEPTION 'Preference changes contain unsupported fields'
      USING ERRCODE = '22023', DETAIL = 'changes_unsupported', HINT = JSONB_BUILD_OBJECT('fields', TO_JSONB(v_unknown))::TEXT;
  END IF;

  v_pipeline := public.crm_pipeline_for_settings_edit(p_organization_id, p_pipeline_id);

  INSERT INTO public.pipeline_nurture_prefs (pipeline_id, organization_id)
  VALUES (v_pipeline.id, v_pipeline.organization_id)
  ON CONFLICT ON CONSTRAINT pipeline_nurture_prefs_pkey DO NOTHING;

  SELECT * INTO v_row FROM public.pipeline_nurture_prefs n WHERE n.pipeline_id = p_pipeline_id FOR UPDATE;

  -- Arrays must be JSON arrays of the right kind (jsonb_populate_record would read a string as an array literal).
  IF EXISTS (
    SELECT 1 FROM JSONB_EACH(p_changes) AS e(k, v)
    WHERE e.k IN ('send_days', 'never_words', 'never_topics') AND JSONB_TYPEOF(e.v) <> 'array'
  ) THEN
    RAISE EXCEPTION 'A list preference is a JSON array' USING ERRCODE = '22023', DETAIL = 'value_invalid',
      HINT = JSONB_BUILD_OBJECT('field', (
        SELECT MIN(e.k) FROM JSONB_EACH(p_changes) AS e(k, v)
        WHERE e.k IN ('send_days', 'never_words', 'never_topics') AND JSONB_TYPEOF(e.v) <> 'array'))::TEXT;
  END IF;

  BEGIN
    v_row := JSONB_POPULATE_RECORD(v_row, p_changes);
  EXCEPTION WHEN data_exception THEN
    RAISE EXCEPTION 'A preference has a value of the wrong type' USING ERRCODE = '22023', DETAIL = 'value_invalid',
      HINT = JSONB_BUILD_OBJECT('error', SQLERRM)::TEXT;
  END;

  -- Normalise.
  v_row.tone_words := NULLIF(BTRIM(COALESCE(v_row.tone_words, '')), '');
  v_row.language := NULLIF(LOWER(BTRIM(COALESCE(v_row.language, ''))), '');
  IF v_row.language_mode = 'play' THEN
    v_row.language := NULL;
  END IF;
  IF v_row.sender_mode <> 'named_user' THEN
    v_row.sender_user_id := NULL;
  ELSIF v_row.sender_user_id IS NULL OR NOT EXISTS (
    SELECT 1 FROM public.user_organizations uo
    WHERE uo.user_id = v_row.sender_user_id AND uo.organization_id = p_organization_id
  ) THEN
    RAISE EXCEPTION 'The named sender is not a member of this workspace'
      USING ERRCODE = '22023', DETAIL = 'sender_not_member',
            HINT = JSONB_BUILD_OBJECT('field', 'sender_user_id')::TEXT;
  END IF;
  v_row.send_days := COALESCE((
    SELECT ARRAY_AGG(d ORDER BY d) FROM (SELECT DISTINCT UNNEST(v_row.send_days) AS d) days WHERE d IS NOT NULL
  ), '{}'::SMALLINT[]);
  v_row.never_words := public.crm_clean_text_list(v_row.never_words);
  v_row.never_topics := public.crm_clean_text_list(v_row.never_topics);

  BEGIN
    UPDATE public.pipeline_nurture_prefs n
    SET early_days = v_row.early_days,
        slow_from_cycle = v_row.slow_from_cycle,
        later_days = v_row.later_days,
        max_touches = v_row.max_touches,
        cold_days = v_row.cold_days,
        close_days = v_row.close_days,
        send_days = v_row.send_days,
        send_start = v_row.send_start,
        send_end = v_row.send_end,
        timezone_mode = v_row.timezone_mode,
        email_enabled = v_row.email_enabled,
        linkedin_enabled = v_row.linkedin_enabled,
        calls_enabled = v_row.calls_enabled,
        channel_order = v_row.channel_order,
        sender_mode = v_row.sender_mode,
        sender_user_id = v_row.sender_user_id,
        tone = v_row.tone,
        tone_words = v_row.tone_words,
        formality = v_row.formality,
        language_mode = v_row.language_mode,
        language = v_row.language,
        never_words = v_row.never_words,
        never_topics = v_row.never_topics,
        updated_by_user_id = (SELECT u.id FROM public."user" u WHERE u.id = p_actor_user_id),
        updated_at = NOW()
    WHERE n.pipeline_id = p_pipeline_id
    RETURNING * INTO v_row;
  EXCEPTION WHEN check_violation OR not_null_violation THEN
    GET STACKED DIAGNOSTICS v_constraint = CONSTRAINT_NAME;
    RAISE EXCEPTION 'A preference is out of range' USING ERRCODE = '22023', DETAIL = 'value_invalid',
      HINT = JSONB_BUILD_OBJECT('constraint', COALESCE(NULLIF(v_constraint, ''), 'not_null'))::TEXT;
  END;

  RETURN v_row;
END;
$$;

-- ------------------------------------------------------------
-- 7. set_crm_pipeline_account_care(p_organization_id, p_pipeline_id, p_actor_user_id, p_changes)
--    p_changes keys: checkin_days (7 to 730), renewal_lead_days (1 to 365), upsell_rule_enabled. Refusals as 6.
-- ------------------------------------------------------------
CREATE OR REPLACE FUNCTION public.set_crm_pipeline_account_care(
  p_organization_id TEXT,
  p_pipeline_id UUID,
  p_actor_user_id TEXT,
  p_changes JSONB
)
RETURNS public.pipeline_account_care
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = public, pg_temp
AS $$
DECLARE
  v_pipeline public.pipelines;
  v_row public.pipeline_account_care;
  v_unknown TEXT[];
  v_constraint TEXT;
BEGIN
  IF p_changes IS NULL OR JSONB_TYPEOF(p_changes) <> 'object' THEN
    RAISE EXCEPTION 'Account care changes must be a JSON object' USING ERRCODE = '22023', DETAIL = 'changes_invalid';
  END IF;

  SELECT ARRAY_AGG(k ORDER BY k) INTO v_unknown
  FROM JSONB_OBJECT_KEYS(p_changes) AS k
  WHERE k NOT IN ('checkin_days', 'renewal_lead_days', 'upsell_rule_enabled');
  IF v_unknown IS NOT NULL THEN
    RAISE EXCEPTION 'Account care changes contain unsupported fields'
      USING ERRCODE = '22023', DETAIL = 'changes_unsupported', HINT = JSONB_BUILD_OBJECT('fields', TO_JSONB(v_unknown))::TEXT;
  END IF;

  v_pipeline := public.crm_pipeline_for_settings_edit(p_organization_id, p_pipeline_id);

  INSERT INTO public.pipeline_account_care (pipeline_id, organization_id)
  VALUES (v_pipeline.id, v_pipeline.organization_id)
  ON CONFLICT ON CONSTRAINT pipeline_account_care_pkey DO NOTHING;

  SELECT * INTO v_row FROM public.pipeline_account_care a WHERE a.pipeline_id = p_pipeline_id FOR UPDATE;

  BEGIN
    v_row := JSONB_POPULATE_RECORD(v_row, p_changes);
  EXCEPTION WHEN data_exception THEN
    RAISE EXCEPTION 'An account care value has the wrong type' USING ERRCODE = '22023', DETAIL = 'value_invalid',
      HINT = JSONB_BUILD_OBJECT('error', SQLERRM)::TEXT;
  END;

  BEGIN
    UPDATE public.pipeline_account_care a
    SET checkin_days = v_row.checkin_days,
        renewal_lead_days = v_row.renewal_lead_days,
        upsell_rule_enabled = v_row.upsell_rule_enabled,
        updated_by_user_id = (SELECT u.id FROM public."user" u WHERE u.id = p_actor_user_id),
        updated_at = NOW()
    WHERE a.pipeline_id = p_pipeline_id
    RETURNING * INTO v_row;
  EXCEPTION WHEN check_violation OR not_null_violation THEN
    GET STACKED DIAGNOSTICS v_constraint = CONSTRAINT_NAME;
    RAISE EXCEPTION 'An account care value is out of range' USING ERRCODE = '22023', DETAIL = 'value_invalid',
      HINT = JSONB_BUILD_OBJECT('constraint', COALESCE(NULLIF(v_constraint, ''), 'not_null'))::TEXT;
  END;

  RETURN v_row;
END;
$$;

-- ------------------------------------------------------------
-- 8. Quiet periods: add (at most 50 per pipeline) and delete
-- ------------------------------------------------------------
CREATE OR REPLACE FUNCTION public.add_crm_pipeline_quiet_period(
  p_organization_id TEXT,
  p_pipeline_id UUID,
  p_actor_user_id TEXT,
  p_starts_on DATE,
  p_ends_on DATE,
  p_label TEXT DEFAULT NULL
)
RETURNS public.pipeline_quiet_periods
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = public, pg_temp
AS $$
DECLARE
  v_pipeline public.pipelines;
  v_row public.pipeline_quiet_periods;
  v_label TEXT := NULLIF(BTRIM(COALESCE(p_label, '')), '');
BEGIN
  IF p_starts_on IS NULL OR p_ends_on IS NULL OR p_ends_on < p_starts_on THEN
    RAISE EXCEPTION 'A quiet period needs a start and an end on or after it'
      USING ERRCODE = '22023', DETAIL = 'dates_invalid';
  END IF;
  IF v_label IS NOT NULL AND LENGTH(v_label) > 80 THEN
    RAISE EXCEPTION 'A quiet period label has at most 80 characters' USING ERRCODE = '22023', DETAIL = 'label_too_long';
  END IF;

  v_pipeline := public.crm_pipeline_for_settings_edit(p_organization_id, p_pipeline_id);

  IF (SELECT COUNT(*) FROM public.pipeline_quiet_periods q WHERE q.pipeline_id = p_pipeline_id) >= 50 THEN
    RAISE EXCEPTION 'A pipeline has at most 50 quiet periods'
      USING ERRCODE = '23514', DETAIL = 'quiet_periods_full', HINT = JSONB_BUILD_OBJECT('pipeline_id', p_pipeline_id)::TEXT;
  END IF;

  INSERT INTO public.pipeline_quiet_periods (organization_id, pipeline_id, starts_on, ends_on, label, created_by_user_id)
  VALUES (p_organization_id, v_pipeline.id, p_starts_on, p_ends_on, v_label,
          (SELECT u.id FROM public."user" u WHERE u.id = p_actor_user_id))
  RETURNING * INTO v_row;
  RETURN v_row;
END;
$$;

CREATE OR REPLACE FUNCTION public.delete_crm_pipeline_quiet_period(p_organization_id TEXT, p_quiet_period_id UUID)
RETURNS BOOLEAN
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = public, pg_temp
AS $$
DECLARE
  v_pipeline_id UUID;
BEGIN
  SELECT q.pipeline_id INTO v_pipeline_id
  FROM public.pipeline_quiet_periods q
  WHERE q.id = p_quiet_period_id AND q.organization_id = p_organization_id;
  IF NOT FOUND THEN
    RAISE EXCEPTION 'Quiet period not found' USING ERRCODE = 'P0002', DETAIL = 'quiet_period_not_found';
  END IF;

  PERFORM public.crm_pipeline_for_settings_edit(p_organization_id, v_pipeline_id);

  DELETE FROM public.pipeline_quiet_periods q
  WHERE q.id = p_quiet_period_id AND q.organization_id = p_organization_id;
  RETURN TRUE;
END;
$$;

-- ------------------------------------------------------------
-- Comments, grants
-- ------------------------------------------------------------
COMMENT ON TABLE public.pipeline_nurture_prefs IS
  '471 (CRM DB-12): nurture preferences per pipeline (A to Z plan section 6); defaults are today''s Modal values.';
COMMENT ON TABLE public.pipeline_quiet_periods IS
  '471 (CRM DB-12): date ranges with no timed follow-up in a pipeline.';
COMMENT ON TABLE public.pipeline_account_care IS
  '471 (CRM DB-12): check-in days, renewal lead days and the upsell rule per pipeline (C21 to C23).';
COMMENT ON FUNCTION public.crm_pipeline_settings(TEXT, UUID[]) IS
  '471 (CRM DB-12): nurture, account care and quiet periods of up to 500 pipelines; a missing row reads as the defaults.';
COMMENT ON FUNCTION public.set_crm_pipeline_nurture_prefs(TEXT, UUID, TEXT, JSONB) IS
  '471 (CRM DB-12): saves the given nurture preferences; 22023 value_invalid with HINT; an archived pipeline is read only.';
COMMENT ON FUNCTION public.set_crm_pipeline_account_care(TEXT, UUID, TEXT, JSONB) IS
  '471 (CRM DB-12): saves checkin_days, renewal_lead_days, upsell_rule_enabled.';
COMMENT ON FUNCTION public.add_crm_pipeline_quiet_period(TEXT, UUID, TEXT, DATE, DATE, TEXT) IS
  '471 (CRM DB-12): adds a quiet period (at most 50 per pipeline).';
COMMENT ON FUNCTION public.delete_crm_pipeline_quiet_period(TEXT, UUID) IS
  '471 (CRM DB-12): deletes a quiet period of this workspace.';

REVOKE ALL ON FUNCTION public.crm_text_list_ok(TEXT[], INTEGER, INTEGER) FROM PUBLIC, anon, authenticated;
REVOKE ALL ON FUNCTION public.crm_clean_text_list(TEXT[]) FROM PUBLIC, anon, authenticated;
REVOKE ALL ON FUNCTION public.crm_pipeline_settings_rows() FROM PUBLIC, anon, authenticated;
REVOKE ALL ON FUNCTION public.crm_pipeline_settings(TEXT, UUID[]) FROM PUBLIC, anon, authenticated;
REVOKE ALL ON FUNCTION public.crm_pipeline_for_settings_edit(TEXT, UUID) FROM PUBLIC, anon, authenticated;
REVOKE ALL ON FUNCTION public.set_crm_pipeline_nurture_prefs(TEXT, UUID, TEXT, JSONB) FROM PUBLIC, anon, authenticated;
REVOKE ALL ON FUNCTION public.set_crm_pipeline_account_care(TEXT, UUID, TEXT, JSONB) FROM PUBLIC, anon, authenticated;
REVOKE ALL ON FUNCTION public.add_crm_pipeline_quiet_period(TEXT, UUID, TEXT, DATE, DATE, TEXT) FROM PUBLIC, anon, authenticated;
REVOKE ALL ON FUNCTION public.delete_crm_pipeline_quiet_period(TEXT, UUID) FROM PUBLIC, anon, authenticated;

GRANT EXECUTE ON FUNCTION public.crm_text_list_ok(TEXT[], INTEGER, INTEGER) TO service_role;
GRANT EXECUTE ON FUNCTION public.crm_clean_text_list(TEXT[]) TO service_role;
GRANT EXECUTE ON FUNCTION public.crm_pipeline_settings_rows() TO service_role;
GRANT EXECUTE ON FUNCTION public.crm_pipeline_settings(TEXT, UUID[]) TO service_role;
GRANT EXECUTE ON FUNCTION public.crm_pipeline_for_settings_edit(TEXT, UUID) TO service_role;
GRANT EXECUTE ON FUNCTION public.set_crm_pipeline_nurture_prefs(TEXT, UUID, TEXT, JSONB) TO service_role;
GRANT EXECUTE ON FUNCTION public.set_crm_pipeline_account_care(TEXT, UUID, TEXT, JSONB) TO service_role;
GRANT EXECUTE ON FUNCTION public.add_crm_pipeline_quiet_period(TEXT, UUID, TEXT, DATE, DATE, TEXT) TO service_role;
GRANT EXECUTE ON FUNCTION public.delete_crm_pipeline_quiet_period(TEXT, UUID) TO service_role;
