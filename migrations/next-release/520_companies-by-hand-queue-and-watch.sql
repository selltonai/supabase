-- ============================================================
-- Migration: 520_companies-by-hand-queue-and-watch
-- Date:      2026-12-03
-- Purpose:   PLAN_COMPANIES_ADDED_BY_HAND_2026_12_03.md sections 11 and 12 (F2 to F5, confirmed by Borce 2026-12-03).
--            1. companies.signals_watch, false for every company there is: "Watch for signals", set by a person.
--            2. What a Market list upload asked for (crm_lists, crm_import_jobs): research is false unless ticked.
--            3. company_work_queue and its functions: details (AI Ark, blanks only) and research (paid, one run per row,
--               only from a ticked upload). Nothing existing is queued; rows are made by a person's action only.
--            4. signal_scope_companies: 509's text plus one branch (signals_watch).
-- Projects:  selltonai-database/supabase (owner); selltonai-modal (company_work_cron, the list import) and selltonai (its
--            server routes) call the functions.
-- Contract:  Additive. signal_scope_companies keeps its name, arguments and result columns. No stored status is changed.
--            Safe to run twice, and safe to run after its other variant.
-- Depends:   509, 421 (companies.domain), 252 (crm_import_jobs), 237 (crm_lists).
-- Rollback:  rollback/520_companies-by-hand-queue-and-watch.rollback.sql
-- ============================================================

SET LOCAL lock_timeout = '10s';

-- 1. The tick of one company ------------------------------------------------------------------------------------------
ALTER TABLE public.companies ADD COLUMN IF NOT EXISTS signals_watch boolean NOT NULL DEFAULT false;
COMMENT ON COLUMN public.companies.signals_watch IS
  '520 (F4): a person switched on "Watch for signals" for this company. One branch of signal_scope_companies. Off unless a person sets it.';
CREATE INDEX IF NOT EXISTS idx_companies_signals_watch ON public.companies (organization_id) WHERE signals_watch;

-- 2. What a list upload asked for -------------------------------------------------------------------------------------
-- Written by the app's server before the upload (never by the browser's upload call), taken over by the upload's job.
ALTER TABLE public.crm_lists
  ADD COLUMN IF NOT EXISTS upload_asked_at timestamptz,
  ADD COLUMN IF NOT EXISTS upload_asked_by text,
  ADD COLUMN IF NOT EXISTS upload_research boolean NOT NULL DEFAULT false;
ALTER TABLE public.crm_import_jobs
  ADD COLUMN IF NOT EXISTS work_asked_by text,
  ADD COLUMN IF NOT EXISTS work_research boolean NOT NULL DEFAULT false;
COMMENT ON COLUMN public.crm_lists.upload_research IS
  '520 (F3): the next upload into this list was ticked "Research these companies". Paid; false unless ticked. Taken by one job.';
COMMENT ON COLUMN public.crm_import_jobs.work_research IS
  '520 (F3): this upload was ticked "Research these companies". Paid; false unless ticked.';
COMMENT ON COLUMN public.crm_import_jobs.work_asked_by IS
  '520 (F3): the person who uploaded through the Market dialog; empty = nothing is queued for this job.';

