-- ============================================================
-- Migration: 513_crm-pipeline-modes-attention
-- Date:      2026-12-03
-- Purpose:   CRM lane C, C2 and C3 (PLAN_CRM_CLOSE_GAPS_2026_12_03; PLAN_CRM_FOLD_IN_2026_12_02 F2 and F3).
--            C2. pipelines.mode, one word for what Sellton does with a pipeline's deals:
--              monitor  health and reports; no scheduled draft, no signal draft, no draft on request.
--              suggest  monitor plus the needs-attention list (C3).
--              engage   suggest plus a draft when a person asks.
--              nurture  engage plus scheduled follow-ups with the pipeline's own settings (471), and signal drafts.
--              followups_enabled stays the column every reader reads (466's due query, Modal's follow-up pass, the
--              signal router, 512) and from here on is exactly (mode = 'nurture'), kept by a trigger both ways:
--                a mode written        followups_enabled = (mode = 'nurture')
--                followups_enabled on  mode = 'nurture'
--                followups_enabled off mode = 'engage' (today's "off": a person may still ask); source import or crm_sync
--                                      = back to 'monitor'
--                a new pipeline        stored as told: on = nurture, off = engage (import, crm_sync: monitor); nothing said
--                                      = nurture (import, crm_sync: monitor). followups_enabled loses its default, so
--                                      "nothing said" can be told from "on".
--                both at once and against each other: refused, 23514 mode_followups_conflict
--              Existing rows: on = nurture; off = engage for Sellton's own (what off means today), monitor for source
--              import and crm_sync (F2's default). No followups_enabled value changes.
--              The deal's own switch (nurture_enabled) is not written by any mode change; every reader asks for both.
--              set_crm_pipeline_mode(org, pipeline, actor, mode) returns pipelines, with who chose it and when.
--              The first days after follow-ups go on (the mode or the old switch): no old draft in bulk. Each open deal
--              with its own switch on gets a time no earlier than early_days from then, the quietest first, at most 20 a
--              day (more only when that would take over 60 days); a later time it already had stays. Deals with their
--              own switch off stay off. The switch itself touches no deal: it leaves a row in crm_followup_starts,
--              crm_run_followup_starts(limit) does the deals in batches (deals locked by id, never waited for), and until
--              it is finished 466's two functions answer nothing for the pipeline (466's bodies plus what is marked
--              "513"). 466's due read, which Modal's dispatcher on stage already asks every two minutes, runs up to five
--              batches itself, so the switch is safe whether or not the Modal part of this lane is deployed; that part
--              (nurture_queue.run_followup_starts) only makes it quicker and runs on a weekend too.
--              The days count from the batch that takes the first deal, not from the switch; a start that is not finished
--              a day later begins again from that moment (a time that is later already stays). Before it is finished,
--              every deal that still has no time, or one before the first day, gets one.
--            C3. The needs-attention list, rules only, no model:
--              health_at_risk     468's at_risk rules (same numbers)
--              close_date_passed  expected_close_date before today
--              no_reply           we wrote, and nobody answered for the pipeline's early_days (471, default 14)
--              no_activity        no activity for the pipeline's later_days (471, default 28)
--              no_main_person     no main person
--              goal_empty         no goal on the deal and no play to take it from; only where Sellton writes (engage,
--                                 nurture)
--              Not for monitor, archived pipelines, snoozed deals, or a deal the person set aside for a week
--              (crm_attention_dismissals, per person).
--              crm_pipeline_attention(org, pipeline, user, owner, reason, after, limit): a page, quietest deal first, by
--              keyset through idx_deals_open_quiet, with the facts. crm_attention_counts(org, user, owner): per pipeline,
--              counted to 1000. dismiss_crm_attention(org, deal, user, only_own, undo). p_owner_user_id = only that
--              owner's deals (a member who sees only their own).
-- Projects:  selltonai-database/supabase (owner); selltonai (Settings, Pipelines; the pipeline page; the dashboard
--            card); selltonai-modal (a draft on request and account care read the mode).
-- Contract:  Additive. Three columns, two tables, one view, two triggers on pipelines, one index, functions; 466's two
--            functions gain one condition; pipelines.followups_enabled loses its default. One behaviour
--            changes: turning follow-ups on for a pipeline spreads its deals (before: every quiet deal was due at once).
-- Depends:   415 (deals.goal), 355 (deals.snoozed_until), 459, 460, 461, 464, 466, 468, 471. Applied after 512.
-- Rollback:  rollback/513_crm-pipeline-modes-attention.rollback.sql
-- ============================================================

SET LOCAL lock_timeout = '10s';

-- C2. The mode ------------------------------------------------------------------------------------------------------------
ALTER TABLE public.pipelines
  ADD COLUMN IF NOT EXISTS mode TEXT,
  ADD COLUMN IF NOT EXISTS mode_set_at TIMESTAMPTZ,
  ADD COLUMN IF NOT EXISTS mode_set_by_user_id TEXT REFERENCES public."user"(id) ON DELETE SET NULL;

UPDATE public.pipelines p
SET mode = CASE
      WHEN p.followups_enabled THEN 'nurture'
      WHEN p.source IN ('import', 'crm_sync') THEN 'monitor'
      ELSE 'engage'
    END
WHERE p.mode IS NULL;

ALTER TABLE public.pipelines ALTER COLUMN mode SET NOT NULL;
-- "Nothing said" reads as NULL in the trigger below, which always fills it.
ALTER TABLE public.pipelines ALTER COLUMN followups_enabled DROP DEFAULT;
ALTER TABLE public.pipelines DROP CONSTRAINT IF EXISTS pipelines_mode_check;
ALTER TABLE public.pipelines
  ADD CONSTRAINT pipelines_mode_check CHECK (mode IN ('monitor', 'suggest', 'engage', 'nurture'));
ALTER TABLE public.pipelines DROP CONSTRAINT IF EXISTS pipelines_mode_followups_check;
ALTER TABLE public.pipelines
  ADD CONSTRAINT pipelines_mode_followups_check CHECK (followups_enabled = (mode = 'nurture'));

COMMENT ON COLUMN public.pipelines.mode IS
  '513 (F2): monitor, suggest, engage or nurture; followups_enabled is exactly mode = nurture (trigger trg_crm_pipeline_mode).';

CREATE OR REPLACE FUNCTION public.crm_pipeline_mode_sync()
RETURNS TRIGGER
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = public, pg_temp
AS $$
DECLARE
  v_imported BOOLEAN := NEW.source IN ('import', 'crm_sync');
  v_mode_told BOOLEAN;
  v_switch_told BOOLEAN;
BEGIN
  IF TG_OP = 'INSERT' THEN
    v_mode_told := NEW.mode IS NOT NULL;
    v_switch_told := NEW.followups_enabled IS NOT NULL;
  ELSE
    v_mode_told := NEW.mode IS DISTINCT FROM OLD.mode;
    v_switch_told := NEW.followups_enabled IS DISTINCT FROM OLD.followups_enabled AND NEW.followups_enabled IS NOT NULL;
  END IF;

  IF v_mode_told AND v_switch_told AND NEW.followups_enabled <> (NEW.mode = 'nurture') THEN
    RAISE EXCEPTION 'The mode and the follow-up switch contradict each other'
      USING ERRCODE = '23514', DETAIL = 'mode_followups_conflict',
            HINT = JSONB_BUILD_OBJECT('mode', NEW.mode, 'followups_enabled', NEW.followups_enabled)::TEXT;
  END IF;

  IF NOT v_mode_told AND (TG_OP = 'INSERT' OR v_switch_told) THEN
    NEW.mode := CASE
      WHEN v_switch_told AND NEW.followups_enabled THEN 'nurture'
      WHEN v_imported THEN 'monitor'
      WHEN v_switch_told THEN 'engage'
      ELSE 'nurture'
    END;
  END IF;
  NEW.followups_enabled := (NEW.mode = 'nurture');
  RETURN NEW;
END;
$$;

DROP TRIGGER IF EXISTS trg_crm_pipeline_mode ON public.pipelines;
CREATE TRIGGER trg_crm_pipeline_mode
  BEFORE INSERT OR UPDATE ON public.pipelines
  FOR EACH ROW
  EXECUTE FUNCTION public.crm_pipeline_mode_sync();

-- Follow-ups went on: the deals that are already overdue start spread out, never all on the first day. The switch leaves one
-- row; the deals are done in batches; until they are, the pipeline is due for nothing.
CREATE TABLE IF NOT EXISTS public.crm_followup_starts (
  pipeline_id UUID PRIMARY KEY REFERENCES public.pipelines(id) ON DELETE CASCADE,
  organization_id TEXT NOT NULL REFERENCES public.organization(id) ON DELETE CASCADE,
  started_at TIMESTAMPTZ NOT NULL DEFAULT NOW(),
  anchor_at TIMESTAMPTZ,
  first_at TIMESTAMPTZ,
  per_day BIGINT,
  cursor_activity_at TIMESTAMPTZ,
  cursor_deal_id UUID,
  done BIGINT NOT NULL DEFAULT 0,
  tried_at TIMESTAMPTZ,
  finished_at TIMESTAMPTZ
);
CREATE INDEX IF NOT EXISTS idx_crm_followup_starts_open ON public.crm_followup_starts ((COALESCE(tried_at, started_at)), pipeline_id)
  WHERE finished_at IS NULL;
CREATE INDEX IF NOT EXISTS idx_crm_followup_starts_org ON public.crm_followup_starts (organization_id);
ALTER TABLE public.crm_followup_starts ENABLE ROW LEVEL SECURITY;
REVOKE ALL ON public.crm_followup_starts FROM anon, authenticated;
GRANT ALL ON public.crm_followup_starts TO service_role;
COMMENT ON TABLE public.crm_followup_starts IS
  '513 (F2): a pipeline whose follow-ups went on; unfinished = its deals are being spread by crm_run_followup_starts and none is due.';

CREATE OR REPLACE FUNCTION public.crm_pipeline_followups_start()
RETURNS TRIGGER
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = public, pg_temp
AS $$
BEGIN
  DELETE FROM public.crm_followup_starts s WHERE s.pipeline_id = NEW.id;
  IF NEW.followups_enabled THEN
    INSERT INTO public.crm_followup_starts (pipeline_id, organization_id, started_at)
    VALUES (NEW.id, NEW.organization_id, NOW());
  END IF;
  RETURN NULL;
END;
$$;

DROP TRIGGER IF EXISTS trg_crm_pipeline_followups_start ON public.pipelines;
CREATE TRIGGER trg_crm_pipeline_followups_start
  AFTER UPDATE ON public.pipelines
  FOR EACH ROW
  WHEN (NEW.followups_enabled IS DISTINCT FROM OLD.followups_enabled)
  EXECUTE FUNCTION public.crm_pipeline_followups_start();

-- One batch of the oldest unfinished start. The order is the quietest deal first; the deals are locked by id and a deal that
-- is locked elsewhere is never waited for: what is free is written, the cursor stays, and the same page is done again (the
-- same deal gets the same day, and a later time is never made earlier). Spans workspaces: the dispatcher only.
CREATE OR REPLACE FUNCTION public.crm_run_followup_starts(
  p_limit INTEGER DEFAULT 1000,
  p_now TIMESTAMPTZ DEFAULT NOW()
)
RETURNS JSONB
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = public, pg_temp
SET jit = off
AS $$
DECLARE
  v_keep TEXT := current_setting('app.crm_keep_updated_at', TRUE);
  v_start public.crm_followup_starts;
  v_total BIGINT;
  v_last BOOLEAN := FALSE;
  v_ids UUID[];
  v_ats TIMESTAMPTZ[];
  v_locked UUID[];
  v_looked INTEGER;
  v_written INTEGER := 0;
  v_skipped INTEGER := 0;
  v_finished BOOLEAN := FALSE;
BEGIN
  IF p_limit IS NULL OR p_limit < 1 OR p_limit > 2000 OR p_now IS NULL THEN
    RAISE EXCEPTION 'A limit of 1 to 2000 and p_now are required' USING ERRCODE = '22023', DETAIL = 'input_invalid';
  END IF;

  SELECT * INTO v_start
  FROM public.crm_followup_starts s
  WHERE s.finished_at IS NULL
  -- the one that waited longest, so a page with a busy deal never holds up the other pipelines
  ORDER BY COALESCE(s.tried_at, s.started_at), s.pipeline_id
  LIMIT 1
  FOR NO KEY UPDATE SKIP LOCKED;
  IF NOT FOUND THEN
    RETURN JSONB_BUILD_OBJECT('pipeline_id', NULL, 'looked_at', 0, 'written', 0, 'skipped_locked', 0, 'finished', FALSE, 'waiting', 0);
  END IF;

  -- A batch that fails takes back its own writes only: the start is marked tried, goes behind the others, and is tried again.
  BEGIN
    -- The days count from the batch that takes the first deal. A start that is still not finished a day later (nobody ran it,
    -- or a deal stayed locked) begins again from now, else its first days would be past when it is finished and due at once.
    IF v_start.anchor_at IS NULL OR v_start.anchor_at < p_now - INTERVAL '1 day' THEN
      v_start.anchor_at := GREATEST(v_start.started_at, p_now);
      v_start.done := 0;
      v_start.cursor_activity_at := NULL;
      v_start.cursor_deal_id := NULL;
      SELECT COUNT(*) INTO v_total
      FROM public.deals d
      WHERE d.organization_id = v_start.organization_id AND d.pipeline_id = v_start.pipeline_id
        AND d.closed_at IS NULL AND d.nurture_enabled;
      v_start.per_day := GREATEST(20, CEIL(v_total / 60.0)::BIGINT);
      v_start.first_at := v_start.anchor_at + MAKE_INTERVAL(days => COALESCE(
        (SELECT pr.early_days FROM public.pipeline_nurture_prefs pr WHERE pr.pipeline_id = v_start.pipeline_id), 14));
    END IF;

    SELECT COALESCE(ARRAY_AGG(q.id ORDER BY q.last_activity_at, q.id), '{}'),
           COALESCE(ARRAY_AGG(q.last_activity_at ORDER BY q.last_activity_at, q.id), '{}')
    INTO v_ids, v_ats
    FROM (
      SELECT d.id, d.last_activity_at
      FROM public.deals d
      WHERE d.organization_id = v_start.organization_id
        AND d.pipeline_id = v_start.pipeline_id
        AND d.closed_at IS NULL
        AND d.nurture_enabled
        AND (v_start.cursor_deal_id IS NULL
             OR (d.last_activity_at, d.id) > (v_start.cursor_activity_at, v_start.cursor_deal_id))
      ORDER BY d.last_activity_at, d.id
      LIMIT p_limit
    ) q;

    -- The order is through: what the cursor went past (switched on, or active again, since) and has no time, or one before the
    -- first day, comes last. Only when there is none the start is finished.
    IF CARDINALITY(v_ids) = 0 THEN
      v_last := TRUE;
      SELECT COALESCE(ARRAY_AGG(q.id ORDER BY q.last_activity_at, q.id), '{}') INTO v_ids
      FROM (
        SELECT d.id, d.last_activity_at
        FROM public.deals d
        WHERE d.organization_id = v_start.organization_id
          AND d.pipeline_id = v_start.pipeline_id
          AND d.closed_at IS NULL
          AND d.nurture_enabled
          AND (d.next_nurture_at IS NULL OR d.next_nurture_at < v_start.first_at)
        ORDER BY d.last_activity_at, d.id
        LIMIT p_limit
      ) q;
    END IF;
    v_looked := CARDINALITY(v_ids);

    IF v_looked > 0 THEN
      -- A row that only points at a deal (a foreign key's lock) is no reason to skip it.
      SELECT COALESCE(ARRAY_AGG(l.id), '{}') INTO v_locked
      FROM (
        SELECT d.id FROM public.deals d WHERE d.id = ANY (v_ids) ORDER BY d.id FOR NO KEY UPDATE SKIP LOCKED
      ) l;
      v_skipped := v_looked - CARDINALITY(v_locked);

      PERFORM set_config('app.crm_keep_updated_at', 'on', TRUE);
      UPDATE public.deals d
      SET next_nurture_at = w.at
      FROM (
        SELECT x.id, v_start.first_at + MAKE_INTERVAL(days => ((v_start.done + x.n - 1) / v_start.per_day)::INTEGER) AS at
        FROM UNNEST(v_ids) WITH ORDINALITY AS x(id, n)
      ) w
      WHERE d.id = w.id
        AND d.id = ANY (v_locked)
        AND d.pipeline_id = v_start.pipeline_id
        AND d.closed_at IS NULL
        AND d.nurture_enabled
        AND (d.next_nurture_at IS NULL OR d.next_nurture_at < w.at);
      GET DIAGNOSTICS v_written = ROW_COUNT;
      PERFORM set_config('app.crm_keep_updated_at', COALESCE(v_keep, ''), TRUE);
    END IF;

    IF v_skipped = 0 THEN
      v_start.done := v_start.done + v_looked;
      v_finished := v_last AND v_looked = 0;
      IF v_looked > 0 AND NOT v_last THEN
        v_start.cursor_activity_at := v_ats[v_looked];
        v_start.cursor_deal_id := v_ids[v_looked];
      END IF;
    END IF;

    UPDATE public.crm_followup_starts s
    SET anchor_at = v_start.anchor_at,
        first_at = v_start.first_at,
        per_day = v_start.per_day,
        done = v_start.done,
        cursor_activity_at = v_start.cursor_activity_at,
        cursor_deal_id = v_start.cursor_deal_id,
        finished_at = CASE WHEN v_finished THEN p_now END,
        tried_at = CLOCK_TIMESTAMP()
    WHERE s.pipeline_id = v_start.pipeline_id;
  EXCEPTION WHEN OTHERS THEN
    RAISE WARNING 'crm_run_followup_starts(%): % %', v_start.pipeline_id, SQLSTATE, SQLERRM;
    UPDATE public.crm_followup_starts s SET tried_at = CLOCK_TIMESTAMP() WHERE s.pipeline_id = v_start.pipeline_id;
    RETURN JSONB_BUILD_OBJECT(
      'pipeline_id', v_start.pipeline_id, 'looked_at', 0, 'written', 0, 'skipped_locked', 0, 'finished', FALSE, 'failed', TRUE,
      'waiting', (SELECT COUNT(*) FROM public.crm_followup_starts s WHERE s.finished_at IS NULL));
  END;

  RETURN JSONB_BUILD_OBJECT(
    'pipeline_id', v_start.pipeline_id, 'looked_at', v_looked, 'written', v_written, 'skipped_locked', v_skipped,
    'finished', v_finished, 'failed', FALSE,
    'waiting', (SELECT COUNT(*) FROM public.crm_followup_starts s WHERE s.finished_at IS NULL));
END;
$$;

COMMENT ON FUNCTION public.crm_run_followup_starts(INTEGER, TIMESTAMPTZ) IS
  '513 (F2): one batch of the first follow-up days of a pipeline whose follow-ups went on; spans workspaces (the dispatcher only).';

-- 466's two functions: the same bodies plus what is marked "513" (the condition; the due read also runs up to five batches,
-- so it is VOLATILE now; a batch that fails is logged and never stops the read).
CREATE OR REPLACE FUNCTION public.crm_due_nurture_workspaces(
  p_now TIMESTAMPTZ DEFAULT NOW(),
  p_limit INTEGER DEFAULT 500
)
RETURNS TABLE (organization_id TEXT, due_count BIGINT, oldest_due_at TIMESTAMPTZ)
LANGUAGE plpgsql
VOLATILE
SECURITY DEFINER
SET search_path = public, pg_temp
AS $$
DECLARE
  v_start JSONB;   -- 513
BEGIN
  IF p_now IS NULL OR p_limit IS NULL OR p_limit < 1 OR p_limit > 5000 THEN
    RAISE EXCEPTION 'p_now and a limit of 1 to 5000 are required' USING ERRCODE = '22023', DETAIL = 'input_invalid';
  END IF;

  -- 513: the starts' batches, one at a time for the pipeline that waited longest
  BEGIN
    FOR i IN 1..5 LOOP
      v_start := public.crm_run_followup_starts(1000);
      EXIT WHEN v_start->>'pipeline_id' IS NULL OR (v_start->>'waiting')::INTEGER = 0;
    END LOOP;
  EXCEPTION WHEN OTHERS THEN
    RAISE WARNING 'crm_due_nurture_workspaces: follow-up starts: % %', SQLSTATE, SQLERRM;
  END;

  RETURN QUERY
  SELECT d.organization_id, COUNT(*), MIN(d.next_nurture_at)
  FROM public.deals d
  JOIN public.pipelines p ON p.id = d.pipeline_id
  WHERE d.next_nurture_at <= p_now
    AND d.closed_at IS NULL
    AND d.nurture_enabled
    AND (d.snoozed_until IS NULL OR d.snoozed_until <= p_now)
    AND p.followups_enabled
    -- 513: its deals are still being spread
    AND NOT EXISTS (SELECT 1 FROM public.crm_followup_starts s WHERE s.pipeline_id = p.id AND s.finished_at IS NULL)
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
      -- 513: its deals are still being spread
      AND NOT EXISTS (SELECT 1 FROM public.crm_followup_starts s WHERE s.pipeline_id = p.id AND s.finished_at IS NULL)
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

CREATE OR REPLACE FUNCTION public.set_crm_pipeline_mode(
  p_organization_id TEXT,
  p_pipeline_id UUID,
  p_actor_user_id TEXT,
  p_mode TEXT
)
RETURNS public.pipelines
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = public, pg_temp
AS $$
DECLARE
  v_actor TEXT := NULLIF(BTRIM(COALESCE(p_actor_user_id, '')), '');
  v_pipeline public.pipelines;
BEGIN
  IF p_mode IS NULL OR p_mode NOT IN ('monitor', 'suggest', 'engage', 'nurture') THEN
    RAISE EXCEPTION 'Unknown pipeline mode' USING ERRCODE = '22023', DETAIL = 'mode_invalid';
  END IF;

  -- A mode is a person's choice: an admin of the workspace (the app checks the role), never automation.
  IF v_actor IS NULL OR NOT EXISTS (
    SELECT 1 FROM public.user_organizations uo
    WHERE uo.organization_id = p_organization_id AND uo.user_id = v_actor
  ) THEN
    RAISE EXCEPTION 'Only a person of the workspace sets the mode' USING ERRCODE = '23514', DETAIL = 'person_required';
  END IF;

  SELECT * INTO v_pipeline
  FROM public.pipelines p
  WHERE p.id = p_pipeline_id AND p.organization_id = p_organization_id
  FOR NO KEY UPDATE;
  IF NOT FOUND THEN
    RAISE EXCEPTION 'Pipeline not found' USING ERRCODE = 'P0002', DETAIL = 'pipeline_not_found';
  END IF;
  IF v_pipeline.state = 'archived' THEN
    RAISE EXCEPTION 'An archived pipeline is read only'
      USING ERRCODE = '23514', DETAIL = 'pipeline_archived', HINT = JSONB_BUILD_OBJECT('pipeline_id', p_pipeline_id)::TEXT;
  END IF;

  UPDATE public.pipelines p
  SET mode = p_mode,
      mode_set_at = NOW(),
      mode_set_by_user_id = v_actor,
      updated_at = CASE WHEN p.mode IS DISTINCT FROM p_mode THEN NOW() ELSE p.updated_at END
  WHERE p.id = p_pipeline_id
  RETURNING * INTO v_pipeline;
  RETURN v_pipeline;
END;
$$;

-- C3. Needs attention -----------------------------------------------------------------------------------------------------
CREATE INDEX IF NOT EXISTS idx_deals_open_quiet
  ON public.deals (organization_id, pipeline_id, last_activity_at, id)
  WHERE closed_at IS NULL;

CREATE TABLE IF NOT EXISTS public.crm_attention_dismissals (
  organization_id TEXT NOT NULL REFERENCES public.organization(id) ON DELETE CASCADE,
  user_id TEXT NOT NULL REFERENCES public."user"(id) ON DELETE CASCADE,
  deal_id UUID NOT NULL REFERENCES public.deals(id) ON DELETE CASCADE,
  dismissed_until TIMESTAMPTZ NOT NULL,
  created_at TIMESTAMPTZ NOT NULL DEFAULT NOW(),
  PRIMARY KEY (user_id, deal_id)
);
CREATE INDEX IF NOT EXISTS idx_crm_attention_dismissals_deal ON public.crm_attention_dismissals (deal_id);
CREATE INDEX IF NOT EXISTS idx_crm_attention_dismissals_org ON public.crm_attention_dismissals (organization_id);
ALTER TABLE public.crm_attention_dismissals ENABLE ROW LEVEL SECURITY;
REVOKE ALL ON public.crm_attention_dismissals FROM anon, authenticated;
GRANT ALL ON public.crm_attention_dismissals TO service_role;
COMMENT ON TABLE public.crm_attention_dismissals IS
  '513 (F3): a person set a deal aside on the needs-attention list until this time (a week). Only that person''s list.';

-- The rules, once. Read only through the functions below.
CREATE OR REPLACE VIEW public.crm_attention_deals
WITH (security_invoker = true)
AS
SELECT d.id AS deal_id,
       d.organization_id,
       d.pipeline_id,
       d.owner_user_id,
       d.last_activity_at,
       COALESCE(pr.early_days, 14) AS no_reply_days,
       COALESCE(pr.later_days, 28) AS no_activity_days,
       r.reasons
FROM public.deals d
JOIN public.pipelines p
  ON p.id = d.pipeline_id AND p.state <> 'archived' AND p.mode <> 'monitor'
LEFT JOIN public.pipeline_nurture_prefs pr ON pr.pipeline_id = d.pipeline_id
LEFT JOIN public.pipeline_stage_stats s
  ON s.pipeline_stage_id = d.pipeline_stage_id AND s.organization_id = d.organization_id
CROSS JOIN LATERAL (
  SELECT ARRAY_REMOVE(ARRAY[
    CASE WHEN (COALESCE(s.sample_size, 0) >= 5
               AND ROUND((EXTRACT(EPOCH FROM (NOW() - d.stage_updated_at)) / 86400.0)::NUMERIC, 1) > 2 * s.median_days)
           OR ROUND((EXTRACT(EPOCH FROM (NOW() - COALESCE(d.last_inbound_at, d.created_at))) / 86400.0)::NUMERIC, 1) > 30
           OR LOWER(NULLIF(BTRIM(d.last_reply_sentiment), '')) = 'negative'
         THEN 'health_at_risk' END,
    CASE WHEN d.expected_close_date < CURRENT_DATE THEN 'close_date_passed' END,
    CASE WHEN d.last_outbound_at < NOW() - MAKE_INTERVAL(days => COALESCE(pr.early_days, 14))
           AND (d.last_inbound_at IS NULL OR d.last_inbound_at < d.last_outbound_at)
         THEN 'no_reply' END,
    CASE WHEN d.last_activity_at < NOW() - MAKE_INTERVAL(days => COALESCE(pr.later_days, 28)) THEN 'no_activity' END,
    CASE WHEN d.primary_contact_id IS NULL THEN 'no_main_person' END,
    CASE WHEN p.mode IN ('engage', 'nurture') AND NULLIF(BTRIM(d.goal), '') IS NULL AND d.source_campaign_id IS NULL
         THEN 'goal_empty' END
  ], NULL) AS reasons
) r
WHERE d.closed_at IS NULL
  AND (d.snoozed_until IS NULL OR d.snoozed_until <= NOW());
REVOKE ALL ON public.crm_attention_deals FROM PUBLIC, anon, authenticated;
GRANT SELECT ON public.crm_attention_deals TO service_role;
COMMENT ON VIEW public.crm_attention_deals IS
  '513 (F3): every open deal of a pipeline in suggest, engage or nurture with the attention rules that fire (an empty list when none).';

CREATE OR REPLACE FUNCTION public.crm_pipeline_attention(
  p_organization_id TEXT,
  p_pipeline_id UUID,
  p_user_id TEXT,
  p_owner_user_id TEXT DEFAULT NULL,
  p_reason TEXT DEFAULT NULL,
  p_after_activity TIMESTAMPTZ DEFAULT NULL,
  p_after_id UUID DEFAULT NULL,
  p_limit INTEGER DEFAULT 25
)
RETURNS TABLE (
  deal_id UUID,
  name TEXT,
  company_id UUID,
  company_name TEXT,
  owner_user_id TEXT,
  stage TEXT,
  pipeline_stage_id UUID,
  amount NUMERIC,
  currency TEXT,
  last_activity_at TIMESTAMPTZ,
  reasons TEXT[],
  facts JSONB
)
LANGUAGE plpgsql
STABLE
SECURITY DEFINER
SET search_path = public, pg_temp
SET jit = off
AS $$
#variable_conflict use_column
DECLARE
  v_ids UUID[];
BEGIN
  IF NULLIF(BTRIM(COALESCE(p_organization_id, '')), '') IS NULL OR p_pipeline_id IS NULL
     OR NULLIF(BTRIM(COALESCE(p_user_id, '')), '') IS NULL
     OR p_limit IS NULL OR p_limit < 1 OR p_limit > 100
     OR (p_after_activity IS NULL) <> (p_after_id IS NULL)
     OR (p_reason IS NOT NULL AND p_reason NOT IN ('health_at_risk', 'close_date_passed', 'no_reply', 'no_activity',
                                                   'no_main_person', 'goal_empty')) THEN
    RAISE EXCEPTION 'Workspace, pipeline, person and a limit of 1 to 100 are required'
      USING ERRCODE = '22023', DETAIL = 'input_invalid';
  END IF;
  IF NOT EXISTS (SELECT 1 FROM public.pipelines p WHERE p.id = p_pipeline_id AND p.organization_id = p_organization_id) THEN
    RAISE EXCEPTION 'Pipeline not found' USING ERRCODE = 'P0002', DETAIL = 'pipeline_not_found';
  END IF;

  -- The page first, then its facts.
  SELECT COALESCE(ARRAY_AGG(q.deal_id), '{}') INTO v_ids
  FROM (
    SELECT a.deal_id
    FROM public.crm_attention_deals a
    WHERE a.organization_id = p_organization_id
      AND a.pipeline_id = p_pipeline_id
      AND CARDINALITY(a.reasons) > 0
      AND (p_owner_user_id IS NULL OR a.owner_user_id = p_owner_user_id)
      AND (p_reason IS NULL OR p_reason = ANY (a.reasons))
      AND (p_after_id IS NULL OR (a.last_activity_at, a.deal_id) > (p_after_activity, p_after_id))
      AND NOT EXISTS (
        SELECT 1 FROM public.crm_attention_dismissals x
        WHERE x.user_id = p_user_id AND x.deal_id = a.deal_id AND x.dismissed_until > NOW()
      )
    ORDER BY a.last_activity_at, a.deal_id
    LIMIT p_limit
  ) q;

  RETURN QUERY
  SELECT d.id, d.name::TEXT, d.company_id, c.name::TEXT, d.owner_user_id, d.stage::TEXT, d.pipeline_stage_id,
         d.amount::NUMERIC, d.currency::TEXT, d.last_activity_at, a.reasons,
         JSONB_BUILD_OBJECT(
           'days_since_activity', FLOOR(EXTRACT(EPOCH FROM (NOW() - d.last_activity_at)) / 86400),
           'no_activity_days', a.no_activity_days,
           'days_since_we_wrote', FLOOR(EXTRACT(EPOCH FROM (NOW() - d.last_outbound_at)) / 86400),
           'no_reply_days', a.no_reply_days,
           'expected_close_date', d.expected_close_date,
           'days_past_close', CASE WHEN d.expected_close_date < CURRENT_DATE THEN CURRENT_DATE - d.expected_close_date END,
           'health', h.facts
         )
  FROM public.deals d
  JOIN public.crm_attention_deals a ON a.deal_id = d.id
  LEFT JOIN public.companies c ON c.id = d.company_id AND c.organization_id = d.organization_id
  LEFT JOIN public.crm_deal_health(p_organization_id, v_ids) h ON h.deal_id = d.id
  WHERE d.id = ANY (v_ids) AND d.organization_id = p_organization_id
  ORDER BY d.last_activity_at, d.id;
END;
$$;

CREATE OR REPLACE FUNCTION public.crm_attention_counts(
  p_organization_id TEXT,
  p_user_id TEXT,
  p_owner_user_id TEXT DEFAULT NULL,
  p_pipeline_id UUID DEFAULT NULL
)
RETURNS TABLE (pipeline_id UUID, mode TEXT, deal_count INTEGER, more BOOLEAN)
LANGUAGE plpgsql
STABLE
SECURITY DEFINER
SET search_path = public, pg_temp
SET jit = off
AS $$
#variable_conflict use_column
BEGIN
  IF NULLIF(BTRIM(COALESCE(p_organization_id, '')), '') IS NULL OR NULLIF(BTRIM(COALESCE(p_user_id, '')), '') IS NULL THEN
    RAISE EXCEPTION 'Workspace and person are required' USING ERRCODE = '22023', DETAIL = 'input_invalid';
  END IF;

  RETURN QUERY
  SELECT p.id, p.mode, LEAST(n.found, 1000)::INTEGER, n.found > 1000
  FROM public.pipelines p
  CROSS JOIN LATERAL (
    SELECT COUNT(*) AS found
    FROM (
      SELECT 1
      FROM public.crm_attention_deals a
      WHERE a.organization_id = p_organization_id
        AND a.pipeline_id = p.id
        AND CARDINALITY(a.reasons) > 0
        AND (p_owner_user_id IS NULL OR a.owner_user_id = p_owner_user_id)
        AND NOT EXISTS (
          SELECT 1 FROM public.crm_attention_dismissals x
          WHERE x.user_id = p_user_id AND x.deal_id = a.deal_id AND x.dismissed_until > NOW()
        )
      LIMIT 1001
    ) capped
  ) n
  WHERE p.organization_id = p_organization_id
    AND p.state <> 'archived'
    AND p.mode <> 'monitor'
    AND (p_pipeline_id IS NULL OR p.id = p_pipeline_id)
  ORDER BY p.is_default DESC, p.sort_order, p.name;
END;
$$;

CREATE OR REPLACE FUNCTION public.dismiss_crm_attention(
  p_organization_id TEXT,
  p_deal_id UUID,
  p_user_id TEXT,
  p_only_own BOOLEAN DEFAULT TRUE,
  p_undo BOOLEAN DEFAULT FALSE
)
RETURNS TIMESTAMPTZ
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = public, pg_temp
AS $$
DECLARE
  v_until TIMESTAMPTZ := NOW() + INTERVAL '7 days';
BEGIN
  IF NOT EXISTS (
    SELECT 1 FROM public.user_organizations uo
    WHERE uo.organization_id = p_organization_id AND uo.user_id = p_user_id
  ) THEN
    RAISE EXCEPTION 'Only a person of the workspace sets a deal aside' USING ERRCODE = '23514', DETAIL = 'person_required';
  END IF;
  IF NOT EXISTS (
    SELECT 1 FROM public.deals d
    WHERE d.id = p_deal_id AND d.organization_id = p_organization_id
      AND (NOT COALESCE(p_only_own, TRUE) OR d.owner_user_id = p_user_id)
  ) THEN
    RAISE EXCEPTION 'Deal not found' USING ERRCODE = 'P0002', DETAIL = 'deal_not_found';
  END IF;

  DELETE FROM public.crm_attention_dismissals x
  WHERE x.user_id = p_user_id
    AND ((x.deal_id = p_deal_id AND p_undo) OR (x.organization_id = p_organization_id AND x.dismissed_until <= NOW()));
  IF p_undo THEN
    RETURN NULL;
  END IF;

  INSERT INTO public.crm_attention_dismissals (organization_id, user_id, deal_id, dismissed_until)
  VALUES (p_organization_id, p_user_id, p_deal_id, v_until)
  ON CONFLICT (user_id, deal_id) DO UPDATE SET dismissed_until = EXCLUDED.dismissed_until;
  RETURN v_until;
END;
$$;

COMMENT ON FUNCTION public.set_crm_pipeline_mode(TEXT, UUID, TEXT, TEXT) IS
  '513 (F2): monitor, suggest, engage or nurture for one pipeline, by a person; follow-ups follow the mode.';
COMMENT ON FUNCTION public.crm_pipeline_attention(TEXT, UUID, TEXT, TEXT, TEXT, TIMESTAMPTZ, UUID, INTEGER) IS
  '513 (F3): a page of a pipeline''s deals that need attention, quietest first, with the rules that fired and the facts.';
COMMENT ON FUNCTION public.crm_attention_counts(TEXT, TEXT, TEXT, UUID) IS
  '513 (F3): how many deals of each pipeline need attention, counted to 1000; no row for a pipeline on monitor.';
COMMENT ON FUNCTION public.dismiss_crm_attention(TEXT, UUID, TEXT, BOOLEAN, BOOLEAN) IS
  '513 (F3): one person sets one deal aside for seven days, or takes that back.';

REVOKE ALL ON FUNCTION public.crm_pipeline_mode_sync() FROM PUBLIC, anon, authenticated;
REVOKE ALL ON FUNCTION public.crm_pipeline_followups_start() FROM PUBLIC, anon, authenticated;
REVOKE ALL ON FUNCTION public.crm_run_followup_starts(INTEGER, TIMESTAMPTZ) FROM PUBLIC, anon, authenticated;
GRANT EXECUTE ON FUNCTION public.crm_run_followup_starts(INTEGER, TIMESTAMPTZ) TO service_role;
REVOKE ALL ON FUNCTION public.set_crm_pipeline_mode(TEXT, UUID, TEXT, TEXT) FROM PUBLIC, anon, authenticated;
REVOKE ALL ON FUNCTION public.crm_pipeline_attention(TEXT, UUID, TEXT, TEXT, TEXT, TIMESTAMPTZ, UUID, INTEGER)
  FROM PUBLIC, anon, authenticated;
REVOKE ALL ON FUNCTION public.crm_attention_counts(TEXT, TEXT, TEXT, UUID) FROM PUBLIC, anon, authenticated;
REVOKE ALL ON FUNCTION public.dismiss_crm_attention(TEXT, UUID, TEXT, BOOLEAN, BOOLEAN) FROM PUBLIC, anon, authenticated;
GRANT EXECUTE ON FUNCTION public.set_crm_pipeline_mode(TEXT, UUID, TEXT, TEXT) TO service_role;
GRANT EXECUTE ON FUNCTION public.crm_pipeline_attention(TEXT, UUID, TEXT, TEXT, TEXT, TIMESTAMPTZ, UUID, INTEGER)
  TO service_role;
GRANT EXECUTE ON FUNCTION public.crm_attention_counts(TEXT, TEXT, TEXT, UUID) TO service_role;
GRANT EXECUTE ON FUNCTION public.dismiss_crm_attention(TEXT, UUID, TEXT, BOOLEAN, BOOLEAN) TO service_role;
