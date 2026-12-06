-- ============================================================
-- Migration: 467_crm-deal-records
-- Date:      2026-12-01
-- Purpose:   CRM build DB-10, part 1 (core plan 5.5 "Deal record at close", C31; A to Z plan 9.5 and 10.4 DB-10;
--            contract docs/CONTRACT_CRM.md 6.3).
--              1. deal_records: one row per closed deal (Won or Lost), the facts at the close: outcome, reason,
--                 competitor, value, lines, cycle days, stage path, people and roles, source, the last 3 replies'
--                 classes, the owner's notes, the files. The 3-sentence summary is filled later by Modal's
--                 deal_record_summary job (M-10) from these facts only.
--              2. write_crm_deal_record(p_organization_id, p_deal_id): builds the facts in SQL and writes the row
--                 (a second write overwrites it and clears the summary).
--              3. Triggers on deals: a close (insert closed, or closed_at set) and an edit of a close fact of a
--                 closed deal write the record; a reopen deletes it, so reports never count an open deal as closed.
--                 Each write of a deal Sellton closed queues one deal_record_summary job (480's crm_jobs, dedupe
--                 key per deal); an imported or synced deal gets its record without a summary job.
--            Kept after a pipeline archive (the deal stays; contract 13 item 9). Read by the company history, the
--            lessons (DB-11, M-11), the reports (DB-11) and the stage medians (468).
-- Projects:  selltonai-database/supabase (owner); selltonai-modal (M-10 fills summary, summary_model, summary_at;
--            M-11 reads the records).
-- Contract:  Additive. One table, three functions, two triggers on deals. No change to an existing column or
--            function; the trigger only writes deal_records and crm_jobs.
-- Depends:   349 (deals, deal_activities, stage_updated_at), 367 (contact_notes on deals), 456 (close columns),
--            459 (deal_lines, deal_people, pipelines), 460 (source_kind), 480 (crm_jobs), 486 (deal_files).
-- Rollback:  rollback/467_crm-deal-records.rollback.sql
-- ============================================================

SET LOCAL lock_timeout = '10s';

CREATE TABLE IF NOT EXISTS public.deal_records (
  deal_id UUID PRIMARY KEY REFERENCES public.deals(id) ON DELETE CASCADE,
  organization_id TEXT NOT NULL REFERENCES public.organization(id) ON DELETE CASCADE,
  pipeline_id UUID REFERENCES public.pipelines(id) ON DELETE SET NULL,
  company_id UUID,
  outcome TEXT NOT NULL,
  closed_at TIMESTAMPTZ NOT NULL,
  closed_by TEXT,
  close_reason_code TEXT,
  close_reason_text TEXT,
  competitor TEXT,
  amount NUMERIC,
  currency TEXT,
  lines JSONB NOT NULL DEFAULT '[]'::JSONB,
  cycle_days INTEGER NOT NULL DEFAULT 0,
  stage_path JSONB NOT NULL DEFAULT '[]'::JSONB,
  people JSONB NOT NULL DEFAULT '[]'::JSONB,
  source_kind TEXT,
  source_campaign_id UUID,
  last_replies JSONB NOT NULL DEFAULT '[]'::JSONB,
  owner_user_id TEXT,
  notes JSONB NOT NULL DEFAULT '[]'::JSONB,
  files JSONB NOT NULL DEFAULT '[]'::JSONB,
  summary TEXT,
  summary_model TEXT,
  summary_at TIMESTAMPTZ,
  created_at TIMESTAMPTZ NOT NULL DEFAULT NOW(),
  CONSTRAINT deal_records_outcome_check CHECK (outcome IN ('won', 'lost')),
  CONSTRAINT deal_records_cycle_days_check CHECK (cycle_days >= 0),
  CONSTRAINT deal_records_summary_check CHECK (summary IS NULL OR LENGTH(summary) <= 1200),
  CONSTRAINT deal_records_last_replies_check CHECK (JSONB_TYPEOF(last_replies) = 'array' AND JSONB_ARRAY_LENGTH(last_replies) <= 3)
);
CREATE INDEX IF NOT EXISTS idx_deal_records_org_pipeline_closed
  ON public.deal_records (organization_id, pipeline_id, closed_at DESC);

ALTER TABLE public.deal_records ENABLE ROW LEVEL SECURITY;
REVOKE ALL ON public.deal_records FROM anon, authenticated;
GRANT ALL ON public.deal_records TO service_role;

