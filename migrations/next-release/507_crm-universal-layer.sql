-- ============================================================
-- Migration: 507_crm-universal-layer
-- Date:      2026-12-02
-- Purpose:   The remaining parts of the universal connector layer (approved by Borce 2026-12-02). Vendor neutral.
--              1. F-d: crm_external_ids.pending_associations: what a record the push made still has to be associated with,
--                 for a remote that makes a record without what it belongs to.
--              2. F-e: the renewal of an OAuth token: crm_connections.refresh_locked_until with crm_token_lease and
--                 crm_token_release (one renewal at a time per connection), crm_set_connection_tokens (the access and the
--                 refresh token, sealed, under the lease; or by the connect route) and crm_set_needs_reconnect.
--              3. crm_budget_spend with the two shares of the caller (the adapter's budget). The call without them keeps
--                 501's half and quarter.
--              4. crm_claim_jobs with p_max_per_org: a workspace has at most that many jobs running at once, whatever their
--                 kinds (one worker per kind let five kinds of one workspace take all workers). The call without it is
--                 limited to 2: a caller of 480's form (the deployed worker) runs at most 2 jobs of a workspace at once, of any
--                 kind but mailbox_send, which is exempt. The oldest due job of every workspace and kind is looked at: 480 cut the list before it
--                 took one per kind, so one workspace with many old jobs of one kind hid all others.
-- Projects:  selltonai-database/supabase (owner); selltonai-modal sellton_api/services/crm_connect (push.py,
--            credentials.py, store.py, runner.py); selltonai api/crm-connect (an OAuth connect route, not built).
--              5. crm_enqueue_job (480): a job that ends between its insert and its read no longer refuses the caller.
--              6. crm_update_contacts (501) row by row: a taken email or LinkedIn address is left out and named.
--              7. crm_external_ids.opt_out_pushed_at; crm_outbox_sweep (505): opt-outs first and by their own condition, no
--                 failed rows, at most 1,000 in all; crm_outbox_finish (502): all live links of a record, waits uncounted.
--              8. crm_create_attempts (a create whose end is not known), crm_skipped_to_retry, a Do Not Contact map needs its
--                 option (501 crm_set_field_maps).
--              9. crm_set_connection_secret (501) takes an old refresh token away.
--            5 to 9 are faults two independent reviews found (2026-12-02); their recheck the same day: opt-outs take at most
--            half of a sweep, nothing sets a flag again on a schedule (506's trigger carries it), a raised budget opens a day.
-- Contract:  Three columns, one table, two indexes, seven new functions and two new forms (the new forms have no defaults, so
--            no call fits two functions). Replaced: 480 crm_claim_jobs and crm_enqueue_job, 501 crm_budget_spend,
--            crm_set_connection_secret, crm_set_field_maps and crm_update_contacts (its answer has `refused` too), 502
--            crm_outbox_finish, 505 crm_outbox_sweep. A call that worked before works, but for a Do Not
--            Contact map without its option (22023, option_required). docs/CONTRACT_CRM.md 8 and 9.9.
-- Depends:   480, 481, 482, 501, 502, 505, 506.
-- Rollback:  rollback/507_crm-universal-layer.rollback.sql
-- ============================================================

SET LOCAL lock_timeout = '10s';

-- 1. Associations as their own calls (F-d) --------------------------------------------------------------------------------
ALTER TABLE public.crm_external_ids ADD COLUMN IF NOT EXISTS pending_associations jsonb;
ALTER TABLE public.crm_external_ids DROP CONSTRAINT IF EXISTS crm_external_ids_pending_associations_check;
ALTER TABLE public.crm_external_ids ADD CONSTRAINT crm_external_ids_pending_associations_check
  CHECK (pending_associations IS NULL OR (jsonb_typeof(pending_associations) = 'array'
                                          AND jsonb_array_length(pending_associations) BETWEEN 1 AND 10));
COMMENT ON COLUMN public.crm_external_ids.pending_associations IS
  'What the pushed record must still be associated with in the remote: [[object, remote id]], written with the link, NULL once made. Only for a connector that associates in calls of their own.';

-- 2. Renewing an OAuth token (F-e) ----------------------------------------------------------------------------------------
ALTER TABLE public.crm_connections ADD COLUMN IF NOT EXISTS refresh_locked_until timestamptz;
COMMENT ON COLUMN public.crm_connections.refresh_locked_until IS
  'Until when one job renews the OAuth token (crm_token_lease); the value is the lease.';
COMMENT ON COLUMN public.crm_connections.refresh_token_ciphertext IS
  'The OAuth refresh token, AES-256-GCM "v1:<iv b64>:<ciphertext+tag b64>", associated data "<organization_id>:<id>:<provider>:refresh".';

-- The lease, or NULL while another job holds it or the connection is not an active OAuth one.
CREATE OR REPLACE FUNCTION public.crm_token_lease(
  p_organization_id text,
  p_connection_id   uuid,
  p_seconds         integer
) RETURNS timestamptz
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = public, pg_temp
AS $$
DECLARE
  v_lease timestamptz;
BEGIN
  PERFORM public.crm_connection_of(p_organization_id, p_connection_id);
  IF p_seconds IS NULL OR p_seconds NOT BETWEEN 1 AND 600 THEN
    RAISE EXCEPTION 'crm_token_lease: 1 to 600 seconds' USING ERRCODE = '22023';
  END IF;
  UPDATE public.crm_connections c
     SET refresh_locked_until = clock_timestamp() + make_interval(secs => p_seconds)
   WHERE c.id = p_connection_id AND c.organization_id = p_organization_id
     AND c.status = 'active' AND c.auth_type = 'oauth'
     AND (c.refresh_locked_until IS NULL OR c.refresh_locked_until < clock_timestamp())
  RETURNING c.refresh_locked_until INTO v_lease;
  RETURN v_lease;
END;
$$;

-- Gives a lease back that led to no new token; another's lease is not touched.
CREATE OR REPLACE FUNCTION public.crm_token_release(
  p_organization_id text,
  p_connection_id   uuid,
  p_lease           timestamptz
) RETURNS boolean
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = public, pg_temp
AS $$
BEGIN
  PERFORM public.crm_connection_of(p_organization_id, p_connection_id);
  UPDATE public.crm_connections c SET refresh_locked_until = NULL
   WHERE c.id = p_connection_id AND c.organization_id = p_organization_id AND c.refresh_locked_until = p_lease;
  RETURN FOUND;
END;
$$;

-- The sealed tokens of an OAuth connection. With p_lease (a renewal): only while the lease is the caller's, also when it has
-- run out and nobody took it; or, late, while the stored token is still the one the caller renewed (p_seen_sha256, sha256 hex
-- of the sealed text): a good token is never thrown away. False and nothing changed otherwise. A NULL refresh token keeps the one there is. Without
-- (the connect route, after crm_connect): both tokens, the connection is active again and a renewal under way loses its
-- lease. p_settings: the adapter's own keys; an admin's keys are never changed by it.
CREATE OR REPLACE FUNCTION public.crm_set_connection_tokens(
  p_organization_id          text,
  p_connection_id            uuid,
  p_secret_ciphertext        text,
  p_refresh_token_ciphertext text,
  p_secret_expires_at        timestamptz,
  p_settings                 jsonb,
  p_lease                    timestamptz,
  p_seen_sha256              text DEFAULT NULL
) RETURNS boolean
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = public, pg_temp
AS $$
DECLARE
  v public.crm_connections := public.crm_connection_of(p_organization_id, p_connection_id);
BEGIN
  IF p_secret_ciphertext IS NULL OR (p_lease IS NULL AND p_refresh_token_ciphertext IS NULL)
     OR jsonb_typeof(COALESCE(p_settings, '{}'::jsonb)) <> 'object' THEN
    RAISE EXCEPTION 'crm_set_connection_tokens: the sealed tokens are required' USING ERRCODE = '22023';
  END IF;
  IF p_lease IS NULL AND (v.status = 'disconnected' OR v.auth_type <> 'oauth') THEN
    RAISE EXCEPTION 'crm_set_connection_tokens: not an open OAuth connection'
      USING ERRCODE = '55000', DETAIL = 'connection_not_open';
  END IF;
  UPDATE public.crm_connections c
     SET secret_ciphertext = p_secret_ciphertext,
         refresh_token_ciphertext = COALESCE(p_refresh_token_ciphertext, c.refresh_token_ciphertext),
         secret_expires_at = p_secret_expires_at,
         -- an admin's keys and the engine's own are never an adapter's
         settings = c.settings || (COALESCE(p_settings, '{}'::jsonb) - public.crm_connection_admin_keys()
                                   - ARRAY['webhook_ids', 'webhook_url', 'day_budget_override', 'disconnected_by']::text[]),
         status = 'active', last_error = NULL, updated_at = now(),
         refresh_locked_until = CASE WHEN p_lease IS NULL OR c.refresh_locked_until = p_lease THEN NULL
                                     ELSE c.refresh_locked_until END
   WHERE c.id = p_connection_id AND c.organization_id = p_organization_id AND c.auth_type = 'oauth'
     AND CASE WHEN p_lease IS NULL THEN c.status <> 'disconnected'
              ELSE c.status IN ('active', 'needs_reconnect')
                   AND (c.refresh_locked_until = p_lease
                        OR encode(sha256(convert_to(c.secret_ciphertext, 'UTF8')), 'hex') = p_seen_sha256) END;
  RETURN FOUND;
END;
$$;

-- The remote refused the sign-in, or to renew it: an admin must connect again. Only while the stored token is the one the
-- caller used (sha256 hex of the sealed text), so a sign-in made in between is never undone, and never while another job
-- holds the lease of a renewal (its token may be good).
CREATE OR REPLACE FUNCTION public.crm_set_needs_reconnect(
  p_organization_id text,
  p_connection_id   uuid,
  p_reason          text,
  p_seen_sha256     text,
  p_lease           timestamptz DEFAULT NULL
) RETURNS boolean
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = public, pg_temp
AS $$
BEGIN
  PERFORM public.crm_connection_of(p_organization_id, p_connection_id);
  UPDATE public.crm_connections c
     SET status = 'needs_reconnect', last_error = left(p_reason, 300), refresh_locked_until = NULL, updated_at = now()
   WHERE c.id = p_connection_id AND c.organization_id = p_organization_id
     AND c.status = 'active'
     AND (c.refresh_locked_until IS NULL OR c.refresh_locked_until < clock_timestamp() OR c.refresh_locked_until = p_lease)
     AND encode(sha256(convert_to(c.secret_ciphertext, 'UTF8')), 'hex') IS NOT DISTINCT FROM p_seen_sha256;
  RETURN FOUND;
END;
$$;

-- 501's function; the refresh token of an earlier OAuth sign-in goes.
CREATE OR REPLACE FUNCTION public.crm_set_connection_secret(
  p_organization_id   text,
  p_connection_id     uuid,
  p_secret_ciphertext text,
  p_secret_expires_at timestamptz DEFAULT NULL
) RETURNS void
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = public, pg_temp
AS $$
DECLARE
  v public.crm_connections := public.crm_connection_of(p_organization_id, p_connection_id);
BEGIN
  IF v.status = 'disconnected' OR v.provider = 'csv' THEN
    RAISE EXCEPTION 'crm_set_connection_secret: not an open CRM connection'
      USING ERRCODE = '55000', DETAIL = 'connection_not_open';
  END IF;
  UPDATE public.crm_connections c
     SET secret_ciphertext = p_secret_ciphertext, secret_expires_at = p_secret_expires_at,
         refresh_token_ciphertext = NULL, refresh_locked_until = NULL,
         status = 'active', last_error = NULL, updated_at = now()
   WHERE c.id = p_connection_id;
END;
$$;

-- 3. The budget's shares are the caller's -----------------------------------------------------------------------------------
-- 501's function with the two shares (a NULL share stops nothing): stop when Sellton spent p_stop_spent_share of the day's
-- budget, or when less than p_stop_remaining_share of it is left. It is told again at every call: what is spent only grows and
-- what is left only falls, so a stopped day opens again only when its budget was raised (day_budget_override, a larger plan).
CREATE OR REPLACE FUNCTION public.crm_budget_spend(
  p_organization_id  text,
  p_connection_id    uuid,
  p_day              date,
  p_units            integer,
  p_remote_budget    integer,
  p_remote_remaining integer,
  p_headers          jsonb,
  p_stop_spent_share numeric,
  p_stop_remaining_share numeric
) RETURNS TABLE (units_spent integer, day_budget integer, day_remaining integer, stop boolean)
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = public, pg_temp
AS $$
DECLARE
  v_conn public.crm_connections := public.crm_connection_of(p_organization_id, p_connection_id);
  v_row  public.crm_api_budget;
  v_budget integer;
  v_stop boolean;
BEGIN
  IF p_day IS NULL OR COALESCE(p_units, -1) < 0 THEN
    RAISE EXCEPTION 'crm_budget_spend: a day and units of 0 or more are required' USING ERRCODE = '22023';
  END IF;
  IF COALESCE(p_stop_spent_share, 1) NOT BETWEEN 0.01 AND 1 OR COALESCE(p_stop_remaining_share, 0) NOT BETWEEN 0 AND 1 THEN
    RAISE EXCEPTION 'crm_budget_spend: a share is a part of the day' USING ERRCODE = '22023';
  END IF;
  INSERT INTO public.crm_api_budget AS b (organization_id, connection_id, day, units_spent, remote_day_budget,
                                          remote_day_remaining, headers_seen)
  VALUES (p_organization_id, p_connection_id, p_day, p_units, p_remote_budget, p_remote_remaining,
          COALESCE(p_headers, '{}'::jsonb))
  ON CONFLICT (connection_id, day) DO UPDATE
     SET units_spent = b.units_spent + EXCLUDED.units_spent,
         remote_day_budget = COALESCE(EXCLUDED.remote_day_budget, b.remote_day_budget),
         -- an answer that comes late says more is left than there is: the least counts, unless the budget rose
         remote_day_remaining = CASE
           WHEN EXCLUDED.remote_day_remaining IS NULL THEN b.remote_day_remaining
           WHEN b.remote_day_remaining IS NULL OR EXCLUDED.remote_day_budget > b.remote_day_budget THEN EXCLUDED.remote_day_remaining
           ELSE LEAST(b.remote_day_remaining, EXCLUDED.remote_day_remaining) END,
         headers_seen = CASE WHEN p_headers IS NULL THEN b.headers_seen ELSE p_headers END,
         updated_at = now()
  RETURNING * INTO v_row;

  v_budget := COALESCE(v_row.remote_day_budget,
                       CASE WHEN jsonb_typeof(v_conn.settings->'day_budget_override') = 'number'
                            THEN (v_conn.settings->>'day_budget_override')::integer END);
  v_stop := COALESCE(v_budget IS NOT NULL AND v_row.units_spent >= v_budget * p_stop_spent_share, false)
            OR COALESCE(v_budget IS NOT NULL AND v_row.remote_day_remaining IS NOT NULL
                AND v_row.remote_day_remaining < v_budget * p_stop_remaining_share, false);
  IF v_stop <> (v_row.stopped_at IS NOT NULL) THEN
    UPDATE public.crm_api_budget b SET stopped_at = CASE WHEN v_stop THEN now() END
     WHERE b.connection_id = p_connection_id AND b.day = p_day;
  END IF;
  units_spent := v_row.units_spent; day_budget := v_budget; day_remaining := v_row.remote_day_remaining;
  stop := v_stop;
  RETURN NEXT;
END;
$$;

CREATE OR REPLACE FUNCTION public.crm_budget_spend(
  p_organization_id  text,
  p_connection_id    uuid,
  p_day              date,
  p_units            integer,
  p_remote_budget    integer DEFAULT NULL,
  p_remote_remaining integer DEFAULT NULL,
  p_headers          jsonb DEFAULT NULL
) RETURNS TABLE (units_spent integer, day_budget integer, day_remaining integer, stop boolean)
LANGUAGE sql
SECURITY DEFINER
SET search_path = public, pg_temp
AS $$
  SELECT s.units_spent, s.day_budget, s.day_remaining, s.stop
    FROM public.crm_budget_spend(p_organization_id, p_connection_id, p_day, p_units, p_remote_budget,
                                 p_remote_remaining, p_headers, 0.5, 0.25) s;
$$;

-- A raised budget wakes what waits for it: the jobs of the connection that wait for a budget day, the pushes put back with them,
-- and the webhook events that wait for it. A job that still has no budget waits again. The admin's save waits for none of them: a
-- row somebody holds is left out (it is at work), a table that is locked is left with a warning; they come at their own time.
CREATE OR REPLACE FUNCTION public.crm_wake_for_budget()
RETURNS trigger
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = public, pg_temp
SET lock_timeout = '100ms'
AS $$
DECLARE
  v_old jsonb := OLD.settings->'day_budget_override';
  v_new jsonb := NEW.settings->'day_budget_override';
BEGIN
  IF COALESCE(jsonb_typeof(v_new), '') <> 'number'
     OR (jsonb_typeof(v_old) = 'number' AND (v_new)::numeric <= (v_old)::numeric) THEN
    RETURN NULL;
  END IF;
  BEGIN
    UPDATE public.crm_jobs j SET run_after = now(), updated_at = now() WHERE j.id IN (
      SELECT w.id FROM public.crm_jobs w
       WHERE w.organization_id = NEW.organization_id AND w.status = 'waiting' AND w.run_after > now()
         AND w.payload->>'connection_id' = NEW.id::text AND w.result->>'waiting_for' = 'budget'
         FOR UPDATE SKIP LOCKED);
  EXCEPTION WHEN OTHERS THEN
    RAISE WARNING 'crm_wake_for_budget: jobs of % not woken: %', NEW.id, SQLSTATE;
  END;
  BEGIN
    UPDATE public.crm_sync_outbox o SET run_after = now(), updated_at = now() WHERE o.id IN (
      SELECT w.id FROM public.crm_sync_outbox w
       WHERE w.connection_id = NEW.id AND w.status = 'waiting' AND w.run_after > now() AND w.error_code IS NULL
         FOR UPDATE SKIP LOCKED);
  EXCEPTION WHEN OTHERS THEN
    RAISE WARNING 'crm_wake_for_budget: pushes of % not woken: %', NEW.id, SQLSTATE;
  END;
  BEGIN
    UPDATE public.crm_webhook_events e SET claimed_until = now() WHERE e.id IN (
      SELECT w.id FROM public.crm_webhook_events w
       WHERE w.connection_id = NEW.id AND w.processed_at IS NULL AND w.claimed_until > now() AND w.error_code = 'budget'
         FOR UPDATE SKIP LOCKED);
  EXCEPTION WHEN OTHERS THEN
    RAISE WARNING 'crm_wake_for_budget: events of % not woken: %', NEW.id, SQLSTATE;
  END;
  RETURN NULL;
END;
$$;

-- 4. The claim is fair ------------------------------------------------------------------------------------------------------
CREATE INDEX IF NOT EXISTS idx_crm_jobs_waiting_org_kind_run_after
  ON public.crm_jobs (organization_id, kind, run_after) WHERE status = 'waiting';

-- The oldest due job of each workspace and kind that has none running, oldest first; of one workspace at most p_max_per_org
-- at once, its running ones (a live lock, any kind) counted; the mail a person sends (mailbox_send) neither waits behind that
-- limit nor counts to it. The workspaces and kinds that wait are found by steps through
-- the index, never by reading their jobs.
CREATE OR REPLACE FUNCTION public.crm_claim_jobs(
  p_now          timestamptz,
  p_lock_seconds integer,
  p_limit        integer,
  p_kinds        text[],
  p_max_per_org  integer
) RETURNS SETOF public.crm_jobs
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = public, pg_temp
AS $$
DECLARE
  v_max integer := COALESCE(p_max_per_org, 2);
BEGIN
  IF p_now IS NULL OR p_lock_seconds IS NULL OR p_lock_seconds < 1 OR p_limit IS NULL OR p_limit < 1 OR v_max < 1 THEN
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
  WITH RECURSIVE waits AS (
    (SELECT w.organization_id, w.kind FROM public.crm_jobs w
      WHERE w.status = 'waiting' ORDER BY w.organization_id, w.kind LIMIT 1)
    UNION ALL
    SELECT n.organization_id, n.kind
      FROM waits p
     CROSS JOIN LATERAL (
       SELECT w.organization_id, w.kind FROM public.crm_jobs w
        WHERE w.status = 'waiting' AND (w.organization_id, w.kind) > (p.organization_id, p.kind)
        ORDER BY w.organization_id, w.kind LIMIT 1) n
  ), live AS MATERIALIZED (
    SELECT r.organization_id, r.kind FROM public.crm_jobs r
     WHERE r.status = 'running' AND r.locked_until >= p_now
  ), busy AS (
    SELECT l.organization_id, count(*) AS jobs FROM live l WHERE l.kind <> 'mailbox_send' GROUP BY l.organization_id
  ), stale AS MATERIALIZED (
    SELECT DISTINCT ON (s.organization_id, s.kind) s.id, s.organization_id, s.kind, s.run_after
      FROM public.crm_jobs s
     WHERE s.status = 'running' AND s.locked_until < p_now AND (p_kinds IS NULL OR s.kind = ANY (p_kinds))
       AND NOT EXISTS (SELECT 1 FROM live l WHERE l.organization_id = s.organization_id AND l.kind = s.kind)
     ORDER BY s.organization_id, s.kind, s.run_after, s.id
  ), candidates AS (
    -- a stale running job of the workspace and kind is taken back before a waiting one starts, so the two never
    -- run side by side
    SELECT s.id, s.organization_id, s.run_after, s.kind = 'mailbox_send' AS free FROM stale s
    UNION ALL
    SELECT o.id, p.organization_id, o.run_after, p.kind = 'mailbox_send'
      FROM waits p
     CROSS JOIN LATERAL (
       SELECT w.id, w.run_after FROM public.crm_jobs w
        WHERE w.status = 'waiting' AND w.organization_id = p.organization_id AND w.kind = p.kind
          AND w.run_after <= p_now
        ORDER BY w.run_after LIMIT 1) o
     WHERE (p_kinds IS NULL OR p.kind = ANY (p_kinds))
       AND NOT EXISTS (SELECT 1 FROM live l WHERE l.organization_id = p.organization_id AND l.kind = p.kind)
       AND NOT EXISTS (SELECT 1 FROM stale s WHERE s.organization_id = p.organization_id AND s.kind = p.kind)
  ), placed AS (
    SELECT c.id, c.run_after, c.organization_id, c.free,
           row_number() OVER (PARTITION BY c.organization_id, c.free ORDER BY c.run_after, c.id) AS place
      FROM candidates c
  ), picked AS MATERIALIZED (
    SELECT p.id FROM placed p LEFT JOIN busy b ON b.organization_id = p.organization_id
     WHERE p.free OR p.place + COALESCE(b.jobs, 0) <= v_max
     ORDER BY p.run_after, p.id LIMIT p_limit
  ), locked AS MATERIALIZED (
    -- a job somebody is ending or cancelling this moment is left for the next tick
    SELECT j.id FROM public.crm_jobs j
     WHERE j.id IN (SELECT p.id FROM picked p)
       AND ((j.status = 'waiting' AND j.run_after <= p_now)
         OR (j.status = 'running' AND j.locked_until IS NOT NULL AND j.locked_until < p_now))
     FOR UPDATE SKIP LOCKED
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
    FROM locked
   WHERE j.id = locked.id
  RETURNING j.*;
END;
$$;

-- The call without a limit per workspace: 2.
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
  RETURN QUERY SELECT * FROM public.crm_claim_jobs(p_now, p_lock_seconds, p_limit, p_kinds, 2);
END;
$$;

-- 5. A job that ends in between ---------------------------------------------------------------------------------------------
-- 480's function: the open job of the key may end between the insert and the read; then the insert is tried again.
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

  FOR i IN 1..5 LOOP
    INSERT INTO public.crm_jobs (organization_id, kind, payload, dedupe_key, run_after)
    VALUES (p_organization_id, p_kind, COALESCE(p_payload, '{}'::jsonb), p_dedupe_key, COALESCE(p_run_after, now()))
    ON CONFLICT (dedupe_key) WHERE status IN ('waiting', 'running') DO NOTHING
    RETURNING * INTO v_job;
    EXIT WHEN v_job.id IS NOT NULL;
    SELECT * INTO v_job FROM public.crm_jobs
     WHERE dedupe_key = p_dedupe_key AND status IN ('waiting', 'running')
     LIMIT 1;
    EXIT WHEN v_job.id IS NOT NULL;
  END LOOP;
  IF v_job.id IS NULL THEN
    RAISE EXCEPTION 'crm_enqueue_job: the jobs of this key end too fast, try again' USING ERRCODE = '40001';
  END IF;
  IF v_job.organization_id IS DISTINCT FROM p_organization_id THEN
    RAISE EXCEPTION 'crm_enqueue_job: dedupe key taken by another workspace' USING ERRCODE = '23505';
  END IF;

  RETURN NEXT v_job;
END;
$$;

-- 6. Contacts row by row ----------------------------------------------------------------------------------------------------
-- 501's function (its SET list unchanged), one row after the other: an email or a LinkedIn address another contact has (273's
-- unique indexes) is left out, tried once more when every row is written (another row of this call may have given it up), and
-- named when it is still taken; everything else of the row is written. A row that cannot be written at all still gets its Do Not
-- Contact, and a fault of that ends nothing either. `refused` [{id, columns, reason}] (reason with ":opt_out" when its Do Not
-- Contact could not be written). A lock or a deadlock ends the call (the job tries again).
CREATE OR REPLACE FUNCTION public.crm_update_contacts(
  p_organization_id text,
  p_rows            jsonb
) RETURNS jsonb
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = public, pg_temp
AS $$
DECLARE
  v         jsonb;
  v_whole   jsonb;
  v_count   integer := 0;
  v_rows    integer;
  v_gone    text[];
  v_left    text[];
  v_column  text;
  v_fault   text;
  v_taken   jsonb := '[]'::jsonb;
  v_refused jsonb := '[]'::jsonb;
BEGIN
  IF p_rows IS NULL OR jsonb_typeof(p_rows) <> 'array' OR jsonb_array_length(p_rows) > 1000 THEN
    RAISE EXCEPTION 'crm_update_contacts: rows must be an array of at most 1000' USING ERRCODE = '22023';
  END IF;

  FOR v_whole IN SELECT value FROM jsonb_array_elements(p_rows) LOOP
    v := v_whole;
    v_gone := '{}'::text[];
    v_fault := NULL;
    FOR i IN 1..3 LOOP
      BEGIN
        UPDATE public.contacts ct
           -- name is never written (a 'name' key is ignored); first and last name only fill an empty field
           SET firstname = CASE WHEN NULLIF(btrim(ct.firstname), '') IS NULL
                                THEN COALESCE(NULLIF(btrim(v->>'firstname'), ''), ct.firstname) ELSE ct.firstname END,
               lastname = CASE WHEN NULLIF(btrim(ct.lastname), '') IS NULL
                               THEN COALESCE(NULLIF(btrim(v->>'lastname'), ''), ct.lastname) ELSE ct.lastname END,
               email = CASE WHEN v ? 'email' AND NULLIF(btrim(v->>'email'), '') IS NOT NULL
                            THEN lower(btrim(v->>'email')) ELSE ct.email END,
               linkedin_url = CASE WHEN v ? 'linkedin_url' THEN NULLIF(v->>'linkedin_url', '') ELSE ct.linkedin_url END,
               phone = CASE WHEN v ? 'phone' THEN NULLIF(v->>'phone', '') ELSE ct.phone END,
               headline = CASE WHEN v ? 'headline' THEN NULLIF(v->>'headline', '') ELSE ct.headline END,
               do_not_contact = ct.do_not_contact OR COALESCE((v->>'do_not_contact')::boolean, false),
               -- D31: an owner only fills an empty one
               assigned_to_user_id = CASE WHEN ct.assigned_to_user_id IS NULL
                                          THEN public.crm_member_or_null(p_organization_id, v->>'assigned_to_user_id')
                                          ELSE ct.assigned_to_user_id END,
               updated_at = now()
         WHERE ct.id = (v->>'id')::uuid
           AND ct.organization_id = p_organization_id;
        GET DIAGNOSTICS v_rows = ROW_COUNT;
        v_count := v_count + v_rows;
        IF cardinality(v_gone) > 0 THEN
          v_taken := v_taken || jsonb_build_object('row', v_whole, 'columns', to_jsonb(v_gone));
        END IF;
        EXIT;
      EXCEPTION
        WHEN unique_violation THEN
          IF NOT (v ? 'email' OR v ? 'linkedin_url') THEN
            v_fault := SQLSTATE;
            EXIT;
          END IF;
          -- the one another contact has; when neither is found now (written in between), both
          IF v ? 'email' AND EXISTS (SELECT 1 FROM public.contacts o
               WHERE o.organization_id = p_organization_id AND o.id <> (v->>'id')::uuid AND o.canonical_contact_id IS NULL
                 AND o.email IS NOT NULL AND o.email <> '' AND lower(o.email) = lower(btrim(v->>'email'))) THEN
            v := v - 'email'; v_gone := v_gone || 'email'::text;
          ELSIF v ? 'linkedin_url' AND EXISTS (SELECT 1 FROM public.contacts o
               WHERE o.organization_id = p_organization_id AND o.id <> (v->>'id')::uuid AND o.canonical_contact_id IS NULL
                 AND o.linkedin_url_canonical = sellton.normalize_linkedin_url(v->>'linkedin_url')) THEN
            v := v - 'linkedin_url'; v_gone := v_gone || 'linkedin_url'::text;
          ELSE
            v_gone := v_gone || ARRAY(SELECT k FROM unnest(ARRAY['email', 'linkedin_url']) k WHERE v ? k);
            v := v - ARRAY['email', 'linkedin_url']::text[];
          END IF;
        WHEN serialization_failure OR deadlock_detected OR lock_not_available OR query_canceled THEN
          RAISE;
        WHEN OTHERS THEN
          v_fault := SQLSTATE;
          EXIT;
      END;
    END LOOP;
    IF v_fault IS NOT NULL THEN
      v_fault := 'refused:' || v_fault;
      BEGIN
        IF COALESCE((v_whole->>'do_not_contact')::boolean, false) THEN
          UPDATE public.contacts ct SET do_not_contact = true, updated_at = now()
           WHERE ct.id::text = v_whole->>'id' AND ct.organization_id = p_organization_id
             AND ct.do_not_contact IS DISTINCT FROM true;
        END IF;
      EXCEPTION
        WHEN serialization_failure OR deadlock_detected OR lock_not_available OR query_canceled THEN
          RAISE;
        WHEN OTHERS THEN
          v_fault := v_fault || ':opt_out';
      END;
      v_refused := v_refused || jsonb_build_object('id', v_whole->>'id', 'columns', '[]'::jsonb, 'reason', v_fault);
    END IF;
  END LOOP;

  FOR v IN SELECT value FROM jsonb_array_elements(v_taken) LOOP
    v_whole := v->'row';
    v_left := '{}'::text[];
    FOR v_column IN SELECT jsonb_array_elements_text(v->'columns') LOOP
      BEGIN
        UPDATE public.contacts ct
           -- as above: a blank email keeps what is there, a blank LinkedIn address is none
           SET email = CASE WHEN v_column = 'email' AND NULLIF(btrim(v_whole->>'email'), '') IS NOT NULL
                            THEN lower(btrim(v_whole->>'email')) ELSE ct.email END,
               linkedin_url = CASE WHEN v_column = 'linkedin_url' AND v_whole ? 'linkedin_url'
                                   THEN NULLIF(v_whole->>'linkedin_url', '') ELSE ct.linkedin_url END
         WHERE ct.id = (v_whole->>'id')::uuid AND ct.organization_id = p_organization_id;
      EXCEPTION
        WHEN serialization_failure OR deadlock_detected OR lock_not_available OR query_canceled THEN
          RAISE;
        WHEN OTHERS THEN
          v_left := v_left || v_column;
      END;
    END LOOP;
    IF cardinality(v_left) > 0 THEN
      v_refused := v_refused || jsonb_build_object('id', v_whole->>'id', 'columns', to_jsonb(v_left), 'reason', 'taken');
    END IF;
  END LOOP;
  RETURN jsonb_build_object('updated', v_count, 'refused', v_refused);
END;
$$;

-- 7. Opt-outs to the remote, the sweep and the outbox -----------------------------------------------------------------------
ALTER TABLE public.crm_external_ids ADD COLUMN IF NOT EXISTS opt_out_pushed_at timestamptz;
COMMENT ON COLUMN public.crm_external_ids.opt_out_pushed_at IS
  'Person links: when the remote record was last known to hold the opt-out (do_not_contact map). NULL on an opted-out contact: the sweep queues it, whatever a pull wrote in between. The engine writes it.';

-- 505's function. Opt-outs come first and by their own condition (a pull that moves last_pulled_at does not hide one), but never
-- take more than half of the places: what else changed is not starved by them. One that was pushed or tried in the last day, with
-- nothing written since on the contact or the link, waits the day (a connector that never sends the field stamps nothing). A
-- record whose last push failed after its last change is left out (an opt-out is tried again after a day); at most p_limit rows
-- (1,000) in all.
CREATE OR REPLACE FUNCTION public.crm_outbox_sweep(
  p_organization_id text,
  p_connection_id   uuid,
  p_limit           integer DEFAULT 1000
) RETURNS jsonb
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = public, pg_temp
AS $$
DECLARE
  v_conn public.crm_connections := public.crm_connection_of(p_organization_id, p_connection_id);
  v_limit integer := LEAST(GREATEST(COALESCE(p_limit, 1000), 1), 1000);
  v_rows jsonb;
BEGIN
  IF v_conn.status <> 'active' OR NOT public.crm_provider_is_crm(v_conn.provider) THEN
    RETURN jsonb_build_object('added', 0, 'dropped', 0, 'job_queued', false);
  END IF;
  WITH opted AS (
    SELECT x.sellton_id, min(x.id) AS at
      FROM public.crm_external_ids x
      JOIN public.contacts ct ON ct.id = x.sellton_id AND ct.organization_id = p_organization_id
     WHERE x.connection_id = p_connection_id AND x.organization_id = p_organization_id AND x.object = 'person'
       AND x.tombstoned_at IS NULL AND x.remote_deleted_at IS NULL AND x.opt_out_pushed_at IS NULL
       AND (ct.do_not_contact OR ct.unsubscribed_at IS NOT NULL)
       -- D34: only when the admin named the remote's field
       AND EXISTS (SELECT 1 FROM public.crm_field_maps f
                    WHERE f.connection_id = p_connection_id AND f.object = 'person' AND f.map_kind = 'do_not_contact'
                      AND f.remote_key IS NOT NULL)
       AND NOT EXISTS (SELECT 1 FROM public.crm_sync_outbox o
                        WHERE o.connection_id = p_connection_id AND o.object = 'person' AND o.sellton_id = x.sellton_id
                          AND (o.status IN ('waiting', 'in_flight')
                               OR (o.status = 'failed' AND o.finished_at > now() - interval '1 day')
                               OR (o.status = 'done' AND o.finished_at > now() - interval '1 day'
                                   AND o.finished_at >= GREATEST(ct.updated_at, x.updated_at))))
     GROUP BY x.sellton_id
     ORDER BY min(x.id)
     LIMIT (v_limit + 1) / 2
  ), changed AS (
    SELECT x.object, x.sellton_id, min(r.updated_at) AS updated_at
      FROM public.crm_external_ids x
      JOIN LATERAL (
        SELECT d.updated_at FROM public.deals d
         WHERE x.object = 'deal' AND d.id = x.sellton_id AND d.organization_id = p_organization_id
        UNION ALL
        SELECT c.updated_at FROM public.companies c
         WHERE x.object = 'company' AND c.id = x.sellton_id AND c.organization_id = p_organization_id
        UNION ALL
        SELECT ct.updated_at FROM public.contacts ct
         WHERE x.object = 'person' AND ct.id = x.sellton_id AND ct.organization_id = p_organization_id
      ) r ON true
     WHERE x.connection_id = p_connection_id AND x.organization_id = p_organization_id
       AND x.object IN ('deal', 'company', 'person')
       AND x.tombstoned_at IS NULL AND x.remote_deleted_at IS NULL
       AND r.updated_at > GREATEST(x.created_at, COALESCE(x.last_pulled_at, x.created_at),
                                   COALESCE(x.last_pushed_at, x.created_at)) + interval '1 minute'
       AND NOT EXISTS (SELECT 1 FROM public.crm_sync_outbox o
                        WHERE o.connection_id = p_connection_id AND o.object = x.object
                          AND o.sellton_id = x.sellton_id
                          AND (o.status IN ('waiting', 'in_flight')
                               OR (o.status = 'failed' AND o.finished_at >= r.updated_at)))
     GROUP BY x.object, x.sellton_id
     ORDER BY min(r.updated_at)
     LIMIT v_limit
  ), unlinked AS (
    -- D21: a deal made in Sellton (by a person or by a reply) in the connection's push pipeline, not yet linked
    SELECT 'deal'::text AS object, d.id AS sellton_id, d.created_at
      FROM public.deals d
     WHERE d.organization_id = p_organization_id
       AND d.pipeline_id::text = v_conn.settings->>'push_pipeline_id'
       AND d.source_kind IS DISTINCT FROM 'crm_sync'
       AND d.created_at > v_conn.created_at
       AND NOT EXISTS (SELECT 1 FROM public.crm_external_ids x
                        WHERE x.organization_id = p_organization_id AND x.object = 'deal' AND x.sellton_id = d.id
                          AND x.connection_id = p_connection_id)
       AND NOT EXISTS (SELECT 1 FROM public.crm_sync_outbox o
                        WHERE o.connection_id = p_connection_id AND o.object = 'deal' AND o.sellton_id = d.id
                          AND o.status IN ('waiting', 'in_flight', 'failed'))
     ORDER BY d.created_at
     LIMIT v_limit
  ), queued AS (
    SELECT 0 AS part, row_number() OVER (ORDER BY op.at) AS n, 'person'::text AS object, op.sellton_id,
           'update'::text AS operation
      FROM opted op
    UNION ALL
    SELECT 1, row_number() OVER (ORDER BY ch.updated_at), ch.object, ch.sellton_id, 'update' FROM changed ch
     WHERE NOT (ch.object = 'person' AND ch.sellton_id IN (SELECT op.sellton_id FROM opted op))
    UNION ALL
    SELECT 1, row_number() OVER (ORDER BY u.created_at), u.object, u.sellton_id, 'create' FROM unlinked u
  )
  SELECT COALESCE(jsonb_agg(z.row), '[]'::jsonb) INTO v_rows FROM (
    SELECT jsonb_build_object('object', q.object, 'sellton_id', q.sellton_id, 'operation', q.operation) AS row
      FROM queued q ORDER BY q.part, q.n, q.operation LIMIT v_limit
  ) z;
  IF jsonb_array_length(v_rows) = 0 THEN
    RETURN jsonb_build_object('added', 0, 'dropped', 0, 'job_queued', false);
  END IF;
  RETURN public.crm_outbox_add(p_organization_id, p_connection_id, v_rows);
END;
$$;

-- 502's function; a push stamps every live link of its record (a duplicate's second link, else the sweep takes it every
-- hour), and count false is a wait that is no attempt (a parent that is still on its way).
CREATE OR REPLACE FUNCTION public.crm_outbox_finish(
  p_organization_id text,
  p_connection_id   uuid,
  p_rows            jsonb
) RETURNS jsonb
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = public, pg_temp
AS $$
DECLARE
  r jsonb;
  o public.crm_sync_outbox;
  v_done integer := 0; v_retried integer := 0; v_failed integer := 0; v_folded integer := 0;
  v_twin bigint;
  v_wait interval;
  v_try integer;
BEGIN
  PERFORM public.crm_connection_of(p_organization_id, p_connection_id);
  IF p_rows IS NULL OR jsonb_typeof(p_rows) <> 'array' OR jsonb_array_length(p_rows) > 1000 THEN
    RAISE EXCEPTION 'crm_outbox_finish: rows must be an array of at most 1000' USING ERRCODE = '22023';
  END IF;
  FOR r IN SELECT value FROM jsonb_array_elements(p_rows) LOOP
    SELECT * INTO o FROM public.crm_sync_outbox x
     WHERE x.id = (r->>'id')::bigint AND x.connection_id = p_connection_id
       AND x.organization_id = p_organization_id AND x.status = 'in_flight'
     FOR UPDATE;
    CONTINUE WHEN o.id IS NULL;

    IF COALESCE((r->>'ok')::boolean, false) THEN
      UPDATE public.crm_sync_outbox x
         SET status = 'done', remote_id = NULLIF(r->>'remote_id', ''), pushed_hash = NULLIF(r->>'pushed_hash', ''),
             error_code = NULL, error_text = NULL, in_flight_until = NULL, finished_at = now(), updated_at = now()
       WHERE x.id = o.id;
      IF NULLIF(r->>'remote_id', '') IS NOT NULL THEN
        INSERT INTO public.crm_external_ids AS l (organization_id, connection_id, object, sellton_id, remote_id,
                                                   field_hash, last_pushed_at)
        VALUES (p_organization_id, p_connection_id, o.object, o.sellton_id, r->>'remote_id',
                NULLIF(r->>'pushed_hash', ''), now())
        ON CONFLICT (connection_id, object, remote_id) DO UPDATE
           SET field_hash = COALESCE(EXCLUDED.field_hash, l.field_hash), last_pushed_at = now(), updated_at = now();
        UPDATE public.crm_external_ids l SET last_pushed_at = now(), updated_at = now()
         WHERE l.connection_id = p_connection_id AND l.organization_id = p_organization_id AND l.object = o.object
           AND l.sellton_id = o.sellton_id AND l.remote_id <> r->>'remote_id'
           AND l.tombstoned_at IS NULL AND l.remote_deleted_at IS NULL;
      END IF;
      v_done := v_done + 1;
    ELSE
      v_try := CASE WHEN r->>'count' = 'false' THEN 0 ELSE 1 END;
      SELECT w.id INTO v_twin FROM public.crm_sync_outbox w
       WHERE w.connection_id = o.connection_id AND w.object = o.object AND w.sellton_id = o.sellton_id
         AND w.status = 'waiting';
      IF v_try = 1 AND o.attempts + 1 > 3 THEN
        UPDATE public.crm_sync_outbox x
           SET status = 'failed', attempts = o.attempts + 1, error_code = left(r->>'error_code', 100),
               error_text = left(r->>'error_text', 300), in_flight_until = NULL, finished_at = now(), updated_at = now()
         WHERE x.id = o.id;
        INSERT INTO public.crm_sync_issues (organization_id, connection_id, object, remote_id, kind, reason, sellton_id)
        VALUES (p_organization_id, p_connection_id, o.object, o.remote_id, 'push_failed',
                left(COALESCE(r->>'error_code', 'failed'), 300), o.sellton_id);
        v_failed := v_failed + 1;
      ELSIF v_twin IS NOT NULL THEN
        -- a newer change of the record waits: this row's fields go into it
        UPDATE public.crm_sync_outbox w
           SET fields = ARRAY(SELECT DISTINCT f FROM unnest(w.fields || o.fields) f ORDER BY f),
               operation = CASE WHEN o.operation = 'create' THEN 'create' ELSE w.operation END,
               attempts = GREATEST(w.attempts, o.attempts + v_try), updated_at = now()
         WHERE w.id = v_twin;
        UPDATE public.crm_sync_outbox x
           SET status = 'done', error_code = 'folded', in_flight_until = NULL, finished_at = now(), updated_at = now()
         WHERE x.id = o.id;
        v_folded := v_folded + 1;
      ELSE
        v_wait := COALESCE(make_interval(secs => NULLIF(r->>'retry_after_seconds', '')::numeric),
                           CASE o.attempts WHEN 0 THEN interval '1 minute' WHEN 1 THEN interval '5 minutes'
                                ELSE interval '30 minutes' END);
        UPDATE public.crm_sync_outbox x
           SET status = 'waiting', attempts = o.attempts + v_try, run_after = now() + v_wait,
               error_code = left(r->>'error_code', 100), error_text = left(r->>'error_text', 300),
               in_flight_until = NULL, updated_at = now()
         WHERE x.id = o.id;
        v_retried := v_retried + 1;
      END IF;
    END IF;
  END LOOP;
  RETURN jsonb_build_object('done', v_done, 'retried', v_retried, 'failed', v_failed, 'folded', v_folded);
END;
$$;

-- 8. Creates that may have been made, skipped records, the Do Not Contact map -------------------------------------------------
-- One row while a create of a record is under way: written before the remote is asked to make it, gone when it is known that
-- it was made (the link is there) or refused. One that is still there at the next try says "it may exist there".
CREATE TABLE IF NOT EXISTS public.crm_create_attempts (
  organization_id text NOT NULL REFERENCES public.organization(id) ON DELETE CASCADE,
  connection_id   uuid NOT NULL REFERENCES public.crm_connections(id) ON DELETE CASCADE,
  object          text NOT NULL CHECK (object IN ('company', 'person', 'deal', 'activity', 'note')),
  sellton_id      uuid NOT NULL,
  started_at      timestamptz NOT NULL DEFAULT now(),
  PRIMARY KEY (connection_id, object, sellton_id)
);
ALTER TABLE public.crm_create_attempts ENABLE ROW LEVEL SECURITY;
REVOKE ALL ON public.crm_create_attempts FROM PUBLIC, anon, authenticated;
GRANT SELECT, INSERT, UPDATE, DELETE ON public.crm_create_attempts TO service_role;
COMMENT ON TABLE public.crm_create_attempts IS
  'A create of this Sellton record was sent to the remote (or was about to be) and its end is not known. The engine asks the remote before it makes the record again.';

-- The start of an earlier create whose end is not known; NULL when there is none (then this one is noted).
CREATE OR REPLACE FUNCTION public.crm_create_started(
  p_organization_id text,
  p_connection_id   uuid,
  p_object          text,
  p_sellton_id      uuid
) RETURNS timestamptz
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = public, pg_temp
AS $$
DECLARE
  v_started timestamptz;
BEGIN
  PERFORM public.crm_connection_of(p_organization_id, p_connection_id);
  INSERT INTO public.crm_create_attempts (organization_id, connection_id, object, sellton_id, started_at)
  VALUES (p_organization_id, p_connection_id, p_object, p_sellton_id, clock_timestamp())
  ON CONFLICT (connection_id, object, sellton_id) DO NOTHING;
  IF FOUND THEN
    RETURN NULL;
  END IF;
  SELECT a.started_at INTO v_started FROM public.crm_create_attempts a
   WHERE a.connection_id = p_connection_id AND a.object = p_object AND a.sellton_id = p_sellton_id;
  RETURN v_started;
END;
$$;

CREATE OR REPLACE FUNCTION public.crm_create_ended(
  p_organization_id text,
  p_connection_id   uuid,
  p_object          text,
  p_sellton_id      uuid
) RETURNS boolean
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = public, pg_temp
AS $$
BEGIN
  PERFORM public.crm_connection_of(p_organization_id, p_connection_id);
  DELETE FROM public.crm_create_attempts a
   WHERE a.connection_id = p_connection_id AND a.object = p_object AND a.sellton_id = p_sellton_id;
  RETURN FOUND;
END;
$$;

-- The newest staged row of each record of p_object that was skipped for a reason that may pass (a momentary refusal, a parent
-- that was missing, another open deal in the way, lines the remote did not answer for surely), due again: 50 minutes after the
-- first skip, then twice as long each time, at most a day, at most 30 times for one state of the record (its hash; 506 skip_tries,
-- which the purge keeps). A newer row ends the skip, but for one that says nothing about it: only the opt-out was read, an older
-- read, or, of a person whose company is waited for, the person read again as they were. The issue each skip wrote stays until
-- a person resolves it. A line whose payload was cut (14 days) names no deal any more.
CREATE INDEX IF NOT EXISTS idx_crm_sync_records_skipped
  ON public.crm_sync_records (connection_id, object, remote_id, id DESC) WHERE skip_reason IS NOT NULL;

CREATE OR REPLACE FUNCTION public.crm_skipped_to_retry(
  p_organization_id text,
  p_connection_id   uuid,
  p_object          text,
  p_limit           integer
) RETURNS TABLE (id bigint, remote_id text, skip_reason text, tries integer, deal_remote_id text, raw_hash text)
LANGUAGE plpgsql
STABLE
SECURITY DEFINER
SET search_path = public, pg_temp
AS $$
#variable_conflict use_column
BEGIN
  PERFORM public.crm_connection_of(p_organization_id, p_connection_id);
  RETURN QUERY
  WITH newest AS MATERIALIZED (   -- the newest skip of every record, whatever it was for
    SELECT DISTINCT ON (s.remote_id) s.id, s.remote_id, s.skip_reason, s.raw_hash, s.resolved_at, s.created_at
      FROM public.crm_sync_records s
     WHERE s.connection_id = p_connection_id AND s.organization_id = p_organization_id AND s.object = p_object
       AND s.skip_reason IS NOT NULL AND s.skip_reason NOT IN ('older_read', 'not_linked')
     ORDER BY s.remote_id, s.id DESC
  ), open_skips AS MATERIALIZED (
    SELECT s.* FROM newest s
     WHERE s.resolved_at IS NOT NULL AND s.created_at <= now() - interval '50 minutes'
       AND (s.skip_reason LIKE 'refused:%' OR s.skip_reason IN (
             'not_stored', 'insert_failed', 'company_not_found', 'pipeline_not_found', 'stage_not_in_pipeline',
             'deal_not_found', 'open_deal_in_pipeline', 'company_pending', 'lines_not_sure'))
       AND NOT EXISTS (
         SELECT 1 FROM public.crm_sync_records n
          WHERE n.connection_id = p_connection_id AND n.object = p_object AND n.remote_id = s.remote_id AND n.id > s.id
            AND NOT COALESCE(n.payload->>'opt_out_only' = 'true', false)
            AND NOT COALESCE(n.outcome = 'unchanged' AND n.skip_reason = 'older_read', false)
            AND NOT COALESCE(
              s.skip_reason = 'company_pending' AND n.outcome = 'unchanged' AND n.skip_reason IS NULL
              AND (n.raw_hash = s.raw_hash OR EXISTS (
                SELECT 1 FROM public.crm_sync_records m
                 WHERE m.connection_id = p_connection_id AND m.object = p_object AND m.remote_id = s.remote_id
                   AND m.id > s.id AND m.id < n.id AND m.raw_hash = n.raw_hash
                   AND m.payload->>'opt_out_only' = 'true')), false))
  ), counted AS (
    SELECT o.*, (SELECT COALESCE(max(t.skip_tries), 0) FROM public.crm_sync_records t
                  WHERE t.connection_id = p_connection_id AND t.object = p_object AND t.remote_id = o.remote_id
                    AND t.id <= o.id AND t.raw_hash IS NOT DISTINCT FROM o.raw_hash) AS tries
      FROM open_skips o
  )
  SELECT q.id, q.remote_id, q.skip_reason, q.tries, r.payload->>'deal_remote_id', q.raw_hash
    FROM counted q
    JOIN public.crm_sync_records r ON r.id = q.id
   WHERE q.tries < 30
     AND q.created_at <= now() - LEAST(interval '50 minutes' * power(2, LEAST(q.tries, 6)), interval '23 hours')
     AND (p_object <> 'deal_line' OR r.payload IS NOT NULL)
   ORDER BY q.id
   LIMIT LEAST(GREATEST(COALESCE(p_limit, 200), 1), 1000);
END;
$$;

-- 501's function: a Do Not Contact map of a field with options needs the option that means it (else the option "No" is an
-- opt-out, or the opted-out ones are none). Known once the metadata was read.
CREATE OR REPLACE FUNCTION public.crm_set_field_maps(
  p_organization_id text,
  p_connection_id   uuid,
  p_map_kind        text,
  p_rows            jsonb,
  p_actor_user_id   text
) RETURNS integer
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = public, pg_temp
AS $$
DECLARE
  n integer;
  v_before text[];
  v_after text[];