-- 3. The queue --------------------------------------------------------------------------------------------------------
CREATE TABLE IF NOT EXISTS public.company_work_queue (
  id              uuid PRIMARY KEY DEFAULT gen_random_uuid(),
  organization_id text NOT NULL REFERENCES public.organization(id) ON DELETE CASCADE,
  company_id      uuid NOT NULL REFERENCES public.companies(id) ON DELETE CASCADE,
  kind            text NOT NULL DEFAULT 'details',
  research_ticked boolean NOT NULL DEFAULT false,
  source          text NOT NULL,
  source_id       uuid,
  requested_by    text NOT NULL CHECK (length(requested_by) BETWEEN 1 AND 200),
  status          text NOT NULL DEFAULT 'waiting',
  attempts        integer NOT NULL DEFAULT 0 CHECK (attempts >= 0),
  next_attempt_at timestamptz NOT NULL DEFAULT now(),
  claimed_at      timestamptz,
  claim_token     uuid,
  lease_until     timestamptz,
  paid_started_at timestamptz,
  blocked_since   timestamptz,
  last_reason     text CHECK (last_reason IS NULL OR length(last_reason) <= 100),
  created_at      timestamptz NOT NULL DEFAULT now(),
  updated_at      timestamptz NOT NULL DEFAULT now(),
  finished_at     timestamptz,
  CONSTRAINT company_work_queue_kind_check CHECK (kind IN ('details', 'research')),
  CONSTRAINT company_work_queue_source_check CHECK (source IN ('added_by_hand', 'list_upload')),
  CONSTRAINT company_work_queue_status_check CHECK (status IN ('waiting', 'running', 'done', 'failed')),
  -- Paid research exists only as the tick of one upload.
  CONSTRAINT company_work_queue_research_check CHECK (
    kind <> 'research' OR (research_ticked AND source = 'list_upload' AND source_id IS NOT NULL))
);
COMMENT ON TABLE public.company_work_queue IS
  '520 (F2): work a person asked for on companies. details = fill empty fields from AI Ark; research = one paid research run, only from a ticked list upload. Worked by the Modal cron company_work_cron. Service role only.';
COMMENT ON COLUMN public.company_work_queue.paid_started_at IS
  'A paid run started for this row. Set once; a row that holds it is never run again (cleared only when the run is certain to have cost nothing).';

-- one open row per company and kind
CREATE UNIQUE INDEX IF NOT EXISTS uq_company_work_queue_open
  ON public.company_work_queue (company_id, kind) WHERE status IN ('waiting', 'running');
-- one row per upload, company and kind, whatever became of it: a repeated upload job never makes a second paid run
CREATE UNIQUE INDEX IF NOT EXISTS uq_company_work_queue_source
  ON public.company_work_queue (source_id, company_id, kind) WHERE source_id IS NOT NULL;
CREATE INDEX IF NOT EXISTS idx_company_work_queue_due
  ON public.company_work_queue (kind, next_attempt_at) WHERE status = 'waiting';
CREATE INDEX IF NOT EXISTS idx_company_work_queue_company ON public.company_work_queue (company_id);  -- a delete of companies
CREATE INDEX IF NOT EXISTS idx_company_work_queue_lease
  ON public.company_work_queue (lease_until) WHERE status = 'running';
CREATE INDEX IF NOT EXISTS idx_company_work_queue_org
  ON public.company_work_queue (organization_id, kind, claimed_at DESC);

ALTER TABLE public.company_work_queue ENABLE ROW LEVEL SECURITY;
REVOKE ALL ON TABLE public.company_work_queue FROM PUBLIC, anon, authenticated;
GRANT ALL ON TABLE public.company_work_queue TO service_role;

-- The wait after the nth attempt that could not be done; NULL = given up (F2).
CREATE OR REPLACE FUNCTION public.company_work_wait(p_attempts integer) RETURNS interval
LANGUAGE sql IMMUTABLE SET search_path = public, pg_temp AS $$
  SELECT CASE p_attempts
    WHEN 1 THEN interval '5 minutes' WHEN 2 THEN interval '15 minutes' WHEN 3 THEN interval '60 minutes'
    WHEN 4 THEN interval '6 hours' WHEN 5 THEN interval '24 hours' END;
$$;

