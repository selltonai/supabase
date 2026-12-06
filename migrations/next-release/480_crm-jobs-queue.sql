-- ============================================================
-- Migration: 480_crm-jobs-queue
-- Date:      2026-12-01
-- Purpose:   PLAN_SELLTON_CRM_AND_CONNECTORS_A_TO_Z_2026_11_30 section 9.3 (C67), task I-4; docs/CONTRACT_CRM.md
--            section 8 and 9.K-I.5; design decisions 5 and 6 confirmed by Borce 2026-12-01 ("2. defaults").
--              1. Table crm_jobs: the one CRM job queue for the I and M kinds.
--              2. crm_enqueue_job: one waiting or running job per dedupe key; a second enqueue returns the first.
--              3. crm_claim_jobs: due jobs with FOR UPDATE SKIP LOCKED; never two running jobs of one kind in one
--                 workspace; a running job past its lock is taken back and the take-back counts as an attempt (a
--                 worker that crashed or overran); at max_attempts it is failed with error_code lock_expired instead.
--                 Spans workspaces (the dispatcher): the one named exception to house rule 5, it takes no
--                 p_organization_id.
--              4. crm_finish_job: where a job ends (waiting again, done or failed); only a running job, and only with
--                 the locked_until its claim gave (the lock token), so a late worker whose job was taken back or
--                 already ended changes nothing (P0002). Attempts count failures and lock take-backs only.
-- Projects:  selltonai-database/supabase (owner); selltonai-modal sellton_api/services/crm_connect/jobs.py and
--            store.py (SupabaseCrmStore) call the three functions.
-- Contract:  Additive. One new table, three new functions. No change to an existing table.
-- Depends:   public.organization.
-- Rollback:  rollback/480_crm-jobs-queue.rollback.sql
-- ============================================================

SET LOCAL lock_timeout = '10s';

CREATE TABLE IF NOT EXISTS public.crm_jobs (
  id            uuid PRIMARY KEY DEFAULT gen_random_uuid(),
  organization_id text NOT NULL REFERENCES public.organization(id) ON DELETE CASCADE,
  kind          text NOT NULL,
  payload       jsonb NOT NULL DEFAULT '{}'::jsonb,
  status        text NOT NULL DEFAULT 'waiting',
  run_after     timestamptz NOT NULL DEFAULT now(),
  attempts      integer NOT NULL DEFAULT 0 CHECK (attempts >= 0),
  max_attempts  integer NOT NULL DEFAULT 3 CHECK (max_attempts BETWEEN 1 AND 20),
  locked_until  timestamptz,
  dedupe_key    text NOT NULL CHECK (length(dedupe_key) BETWEEN 1 AND 300),
  error_code    text,
  error_text    text CHECK (error_text IS NULL OR length(error_text) <= 300),
  result        jsonb NOT NULL DEFAULT '{}'::jsonb,
  created_at    timestamptz NOT NULL DEFAULT now(),
  updated_at    timestamptz NOT NULL DEFAULT now(),
  started_at    timestamptz,
  finished_at   timestamptz,
  CONSTRAINT crm_jobs_kind_check CHECK (kind IN (
    'sync_run', 'sync_push', 'webhook_process', 'csv_import', 'csv_export', 'deal_file_read', 'mailbox_send', 'purge',
    'followup_pass', 'deal_record_summary', 'lessons', 'account_care')),
  CONSTRAINT crm_jobs_status_check CHECK (status IN ('waiting', 'running', 'done', 'failed'))
);

COMMENT ON TABLE public.crm_jobs IS
  'CRM job queue (plan 9.3, C67): one row per job; claimed by crm_claim_jobs, ended by crm_finish_job. Kinds and payloads: docs/CONTRACT_CRM.md sections 8 and 9.K-I.5.';
COMMENT ON COLUMN public.crm_jobs.result IS
  'A chained job''s progress between calls (a sync run keeps run_id, done_objects, counts) and the final result.';
COMMENT ON COLUMN public.crm_jobs.attempts IS
  'Failures and lock take-backs (a worker that crashed or overran its lock); budget and burst waits do not count.';

-- the dispatcher's due read
CREATE INDEX IF NOT EXISTS idx_crm_jobs_waiting_run_after
  ON public.crm_jobs (run_after) WHERE status = 'waiting';
-- stale locks to take back
CREATE INDEX IF NOT EXISTS idx_crm_jobs_running_locked_until
  ON public.crm_jobs (locked_until) WHERE status = 'running';