COMMENT ON TABLE public.deal_records IS
  '467 (CRM DB-10, C31): the facts of a closed deal, written at the close; summary filled by the deal_record_summary job.';

-- ------------------------------------------------------------
-- The stage path of a deal: its stages in order from deal_activities (deal_created stage, then each stage_change
-- to), with the days spent in each; Won and Lost are left out (the outcome says them). With no deal_created row the
-- path starts with the first stage_change's from, at the deal's created_at. Stage ids are the deal's pipeline's
-- stage of that meaning.
-- ------------------------------------------------------------
CREATE OR REPLACE FUNCTION public.crm_deal_stage_path(p_deal_id UUID)
RETURNS JSONB
LANGUAGE sql
STABLE
SECURITY DEFINER
SET search_path = public, pg_temp
AS $$
  WITH d AS (
    SELECT deal.id, deal.pipeline_id, deal.created_at, deal.closed_at FROM public.deals deal WHERE deal.id = p_deal_id
  ),
  events AS (
    SELECT a.metadata->>'stage' AS stage, a.created_at AS at, 0 AS rank_in_time, a.id::TEXT AS tie
    FROM public.deal_activities a
    WHERE a.deal_id = p_deal_id AND a.activity_type = 'deal_created'
    UNION ALL
    SELECT a.metadata->>'to', a.created_at, 1, a.id::TEXT
    FROM public.deal_activities a
    WHERE a.deal_id = p_deal_id AND a.activity_type = 'stage_change'
    UNION ALL
    -- No deal_created row: the first stage_change's from, at the deal's start.
    SELECT first_change.metadata->>'from', d.created_at, -1, ''
    FROM d
    CROSS JOIN LATERAL (
      SELECT a.metadata FROM public.deal_activities a
      WHERE a.deal_id = p_deal_id AND a.activity_type = 'stage_change'
      ORDER BY a.created_at, a.id LIMIT 1
    ) first_change
    WHERE NOT EXISTS (
      SELECT 1 FROM public.deal_activities a WHERE a.deal_id = p_deal_id AND a.activity_type = 'deal_created'
    )
  ),
  timed AS (
    SELECT e.stage, e.at,
           LEAD(e.at) OVER (ORDER BY e.at, e.rank_in_time, e.tie) AS next_at,
           ROW_NUMBER() OVER (ORDER BY e.at, e.rank_in_time, e.tie) AS n
    FROM events e
    WHERE e.stage IS NOT NULL
  )
  SELECT COALESCE(JSONB_AGG(
           JSONB_BUILD_OBJECT(
             'meaning', public.crm_stage_meaning(t.stage),
             'stage_id', public.crm_pipeline_stage_for_meaning(d.pipeline_id, public.crm_stage_meaning(t.stage)),
             'entered_at', t.at,
             'days', ROUND((EXTRACT(EPOCH FROM (COALESCE(t.next_at, d.closed_at, NOW()) - t.at)) / 86400.0)::NUMERIC, 1)
           ) ORDER BY t.n), '[]'::JSONB)
  FROM timed t
  CROSS JOIN d
  WHERE public.crm_stage_meaning(t.stage) IS NOT NULL;
$$;

-- ------------------------------------------------------------
-- write_crm_deal_record(p_organization_id, p_deal_id) returns deal_records
-- Refusals: P0002 deal_not_found; 23514 deal_open (not closed as Won or Lost).
-- ------------------------------------------------------------
CREATE OR REPLACE FUNCTION public.write_crm_deal_record(p_organization_id TEXT, p_deal_id UUID)
RETURNS public.deal_records
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = public, pg_temp
AS $$
DECLARE
  d public.deals;
  v_row public.deal_records;