-- Research that is saved and not marked unavailable (the app's hasUsableResearch). An unreadable value counts as
-- research, so nothing is paid for twice.
CREATE OR REPLACE FUNCTION public.company_has_usable_research(p_research jsonb) RETURNS boolean
LANGUAGE sql IMMUTABLE SET search_path = public, pg_temp AS $$
  SELECT COALESCE(CASE jsonb_typeof(p_research)
    WHEN 'object' THEN p_research <> '{}'::jsonb
      AND p_research #>> '{research_metadata,availability,status}' IS DISTINCT FROM 'unavailable'
    WHEN 'string' THEN btrim(p_research #>> '{}') <> ''
    ELSE false END, false);
$$;

-- A lookup a person started could not be asked: look again later. True when a row waits for this company.
CREATE OR REPLACE FUNCTION public.company_work_retry_details(
  p_organization_id text, p_company_id uuid, p_requested_by text
) RETURNS boolean
LANGUAGE plpgsql SECURITY DEFINER SET search_path = public, pg_temp AS $$
BEGIN
  INSERT INTO public.company_work_queue
    (organization_id, company_id, kind, source, requested_by, attempts, next_attempt_at, last_reason)
  SELECT c.organization_id, c.id, 'details', 'added_by_hand', p_requested_by, 1, now() + public.company_work_wait(1), 'unavailable'
    FROM public.companies c
   WHERE c.id = p_company_id AND c.organization_id = p_organization_id
  ON CONFLICT DO NOTHING;
  RETURN EXISTS (SELECT 1 FROM public.company_work_queue q
    WHERE q.company_id = p_company_id AND q.organization_id = p_organization_id
      AND q.kind = 'details' AND q.status IN ('waiting', 'running'));
END;
$$;

-- Before an upload (the app's server, signed in): what this upload asks for. False when the list is not the workspace's.
CREATE OR REPLACE FUNCTION public.company_work_ask_upload(
  p_organization_id text, p_list_id uuid, p_requested_by text, p_research boolean DEFAULT false
) RETURNS boolean
LANGUAGE plpgsql SECURITY DEFINER SET search_path = public, pg_temp AS $$
BEGIN
  IF NULLIF(btrim(p_requested_by), '') IS NULL THEN
    RAISE EXCEPTION 'company_work_ask_upload: the person is required' USING ERRCODE = '22023';
  END IF;
  UPDATE public.crm_lists
     SET upload_asked_at = now(), upload_asked_by = btrim(p_requested_by), upload_research = COALESCE(p_research, false)
   WHERE id = p_list_id AND organization_id = p_organization_id;
  RETURN FOUND;
END;
$$;

-- The upload's job takes it over, once; an ask older than an hour is dropped. Called by the import in Modal.
CREATE OR REPLACE FUNCTION public.company_work_take_upload(
  p_organization_id text, p_list_id uuid, p_job_id uuid
) RETURNS boolean
LANGUAGE plpgsql SECURITY DEFINER SET search_path = public, pg_temp AS $$
DECLARE
  v public.crm_lists;
BEGIN
  SELECT l.* INTO v FROM public.crm_lists l
   WHERE l.id = p_list_id AND l.organization_id = p_organization_id AND l.upload_asked_at IS NOT NULL
   FOR UPDATE;
  IF v.id IS NULL THEN RETURN false; END IF;
  UPDATE public.crm_lists SET upload_asked_at = NULL, upload_asked_by = NULL, upload_research = false WHERE id = v.id;
  IF v.upload_asked_at < now() - interval '1 hour' THEN RETURN false; END IF;
  UPDATE public.crm_import_jobs
     SET work_asked_by = v.upload_asked_by, work_research = v.upload_research
   WHERE id = p_job_id AND list_id = v.id AND organization_id = v.organization_id;
  RETURN FOUND;
END;
$$;

-- The rows of one upload, after its companies are saved: details for every company new in it, research (only when
-- ticked) for its companies with a website and no usable research. Runs twice = changes nothing the second time.
CREATE OR REPLACE FUNCTION public.company_work_queue_upload(
  p_organization_id text, p_job_id uuid
) RETURNS TABLE (details integer, research integer)
LANGUAGE plpgsql SECURITY DEFINER SET search_path = public, pg_temp AS $$
DECLARE
  v public.crm_import_jobs;
BEGIN
  details := 0;
  research := 0;
  SELECT j.* INTO v FROM public.crm_import_jobs j
   WHERE j.id = p_job_id AND j.organization_id = p_organization_id AND j.work_asked_by IS NOT NULL;
  IF v.id IS NULL THEN RETURN NEXT; RETURN; END IF;

  -- crm_list_id is written by the insert only: an existing company keeps its own and is not new.
  INSERT INTO public.company_work_queue (organization_id, company_id, kind, source, source_id, requested_by)
  SELECT c.organization_id, c.id, 'details', 'list_upload', v.id, v.work_asked_by
    FROM public.companies c
   WHERE c.organization_id = v.organization_id AND c.crm_list_id::text = v.list_id::text AND c.created_at >= v.created_at
  ON CONFLICT DO NOTHING;
  GET DIAGNOSTICS details = ROW_COUNT;

  IF v.work_research THEN
    INSERT INTO public.company_work_queue (organization_id, company_id, kind, research_ticked, source, source_id, requested_by)
    SELECT c.organization_id, c.id, 'research', true, 'list_upload', v.id, v.work_asked_by
      FROM (SELECT DISTINCT r.extracted_company_id AS company_id FROM public.crm_raw_records r
             WHERE r.list_id = v.list_id AND r.organization_id = v.organization_id
               AND r.created_at >= v.created_at AND r.extracted_company_id IS NOT NULL) u
      JOIN public.companies c ON c.id = u.company_id AND c.organization_id = v.organization_id
     WHERE c.domain IS NOT NULL AND NOT public.company_has_usable_research(c.deep_research)
    ON CONFLICT DO NOTHING;
    GET DIAGNOSTICS research = ROW_COUNT;
  END IF;
  RETURN NEXT;
END;
$$;

-- One due row, or none. Two workers never hold one row: SKIP LOCKED, a token and a lease. Workspaces take turns. A
-- worker that went away: a lookup is tried again later; a paid run that had started is never run again.
CREATE OR REPLACE FUNCTION public.company_work_claim(
  p_kind text, p_lease_seconds integer DEFAULT 900
) RETURNS SETOF public.company_work_queue
LANGUAGE plpgsql SECURITY DEFINER SET search_path = public, pg_temp AS $$
DECLARE
  v_id uuid;
BEGIN
  UPDATE public.company_work_queue q
     SET status = CASE WHEN q.paid_started_at IS NOT NULL OR public.company_work_wait(q.attempts + 1) IS NULL THEN 'failed' ELSE 'waiting' END,
         last_reason = CASE WHEN q.paid_started_at IS NOT NULL THEN 'unknown_outcome' ELSE 'lease_expired' END,
         finished_at = CASE WHEN q.paid_started_at IS NOT NULL OR public.company_work_wait(q.attempts + 1) IS NULL THEN now() END,
         next_attempt_at = now() + COALESCE(public.company_work_wait(q.attempts + 1), interval '0'),
         attempts = q.attempts + 1, claim_token = NULL, lease_until = NULL, updated_at = now()
   WHERE q.id IN (SELECT e.id FROM public.company_work_queue e
                   WHERE e.status = 'running' AND e.lease_until < now() FOR UPDATE SKIP LOCKED);

  SELECT q.id INTO v_id
    FROM public.company_work_queue q
    JOIN (
      SELECT d.id, d.place, d.next_attempt_at,
             (SELECT max(h.claimed_at) FROM public.company_work_queue h
               WHERE h.organization_id = d.organization_id AND h.kind = p_kind) AS last_turn
        FROM (SELECT w.id, w.organization_id, w.next_attempt_at,
                     row_number() OVER (PARTITION BY w.organization_id ORDER BY w.next_attempt_at, w.id) AS place
                FROM public.company_work_queue w
               WHERE w.status = 'waiting' AND w.kind = p_kind AND w.next_attempt_at <= now()) d
       WHERE d.place <= 10
    ) due ON due.id = q.id
   WHERE q.status = 'waiting'
   ORDER BY due.last_turn NULLS FIRST, due.place, due.next_attempt_at
   LIMIT 1
   FOR UPDATE OF q SKIP LOCKED;
  IF v_id IS NULL THEN RETURN; END IF;

  RETURN QUERY
  UPDATE public.company_work_queue q
     SET status = 'running', claim_token = gen_random_uuid(), claimed_at = now(), updated_at = now(),
         lease_until = now() + make_interval(secs => LEAST(GREATEST(COALESCE(p_lease_seconds, 900), 60), 3600))
   WHERE q.id = v_id
  RETURNING q.*;
END;
$$;

-- Right before a paid run: true exactly once per row.
CREATE OR REPLACE FUNCTION public.company_work_start_paid(p_id uuid, p_token uuid) RETURNS boolean
LANGUAGE plpgsql SECURITY DEFINER SET search_path = public, pg_temp AS $$
BEGIN
  UPDATE public.company_work_queue
     SET paid_started_at = now(), updated_at = now()
   WHERE id = p_id AND claim_token = p_token AND kind = 'research' AND status = 'running'
     AND paid_started_at IS NULL AND lease_until > now();
  RETURN FOUND;
END;
$$;

-- Where a row ends. p_outcome: done, failed, retry (the waits of company_work_wait, then failed) or blocked (spend limit or
-- paused workspace: 60 minutes, attempts kept, at most 7 days). A row whose paid run started is only done or failed,
-- unless p_not_charged says the run is certain to have cost nothing. NULL when the row is no longer the caller's.
CREATE OR REPLACE FUNCTION public.company_work_finish(
  p_id uuid, p_token uuid, p_outcome text, p_reason text DEFAULT NULL, p_not_charged boolean DEFAULT false
) RETURNS text
LANGUAGE plpgsql SECURITY DEFINER SET search_path = public, pg_temp AS $$
DECLARE
  v public.company_work_queue;
  v_status text := p_outcome;
  v_reason text := left(p_reason, 100);
  v_attempts integer;
  v_wait interval;
  v_blocked timestamptz;
BEGIN
  IF p_outcome IS NULL OR p_outcome NOT IN ('done', 'failed', 'retry', 'blocked') THEN
    RAISE EXCEPTION 'company_work_finish: unknown outcome' USING ERRCODE = '22023';
  END IF;
  SELECT q.* INTO v FROM public.company_work_queue q
   WHERE q.id = p_id AND q.claim_token = p_token AND q.status = 'running' FOR UPDATE;
  IF v.id IS NULL THEN RETURN NULL; END IF;
  v_attempts := v.attempts;

  IF p_outcome IN ('retry', 'blocked') AND v.paid_started_at IS NOT NULL AND p_not_charged IS NOT TRUE THEN
    v_status := 'failed';
  ELSIF p_outcome = 'retry' THEN
    v_attempts := v.attempts + 1;
    v_wait := public.company_work_wait(v_attempts);
    v_status := CASE WHEN v_wait IS NULL THEN 'failed' ELSE 'waiting' END;
  ELSIF p_outcome = 'blocked' THEN
    v_blocked := COALESCE(v.blocked_since, now());
    v_wait := interval '60 minutes';
    v_status := CASE WHEN v_blocked <= now() - interval '7 days' THEN 'failed' ELSE 'waiting' END;
  END IF;

  UPDATE public.company_work_queue
     SET status = v_status, attempts = v_attempts, last_reason = v_reason, blocked_since = v_blocked,
         next_attempt_at = CASE WHEN v_status = 'waiting' THEN now() + v_wait ELSE next_attempt_at END,
         paid_started_at = CASE WHEN v_status = 'waiting' THEN NULL ELSE paid_started_at END,
         claim_token = NULL, lease_until = NULL, updated_at = now(),
         finished_at = CASE WHEN v_status = 'waiting' THEN NULL ELSE now() END
   WHERE id = v.id;
  RETURN v_status;
END;
$$;

REVOKE ALL ON FUNCTION public.company_work_wait(integer) FROM PUBLIC, anon, authenticated;
REVOKE ALL ON FUNCTION public.company_has_usable_research(jsonb) FROM PUBLIC, anon, authenticated;
REVOKE ALL ON FUNCTION public.company_work_retry_details(text, uuid, text) FROM PUBLIC, anon, authenticated;
REVOKE ALL ON FUNCTION public.company_work_ask_upload(text, uuid, text, boolean) FROM PUBLIC, anon, authenticated;
REVOKE ALL ON FUNCTION public.company_work_take_upload(text, uuid, uuid) FROM PUBLIC, anon, authenticated;
REVOKE ALL ON FUNCTION public.company_work_queue_upload(text, uuid) FROM PUBLIC, anon, authenticated;
REVOKE ALL ON FUNCTION public.company_work_claim(text, integer) FROM PUBLIC, anon, authenticated;
REVOKE ALL ON FUNCTION public.company_work_start_paid(uuid, uuid) FROM PUBLIC, anon, authenticated;
REVOKE ALL ON FUNCTION public.company_work_finish(uuid, uuid, text, text, boolean) FROM PUBLIC, anon, authenticated;
GRANT EXECUTE ON FUNCTION public.company_work_wait(integer) TO service_role;
GRANT EXECUTE ON FUNCTION public.company_has_usable_research(jsonb) TO service_role;
GRANT EXECUTE ON FUNCTION public.company_work_retry_details(text, uuid, text) TO service_role;
GRANT EXECUTE ON FUNCTION public.company_work_ask_upload(text, uuid, text, boolean) TO service_role;
GRANT EXECUTE ON FUNCTION public.company_work_take_upload(text, uuid, uuid) TO service_role;
GRANT EXECUTE ON FUNCTION public.company_work_queue_upload(text, uuid) TO service_role;
GRANT EXECUTE ON FUNCTION public.company_work_claim(text, integer) TO service_role;
GRANT EXECUTE ON FUNCTION public.company_work_start_paid(uuid, uuid) TO service_role;
GRANT EXECUTE ON FUNCTION public.company_work_finish(uuid, uuid, text, text, boolean) TO service_role;

-- 4. The scope -------------------------------------------------------------------------------------------------------
CREATE OR REPLACE FUNCTION public.signal_scope_companies(
  organization_id text,
  include_without_domain boolean DEFAULT false
)
RETURNS TABLE (
  company_id uuid,
  domain text,
  linkedin_url text,
  brain_company_id bigint,
  brain_requested_at timestamptz,
  signals_history_read_at timestamptz,
  signals_history_skipped_at timestamptz
)
LANGUAGE sql
STABLE
SET search_path = public, pg_temp
AS $$
  WITH marked_lists AS (
    SELECT marked.value AS list_id
    FROM public.organization_settings s
    CROSS JOIN LATERAL jsonb_array_elements_text(
      CASE WHEN jsonb_typeof(s.general_settings #> '{signals,list_ids}') = 'array'
           THEN s.general_settings #> '{signals,list_ids}'
           ELSE '[]'::jsonb END
    ) AS marked(value)
    WHERE s.organization_id = signal_scope_companies.organization_id
  ),
  finished_plays_on AS (
    -- 441: the poll has handled the companies of finished plays for this workspace, and the switch is not off.
    SELECT 1 AS on_
    WHERE EXISTS (
            SELECT 1 FROM public.brain_signal_cursor c
            WHERE c.environment = 'finished_plays:' || signal_scope_companies.organization_id
          )
      AND NOT EXISTS (
            SELECT 1 FROM public.organization_settings s
            WHERE s.organization_id = signal_scope_companies.organization_id
              AND s.general_settings #>> '{signals,finished_plays}' = 'false'
          )
  ),
  scope AS (
    -- In an active play. A company the gate blocked in that play is not being worked.
    SELECT pc.company_id
    FROM public.campaign_companies pc
    JOIN public.campaigns p ON p.id = pc.campaign_id
    WHERE pc.organization_id = signal_scope_companies.organization_id
      AND p.status = 'active'
      AND pc.blocked_by_icp IS NOT TRUE
    UNION
    -- 441 (D2, D3): in a finished play changed in the last 6 months, once the workspace is stamped (see above).
    SELECT pc.company_id
    FROM public.campaign_companies pc
    JOIN public.campaigns p ON p.id = pc.campaign_id
    CROSS JOIN finished_plays_on
    WHERE pc.organization_id = signal_scope_companies.organization_id
      AND p.status::text IN ('paused', 'discovery_completed', 'completed', 'fully_completed')
      AND p.updated_at >= now() - interval '6 months'
      AND pc.blocked_by_icp IS NOT TRUE
    UNION
    -- With a deal, open or closed (D1: Won and Lost both stay watched; D4: as long as the deal exists). 509 (C44, D18):
    -- not a deal a CSV import or a CRM sync made; those count through the two branches below. No source counts as before.
    SELECT d.company_id
    FROM public.deals d
    WHERE d.organization_id = signal_scope_companies.organization_id
      AND (d.source_kind IS NULL OR d.source_kind NOT IN ('import', 'crm_sync'))
    UNION
    -- 509 (C44): with a deal made by an import whose tick is on (crm_imports.options.signals), until it is undone.
    SELECT d.company_id
    FROM public.crm_imports i
    JOIN public.crm_external_ids e
      ON e.created_run_id = i.run_id AND e.organization_id = i.organization_id AND e.object = 'deal'
    JOIN public.deals d ON d.id = e.sellton_id AND d.organization_id = e.organization_id
    WHERE i.organization_id = signal_scope_companies.organization_id
      AND i.kind = 'import'
      AND i.status <> 'undone'
      AND i.options ->> 'signals' = 'true'
    UNION
    -- 509 (D18): with a deal linked to a CRM connection whose tick is on (settings.watch_signals), until the
    -- deal is deleted there or the connection is disconnected. A paused connection, or one whose token ran out, keeps it.
    SELECT d.company_id
    FROM public.crm_connections c
    JOIN public.crm_external_ids e
      ON e.connection_id = c.id AND e.organization_id = c.organization_id AND e.object = 'deal'
     AND e.remote_deleted_at IS NULL AND e.tombstoned_at IS NULL
    JOIN public.deals d ON d.id = e.sellton_id AND d.organization_id = e.organization_id
    WHERE c.organization_id = signal_scope_companies.organization_id
      AND c.status <> 'disconnected'
      AND c.settings ->> 'watch_signals' = 'true'
      AND public.crm_provider_is_crm(c.provider)
    UNION
    -- In a list marked in settings, as a company.
    SELECT m.company_id
    FROM public.crm_list_members m
    JOIN marked_lists l ON l.list_id = m.list_id::text
    WHERE m.organization_id = signal_scope_companies.organization_id
      AND m.company_id IS NOT NULL
    UNION
    -- In a list marked in settings, through one of its people.
    SELECT link.company_id
    FROM public.crm_list_members m
    JOIN marked_lists l ON l.list_id = m.list_id::text
    JOIN public.company_contacts link
      ON link.contact_id = m.contact_id AND link.organization_id = m.organization_id
    WHERE m.organization_id = signal_scope_companies.organization_id
      AND m.contact_id IS NOT NULL
    UNION
    -- 520 (F4): a person switched on "Watch for signals" for this company.
    SELECT own.id
    FROM public.companies own
    WHERE own.organization_id = signal_scope_companies.organization_id
      AND own.signals_watch
  )
  SELECT co.id, co.domain, co.linkedin_url, co.brain_company_id, co.brain_requested_at,
         co.signals_history_read_at, co.signals_history_skipped_at
  FROM scope
  JOIN public.companies co ON co.id = scope.company_id
  WHERE co.organization_id = signal_scope_companies.organization_id
    AND (signal_scope_companies.include_without_domain OR co.domain IS NOT NULL);
$$;

COMMENT ON FUNCTION public.signal_scope_companies(text, boolean) IS
  'The companies a workspace watches for Brain signals (D3): in an active play, in a finished play (paused, discovery_completed, completed, fully_completed) changed in the last 6 months once the poll stamped the workspace and general_settings.signals.finished_plays is not false (441), with a deal (open, Won or Lost, 426) that no CSV import and no CRM sync made, with a deal of a ticked import (crm_imports.options.signals) or of a ticked CRM connection (settings.watch_signals) (509), in a list marked in general_settings.signals.list_ids, or switched on by a person (companies.signals_watch, 520). By default only those with a domain, which is what a history read touches; include_without_domain lets the poll count the ones it skips.';

REVOKE ALL ON FUNCTION public.signal_scope_companies(text, boolean) FROM PUBLIC, anon, authenticated;
GRANT EXECUTE ON FUNCTION public.signal_scope_companies(text, boolean) TO service_role;

-- Verify:
-- select count(*) from public.companies where signals_watch;          -> 0
-- select count(*) from public.company_work_queue;                     -> 0
-- select count(*) from public.signal_scope_companies('<org>', true);  -> as before this migration