BEGIN
  PERFORM public.crm_connection_of(p_organization_id, p_connection_id);
  IF p_rows IS NULL OR jsonb_typeof(p_rows) <> 'array' OR jsonb_array_length(p_rows) > 1000 THEN
    RAISE EXCEPTION 'crm_set_field_maps: rows must be an array of at most 1000' USING ERRCODE = '22023';
  END IF;
  IF p_map_kind = 'do_not_contact' AND EXISTS (
    SELECT 1 FROM jsonb_array_elements(p_rows) r
      JOIN public.crm_connections c ON c.id = p_connection_id
     CROSS JOIN LATERAL jsonb_array_elements(
       CASE WHEN jsonb_typeof(c.remote_metadata->'fields'->(r->>'object')) = 'array'
            THEN c.remote_metadata->'fields'->(r->>'object') ELSE '[]'::jsonb END) f
     WHERE NULLIF(r->>'remote_value', '') IS NULL AND f->>'key' = r->>'remote_key'
       AND jsonb_typeof(f->'options') = 'array' AND jsonb_array_length(f->'options') > 0) THEN
    RAISE EXCEPTION 'crm_set_field_maps: this field has options, name the one that means Do Not Contact'
      USING ERRCODE = '22023', DETAIL = 'option_required';
  END IF;
  SELECT array_agg(jsonb_build_array(m.object, m.remote_key, m.remote_value)::text ORDER BY m.object, m.remote_key, m.remote_value)
    INTO v_before FROM public.crm_field_maps m
   WHERE m.connection_id = p_connection_id AND m.organization_id = p_organization_id AND m.map_kind = p_map_kind;
  DELETE FROM public.crm_field_maps m
   WHERE m.connection_id = p_connection_id AND m.organization_id = p_organization_id AND m.map_kind = p_map_kind;
  INSERT INTO public.crm_field_maps (organization_id, connection_id, object, map_kind, remote_key, remote_value,
                                     sellton_key, direction, wins, created_by)
  SELECT p_organization_id, p_connection_id, r->>'object', p_map_kind, r->>'remote_key',
         NULLIF(r->>'remote_value', ''), NULLIF(r->>'sellton_key', ''), COALESCE(NULLIF(r->>'direction', ''), 'pull'),
         COALESCE(NULLIF(r->>'wins', ''), 'remote'), NULLIF(btrim(p_actor_user_id), '')
    FROM jsonb_array_elements(p_rows) r;
  GET DIAGNOSTICS n = ROW_COUNT;
  SELECT array_agg(jsonb_build_array(m.object, m.remote_key, m.remote_value)::text ORDER BY m.object, m.remote_key, m.remote_value)
    INTO v_after FROM public.crm_field_maps m
   WHERE m.connection_id = p_connection_id AND m.organization_id = p_organization_id AND m.map_kind = p_map_kind;
  IF p_map_kind = 'do_not_contact' AND v_before IS DISTINCT FROM v_after THEN
    -- another field, or another option: what the remote holds of the opt-outs is not known any more (saved as it was, it is)
    UPDATE public.crm_external_ids x SET opt_out_pushed_at = NULL
     WHERE x.connection_id = p_connection_id AND x.organization_id = p_organization_id AND x.object = 'person'
       AND x.opt_out_pushed_at IS NOT NULL;
  END IF;
  RETURN n;