BEGIN
  SELECT * INTO d FROM public.deals deal WHERE deal.id = p_deal_id AND deal.organization_id = p_organization_id;
  IF NOT FOUND THEN
    RAISE EXCEPTION 'Deal not found' USING ERRCODE = 'P0002', DETAIL = 'deal_not_found';
  END IF;
  IF d.closed_at IS NULL OR d.stage NOT IN ('WON', 'LOST') THEN
    RAISE EXCEPTION 'The deal is not closed' USING ERRCODE = '23514', DETAIL = 'deal_open',
      HINT = JSONB_BUILD_OBJECT('deal_id', p_deal_id)::TEXT;
  END IF;

  INSERT INTO public.deal_records AS r (
    deal_id, organization_id, pipeline_id, company_id, outcome, closed_at, closed_by, close_reason_code,
    close_reason_text, competitor, amount, currency, lines, cycle_days, stage_path, people, source_kind,
    source_campaign_id, last_replies, owner_user_id, notes, files, summary, summary_model, summary_at, created_at
  )
  SELECT
    d.id, d.organization_id, d.pipeline_id, d.company_id, LOWER(d.stage), d.closed_at, d.closed_by,
    d.close_reason_code, d.close_reason_text, d.close_competitor, d.amount, d.currency,
    COALESCE((
      SELECT JSONB_AGG(JSONB_BUILD_OBJECT(
               'offer_id', l.offer_id, 'name', l.name, 'quantity', l.quantity, 'unit_price', l.unit_price,
               'discount_percent', l.discount_percent) ORDER BY l.position, l.created_at, l.id)
      FROM public.deal_lines l WHERE l.deal_id = d.id
    ), '[]'::JSONB),
    GREATEST(0, FLOOR(EXTRACT(EPOCH FROM (d.closed_at - d.created_at)) / 86400.0))::INTEGER,
    public.crm_deal_stage_path(d.id),
    COALESCE((
      SELECT JSONB_AGG(JSONB_BUILD_OBJECT('contact_id', p.contact_id, 'name', p.name, 'role', p.role)
                       ORDER BY p.is_main DESC, p.created_at, p.contact_id)
      FROM (
        SELECT dp.contact_id, dp.role, dp.created_at, (dp.contact_id = d.primary_contact_id) AS is_main,
               COALESCE(NULLIF(BTRIM(c.name), ''), NULLIF(BTRIM(CONCAT_WS(' ', c.firstname, c.lastname)), '')) AS name
        FROM public.deal_people dp
        LEFT JOIN public.contacts c ON c.id = dp.contact_id
        WHERE dp.deal_id = d.id
        UNION ALL
        SELECT c.id, 'main', d.created_at, TRUE,
               COALESCE(NULLIF(BTRIM(c.name), ''), NULLIF(BTRIM(CONCAT_WS(' ', c.firstname, c.lastname)), ''))
        FROM public.contacts c
        WHERE c.id = d.primary_contact_id
          AND NOT EXISTS (SELECT 1 FROM public.deal_people dp WHERE dp.deal_id = d.id AND dp.contact_id = c.id)
      ) p
    ), '[]'::JSONB),
    d.source_kind, d.source_campaign_id,
    COALESCE((
      SELECT JSONB_AGG(JSONB_BUILD_OBJECT('class', reply.class, 'sentiment', reply.sentiment, 'at', reply.at)
                       ORDER BY reply.at DESC, reply.id DESC)
      FROM (
        SELECT a.id, a.created_at AS at,
               COALESCE(NULLIF(a.metadata->>'sub_intent', ''), NULLIF(a.metadata->>'classification', '')) AS class,
               NULLIF(a.metadata->>'sentiment', '') AS sentiment
        FROM public.deal_activities a
        WHERE a.deal_id = d.id
          AND a.activity_type IN ('email_in', 'linkedin_in', 'crm_email_in', 'reply_no')
          AND a.created_at <= d.closed_at + INTERVAL '1 day'
        ORDER BY a.created_at DESC, a.id DESC
        LIMIT 3
      ) reply
    ), '[]'::JSONB),
    d.owner_user_id,
    -- The owner's last 3 notes on the deal's people, as the company history (458, C39).
    COALESCE((
      SELECT JSONB_AGG(JSONB_BUILD_OBJECT('created_at', n.created_at, 'content', LEFT(n.content, 300),
                                          'contact_id', n.contact_id, 'is_pinned', n.is_pinned, 'user_id', n.user_id)
                       ORDER BY n.is_pinned DESC, n.created_at DESC, n.id DESC)
      FROM (
        SELECT note.*
        FROM public.contact_notes note
        WHERE note.organization_id = d.organization_id
          AND note.contact_id IN (
            SELECT person.id
            FROM UNNEST(ARRAY[d.primary_contact_id, d.stage_contact_id, d.close_contact_id]) AS person(id)
            WHERE person.id IS NOT NULL
            UNION
            SELECT dp.contact_id FROM public.deal_people dp WHERE dp.deal_id = d.id
            UNION
            SELECT a.contact_id FROM public.deal_activities a WHERE a.deal_id = d.id AND a.contact_id IS NOT NULL
            UNION
            SELECT t.contact_id FROM public.tasks t WHERE t.deal_id = d.id AND t.contact_id IS NOT NULL
          )
          AND note.created_at <= d.closed_at + INTERVAL '1 day'
          AND (d.owner_user_id IS NULL OR note.user_id = d.owner_user_id)
          AND NULLIF(BTRIM(note.content), '') IS NOT NULL
        ORDER BY note.is_pinned DESC, note.created_at DESC, note.id DESC
        LIMIT 3
      ) n
    ), '[]'::JSONB),
    COALESCE((
      SELECT JSONB_AGG(JSONB_BUILD_OBJECT('name', f.file_name, 'kind', f.kind, 'sent_on', f.sent_on)
                       ORDER BY f.created_at, f.id)
      FROM public.deal_files f WHERE f.deal_id = d.id AND f.organization_id = d.organization_id
    ), '[]'::JSONB),
    NULL, NULL, NULL, NOW()
  ON CONFLICT (deal_id) DO UPDATE SET
    pipeline_id = EXCLUDED.pipeline_id,
    company_id = EXCLUDED.company_id,
    outcome = EXCLUDED.outcome,
    closed_at = EXCLUDED.closed_at,
    closed_by = EXCLUDED.closed_by,
    close_reason_code = EXCLUDED.close_reason_code,
    close_reason_text = EXCLUDED.close_reason_text,
    competitor = EXCLUDED.competitor,
    amount = EXCLUDED.amount,
    currency = EXCLUDED.currency,
    lines = EXCLUDED.lines,
    cycle_days = EXCLUDED.cycle_days,
    stage_path = EXCLUDED.stage_path,
    people = EXCLUDED.people,
    source_kind = EXCLUDED.source_kind,
    source_campaign_id = EXCLUDED.source_campaign_id,
    last_replies = EXCLUDED.last_replies,
    owner_user_id = EXCLUDED.owner_user_id,
    notes = EXCLUDED.notes,
    files = EXCLUDED.files,
    summary = NULL,
    summary_model = NULL,
    summary_at = NULL,
    created_at = NOW()
  RETURNING * INTO v_row;

  RETURN v_row;