-- one waiting or running job per dedupe key
CREATE UNIQUE INDEX IF NOT EXISTS uq_crm_jobs_dedupe_open
  ON public.crm_jobs (dedupe_key) WHERE status IN ('waiting', 'running');
-- a workspace's running jobs of one kind (the claim's NOT EXISTS) and the job list of a workspace
CREATE INDEX IF NOT EXISTS idx_crm_jobs_org_kind_status
  ON public.crm_jobs (organization_id, kind, status);

REVOKE ALL ON TABLE public.crm_jobs FROM anon, authenticated;
GRANT ALL ON TABLE public.crm_jobs TO service_role;
ALTER TABLE public.crm_jobs ENABLE ROW LEVEL SECURITY;

-- ------------------------------------------------------------
-- crm_enqueue_job
-- ------------------------------------------------------------
CREATE OR REPLACE FUNCTION public.crm_enqueue_job(
  p_organization_id text,
  p_kind            text,
  p_payload         jsonb,
  p_dedupe_key      text,
  p_run_after       timestamptz DEFAULT NULL
) RETURNS SETOF public.crm_jobs
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = public, pg_temp
AS $$
DECLARE
  v_job public.crm_jobs;
BEGIN
  IF p_organization_id IS NULL OR btrim(p_organization_id) = '' OR p_dedupe_key IS NULL OR btrim(p_dedupe_key) = '' THEN
    RAISE EXCEPTION 'crm_enqueue_job: workspace and dedupe key are required' USING ERRCODE = '22023';
  END IF;

  INSERT INTO public.crm_jobs (organization_id, kind, payload, dedupe_key, run_after)
  VALUES (p_organization_id, p_kind, COALESCE(p_payload, '{}'::jsonb), p_dedupe_key, COALESCE(p_run_after, now()))
  ON CONFLICT (dedupe_key) WHERE status IN ('waiting', 'running') DO NOTHING
  RETURNING * INTO v_job;

  IF v_job.id IS NULL THEN
    SELECT * INTO v_job FROM public.crm_jobs
     WHERE dedupe_key = p_dedupe_key AND status IN ('waiting', 'running')
     LIMIT 1;
    IF v_job.organization_id IS DISTINCT FROM p_organization_id THEN
      RAISE EXCEPTION 'crm_enqueue_job: dedupe key taken by another workspace' USING ERRCODE = '23505';
    END IF;
  END IF;

  RETURN NEXT v_job;
END;
$$;

-- ------------------------------------------------------------
-- crm_claim_jobs (spans workspaces: the dispatcher)
-- ------------------------------------------------------------
CREATE OR REPLACE FUNCTION public.crm_claim_jobs(
  p_now          timestamptz,
  p_lock_seconds integer,
  p_limit        integer,
  p_kinds        text[] DEFAULT NULL
) RETURNS SETOF public.crm_jobs
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = public, pg_temp
AS $$
BEGIN
  IF p_now IS NULL OR p_lock_seconds IS NULL OR p_lock_seconds < 1 OR p_limit IS NULL OR p_limit < 1 THEN
    RAISE EXCEPTION 'crm_claim_jobs: now, lock seconds and limit are required' USING ERRCODE = '22023';
  END IF;

  -- One claim at a time: two dispatchers could otherwise each start a different job of the same workspace and kind.
  PERFORM pg_advisory_xact_lock(hashtext('public.crm_claim_jobs'));

  -- A running job past its lock whose take-back would reach max_attempts is failed, not taken back: a worker that
  -- crashes or overruns every time must not loop forever.
  UPDATE public.crm_jobs j
     SET status = 'failed',
         attempts = j.attempts + 1,
         error_code = 'lock_expired',
         error_text = 'the worker did not finish inside its lock',
         locked_until = NULL,
         finished_at = p_now,
         updated_at = now()
   WHERE j.status = 'running'
     AND j.locked_until IS NOT NULL
     AND j.locked_until < p_now
     AND j.attempts + 1 >= j.max_attempts
     AND (p_kinds IS NULL OR j.kind = ANY (p_kinds));

  RETURN QUERY
  WITH due AS (
    SELECT j.id, j.organization_id, j.kind, j.run_after, j.status
      FROM public.crm_jobs j
     WHERE ((j.status = 'waiting' AND j.run_after <= p_now)
         OR (j.status = 'running' AND j.locked_until IS NOT NULL AND j.locked_until < p_now))
       AND (p_kinds IS NULL OR j.kind = ANY (p_kinds))
       AND NOT EXISTS (
             SELECT 1 FROM public.crm_jobs r
              WHERE r.organization_id = j.organization_id
                AND r.kind = j.kind
                AND r.status = 'running'
                AND r.id <> j.id
                AND r.locked_until IS NOT NULL
                AND r.locked_until >= p_now)
     ORDER BY j.run_after
     LIMIT p_limit * 5
     FOR UPDATE SKIP LOCKED
  ), one_per_kind AS (
    -- a stale running job of the workspace and kind is taken back before a waiting one starts, so the two never
    -- run side by side
    SELECT DISTINCT ON (d.organization_id, d.kind) d.id, d.run_after
      FROM due d
     ORDER BY d.organization_id, d.kind, (d.status = 'running') DESC, d.run_after
  ), picked AS (
    SELECT o.id FROM one_per_kind o ORDER BY o.run_after LIMIT p_limit
  )
  UPDATE public.crm_jobs j
     SET status = 'running',
         -- a take-back (the row was still running) counts as an attempt; a waiting job's claim does not
         attempts = j.attempts + CASE WHEN j.status = 'running' THEN 1 ELSE 0 END,
         error_code = CASE WHEN j.status = 'running' THEN 'lock_expired' ELSE j.error_code END,
         locked_until = p_now + make_interval(secs => p_lock_seconds),
         started_at = COALESCE(j.started_at, p_now),
         finished_at = NULL,
         updated_at = now()
    FROM picked
   WHERE j.id = picked.id
  RETURNING j.*;