END;
$$;

-- Rights: service role only -------------------------------------------------------------------------------------------------
DO $$
DECLARE
  f text;
BEGIN
  FOREACH f IN ARRAY ARRAY[
    'public.crm_token_lease(text, uuid, integer)',
    'public.crm_token_release(text, uuid, timestamptz)',
    'public.crm_set_connection_tokens(text, uuid, text, text, timestamptz, jsonb, timestamptz, text)',
    'public.crm_set_needs_reconnect(text, uuid, text, text, timestamptz)',
    'public.crm_set_connection_secret(text, uuid, text, timestamptz)',
    'public.crm_enqueue_job(text, text, jsonb, text, timestamptz)',
    'public.crm_update_contacts(text, jsonb)',
    'public.crm_outbox_sweep(text, uuid, integer)',
    'public.crm_outbox_finish(text, uuid, jsonb)',
    'public.crm_create_started(text, uuid, text, uuid)',
    'public.crm_create_ended(text, uuid, text, uuid)',
    'public.crm_skipped_to_retry(text, uuid, text, integer)',
    'public.crm_set_field_maps(text, uuid, text, jsonb, text)',
    'public.crm_wake_for_budget()',
    'public.crm_budget_spend(text, uuid, date, integer, integer, integer, jsonb)',
    'public.crm_budget_spend(text, uuid, date, integer, integer, integer, jsonb, numeric, numeric)',
    'public.crm_claim_jobs(timestamptz, integer, integer, text[])',
    'public.crm_claim_jobs(timestamptz, integer, integer, text[], integer)'
  ] LOOP
    EXECUTE format('REVOKE ALL ON FUNCTION %s FROM PUBLIC, anon, authenticated', f);
    EXECUTE format('GRANT EXECUTE ON FUNCTION %s TO service_role', f);
  END LOOP;
END;
$$;

-- Last: the lock on crm_connections.
DROP TRIGGER IF EXISTS trg_crm_wake_for_budget ON public.crm_connections;
CREATE TRIGGER trg_crm_wake_for_budget
  AFTER UPDATE OF settings ON public.crm_connections
  FOR EACH ROW
  WHEN (OLD.settings->'day_budget_override' IS DISTINCT FROM NEW.settings->'day_budget_override')
  EXECUTE FUNCTION public.crm_wake_for_budget();

NOTIFY pgrst, 'reload schema';