END;
$$;

-- ------------------------------------------------------------
-- set_crm_deal_record_summary(p_organization_id, p_deal_id, p_summary, p_model): M-10's write of the summary.
-- Refusals: 22023 summary_invalid (blank or over 1200); P0002 record_not_found.
-- ------------------------------------------------------------
CREATE OR REPLACE FUNCTION public.set_crm_deal_record_summary(
  p_organization_id TEXT,
  p_deal_id UUID,
  p_summary TEXT,
  p_model TEXT
)
RETURNS public.deal_records
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = public, pg_temp
AS $$
DECLARE
  v_row public.deal_records;
  v_summary TEXT := NULLIF(BTRIM(COALESCE(p_summary, '')), '');
BEGIN
  IF v_summary IS NULL OR LENGTH(v_summary) > 1200 THEN
    RAISE EXCEPTION 'A summary has 1 to 1200 characters' USING ERRCODE = '22023', DETAIL = 'summary_invalid';
  END IF;
  UPDATE public.deal_records r
  SET summary = v_summary, summary_model = NULLIF(BTRIM(COALESCE(p_model, '')), ''), summary_at = NOW()
  WHERE r.deal_id = p_deal_id AND r.organization_id = p_organization_id
  RETURNING * INTO v_row;
  IF NOT FOUND THEN
    RAISE EXCEPTION 'Deal record not found' USING ERRCODE = 'P0002', DETAIL = 'record_not_found';
  END IF;
  RETURN v_row;
END;
$$;

-- ------------------------------------------------------------
-- Triggers on deals
-- ------------------------------------------------------------
CREATE OR REPLACE FUNCTION public.crm_deal_record_on_close()
RETURNS TRIGGER
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = public, pg_temp
AS $$
BEGIN
  IF NEW.closed_at IS NULL OR NEW.stage NOT IN ('WON', 'LOST') THEN
    DELETE FROM public.deal_records r WHERE r.deal_id = NEW.id;
    RETURN NEW;
  END IF;

  PERFORM public.write_crm_deal_record(NEW.organization_id, NEW.id);

  IF COALESCE(NEW.source_kind, '') NOT IN ('import', 'crm_sync') THEN
    PERFORM public.crm_enqueue_job(
      NEW.organization_id, 'deal_record_summary',
      JSONB_BUILD_OBJECT('deal_id', NEW.id), 'deal_record_summary:' || NEW.id::TEXT, NULL
    );
  END IF;
  RETURN NEW;