END;
$$;

-- ------------------------------------------------------------
-- crm_finish_job
-- ------------------------------------------------------------
CREATE OR REPLACE FUNCTION public.crm_finish_job(
  p_organization_id text,
  p_job_id          uuid,
  p_status          text,
  p_locked_until    timestamptz,
  p_result          jsonb DEFAULT NULL,
  p_error_code      text DEFAULT NULL,
  p_error_text      text DEFAULT NULL,
  p_run_after       timestamptz DEFAULT NULL,
  p_count_attempt   boolean DEFAULT false
) RETURNS SETOF public.crm_jobs
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = public, pg_temp
AS $$
DECLARE
  v_job public.crm_jobs;
BEGIN
  IF p_status IS NULL OR p_status NOT IN ('waiting', 'done', 'failed') THEN
    RAISE EXCEPTION 'crm_finish_job: status must be waiting, done or failed' USING ERRCODE = '22023';
  END IF;
  IF p_locked_until IS NULL THEN
    RAISE EXCEPTION 'crm_finish_job: the claim''s locked_until is required' USING ERRCODE = '22023';
  END IF;

  UPDATE public.crm_jobs j
     SET status = p_status,
         result = COALESCE(p_result, j.result),
         error_code = p_error_code,
         error_text = left(p_error_text, 300),
         run_after = CASE WHEN p_status = 'waiting' THEN COALESCE(p_run_after, now()) ELSE j.run_after END,
         attempts = j.attempts + CASE WHEN p_count_attempt THEN 1 ELSE 0 END,
         locked_until = NULL,
         finished_at = CASE WHEN p_status IN ('done', 'failed') THEN now() ELSE NULL END,
         updated_at = now()
   WHERE j.id = p_job_id
     AND j.organization_id = p_organization_id
     -- only the worker that holds the claim: a job taken back by another claim, or already ended, is not touched
     AND j.status = 'running'
     AND j.locked_until = p_locked_until
  RETURNING j.* INTO v_job;

  IF v_job.id IS NULL THEN
    RAISE EXCEPTION 'crm_finish_job: no running job with this lock in this workspace' USING ERRCODE = 'P0002';
  END IF;

  RETURN NEXT v_job;
END;
$$;

REVOKE ALL ON FUNCTION public.crm_enqueue_job(text, text, jsonb, text, timestamptz) FROM PUBLIC, anon, authenticated;
GRANT EXECUTE ON FUNCTION public.crm_enqueue_job(text, text, jsonb, text, timestamptz) TO service_role;
REVOKE ALL ON FUNCTION public.crm_claim_jobs(timestamptz, integer, integer, text[]) FROM PUBLIC, anon, authenticated;
GRANT EXECUTE ON FUNCTION public.crm_claim_jobs(timestamptz, integer, integer, text[]) TO service_role;
REVOKE ALL ON FUNCTION public.crm_finish_job(text, uuid, text, timestamptz, jsonb, text, text, timestamptz, boolean)
  FROM PUBLIC, anon, authenticated;
GRANT EXECUTE ON FUNCTION public.crm_finish_job(text, uuid, text, timestamptz, jsonb, text, text, timestamptz, boolean) TO service_role;