END;
$$;

DROP TRIGGER IF EXISTS trg_crm_deal_record_on_insert ON public.deals;
CREATE TRIGGER trg_crm_deal_record_on_insert
  AFTER INSERT ON public.deals
  FOR EACH ROW
  WHEN (NEW.closed_at IS NOT NULL)
  EXECUTE FUNCTION public.crm_deal_record_on_close();

-- A close, a reopen, or an edit of a close fact of a closed deal. (Not "UPDATE OF closed_at": 349's BEFORE trigger
-- sets closed_at from the stage, which a column list does not see.)
DROP TRIGGER IF EXISTS trg_crm_deal_record_on_update ON public.deals;
CREATE TRIGGER trg_crm_deal_record_on_update
  AFTER UPDATE ON public.deals
  FOR EACH ROW
  WHEN (
    OLD.closed_at IS DISTINCT FROM NEW.closed_at
    OR (NEW.closed_at IS NOT NULL AND (
      OLD.stage IS DISTINCT FROM NEW.stage
      OR OLD.close_reason_code IS DISTINCT FROM NEW.close_reason_code
      OR OLD.close_reason_text IS DISTINCT FROM NEW.close_reason_text
      OR OLD.close_competitor IS DISTINCT FROM NEW.close_competitor
      OR OLD.amount IS DISTINCT FROM NEW.amount
      OR OLD.currency IS DISTINCT FROM NEW.currency
      OR OLD.owner_user_id IS DISTINCT FROM NEW.owner_user_id
      OR OLD.pipeline_id IS DISTINCT FROM NEW.pipeline_id
    ))
  )
  EXECUTE FUNCTION public.crm_deal_record_on_close();

-- Every closed deal that exists now gets its record (no summary job: M-10 fills old records in its own pass).
DO $$
DECLARE
  v_deal RECORD;
BEGIN
  FOR v_deal IN
    SELECT d.organization_id, d.id FROM public.deals d
    WHERE d.closed_at IS NOT NULL AND d.stage IN ('WON', 'LOST')
      AND NOT EXISTS (SELECT 1 FROM public.deal_records r WHERE r.deal_id = d.id)
  LOOP
    PERFORM public.write_crm_deal_record(v_deal.organization_id, v_deal.id);
  END LOOP;
END $$;

COMMENT ON FUNCTION public.write_crm_deal_record(TEXT, UUID) IS
  '467 (CRM DB-10, C31): writes the facts of a closed deal to deal_records (overwrites, clears the summary).';
COMMENT ON FUNCTION public.set_crm_deal_record_summary(TEXT, UUID, TEXT, TEXT) IS
  '467 (CRM DB-10): M-10 stores the 3-sentence summary (1 to 1200 characters) and its model.';
COMMENT ON FUNCTION public.crm_deal_stage_path(UUID) IS
  '467 (CRM DB-10): the open stages of a deal in order, with entered_at and days, from deal_activities.';

REVOKE ALL ON FUNCTION public.crm_deal_stage_path(UUID) FROM PUBLIC, anon, authenticated;
REVOKE ALL ON FUNCTION public.write_crm_deal_record(TEXT, UUID) FROM PUBLIC, anon, authenticated;
REVOKE ALL ON FUNCTION public.set_crm_deal_record_summary(TEXT, UUID, TEXT, TEXT) FROM PUBLIC, anon, authenticated;
REVOKE ALL ON FUNCTION public.crm_deal_record_on_close() FROM PUBLIC, anon, authenticated;
GRANT EXECUTE ON FUNCTION public.crm_deal_stage_path(UUID) TO service_role;
GRANT EXECUTE ON FUNCTION public.write_crm_deal_record(TEXT, UUID) TO service_role;
GRANT EXECUTE ON FUNCTION public.set_crm_deal_record_summary(TEXT, UUID, TEXT, TEXT) TO service_role;
GRANT EXECUTE ON FUNCTION public.crm_deal_record_on_close() TO service_role;
