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
--                 limited to 2. The oldest due job of every workspace and kind is looked at: 480 cut the list before it
--                 took one per kind, so one workspace with many old jobs of one kind hid all others.
-- Projects:  selltonai-database/supabase (owner); selltonai-modal sellton_api/services/crm_connect (push.py,
--            credentials.py, store.py, runner.py); selltonai api/crm-connect (an OAuth connect route, not built).
-- Contract:  Additive. Two columns, one index, four new functions and two new forms, two functions replaced (480 crm_claim_jobs, 501
--            crm_budget_spend) that now call the new form. A call that worked before works. The new forms have no
--            defaults, so no call fits two functions. docs/CONTRACT_CRM.md 8 and 9.9.
-- Depends:   480, 481, 482, 501, 505.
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
-- run out and nobody took it; false and nothing changed otherwise. A NULL refresh token keeps the one there is. Without
-- (the connect route, after crm_connect): both tokens, the connection is active again and a renewal under way loses its
-- lease. p_settings: the adapter's own keys; an admin's keys are never changed by it.
CREATE OR REPLACE FUNCTION public.crm_set_connection_tokens(
  p_organization_id          text,
  p_connection_id            uuid,
  p_secret_ciphertext        text,
  p_refresh_token_ciphertext text,
  p_secret_expires_at        timestamptz,
  p_settings                 jsonb,
  p_lease                    timestamptz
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
         settings = c.settings || (COALESCE(p_settings, '{}'::jsonb) - public.crm_connection_admin_keys()),
         status = 'active', last_error = NULL, refresh_locked_until = NULL, updated_at = now()
   WHERE c.id = p_connection_id AND c.organization_id = p_organization_id AND c.auth_type = 'oauth'
     AND CASE WHEN p_lease IS NULL THEN c.status <> 'disconnected'
              ELSE c.status = 'active' AND c.refresh_locked_until = p_lease END;
  RETURN FOUND;
END;
$$;

-- The remote refused to renew the sign-in: an admin must connect again. Only while the stored token is the one the caller
-- used (sha256 hex of the sealed text), so a sign-in made in between is never undone.
CREATE OR REPLACE FUNCTION public.crm_set_needs_reconnect(
  p_organization_id text,
  p_connection_id   uuid,
  p_reason          text,
  p_seen_sha256     text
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
     AND c.status = 'active' AND c.auth_type = 'oauth'
     AND encode(sha256(convert_to(c.secret_ciphertext, 'UTF8')), 'hex') IS NOT DISTINCT FROM p_seen_sha256;
  RETURN FOUND;
END;
$$;

-- 3. The budget's shares are the caller's -----------------------------------------------------------------------------------
-- 501's function with the two shares (a NULL share stops nothing): stop when Sellton spent p_stop_spent_share of the day's
-- budget, or when less than p_stop_remaining_share of it is left. A stopped day stays stopped.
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
         remote_day_remaining = COALESCE(EXCLUDED.remote_day_remaining, b.remote_day_remaining),
         headers_seen = CASE WHEN p_headers IS NULL THEN b.headers_seen ELSE p_headers END,
         updated_at = now()
  RETURNING * INTO v_row;

  v_budget := COALESCE(v_row.remote_day_budget,
                       CASE WHEN jsonb_typeof(v_conn.settings->'day_budget_override') = 'number'
                            THEN (v_conn.settings->>'day_budget_override')::integer END);
  v_stop := v_row.stopped_at IS NOT NULL
            OR COALESCE(v_budget IS NOT NULL AND v_row.units_spent >= v_budget * p_stop_spent_share, false)
            OR COALESCE(v_budget IS NOT NULL AND v_row.remote_day_remaining IS NOT NULL
                AND v_row.remote_day_remaining < v_budget * p_stop_remaining_share, false);
  IF v_stop AND v_row.stopped_at IS NULL THEN
    UPDATE public.crm_api_budget b SET stopped_at = now() WHERE b.connection_id = p_connection_id AND b.day = p_day;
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

-- 4. The claim is fair ------------------------------------------------------------------------------------------------------
CREATE INDEX IF NOT EXISTS idx_crm_jobs_waiting_org_kind_run_after
  ON public.crm_jobs (organization_id, kind, run_after) WHERE status = 'waiting';

-- The oldest due job of each workspace and kind that has none running, oldest first; of one workspace at most p_max_per_org
-- at once, its running ones (a live lock, any kind) counted. The workspaces and kinds that wait are found by steps through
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
    SELECT l.organization_id, count(*) AS jobs FROM live l GROUP BY l.organization_id
  ), stale AS MATERIALIZED (
    SELECT DISTINCT ON (s.organization_id, s.kind) s.id, s.organization_id, s.kind, s.run_after
      FROM public.crm_jobs s
     WHERE s.status = 'running' AND s.locked_until < p_now AND (p_kinds IS NULL OR s.kind = ANY (p_kinds))
       AND NOT EXISTS (SELECT 1 FROM live l WHERE l.organization_id = s.organization_id AND l.kind = s.kind)
     ORDER BY s.organization_id, s.kind, s.run_after, s.id
  ), candidates AS (
    -- a stale running job of the workspace and kind is taken back before a waiting one starts, so the two never
    -- run side by side
    SELECT s.id, s.organization_id, s.run_after FROM stale s
    UNION ALL
    SELECT o.id, p.organization_id, o.run_after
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
    SELECT c.id, c.run_after, c.organization_id,
           row_number() OVER (PARTITION BY c.organization_id ORDER BY c.run_after, c.id) AS place
      FROM candidates c
  ), picked AS MATERIALIZED (
    SELECT p.id FROM placed p LEFT JOIN busy b ON b.organization_id = p.organization_id
     WHERE p.place + COALESCE(b.jobs, 0) <= v_max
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

-- Rights: service role only -------------------------------------------------------------------------------------------------
DO $$
DECLARE
  f text;
BEGIN
  FOREACH f IN ARRAY ARRAY[
    'public.crm_token_lease(text, uuid, integer)',
    'public.crm_token_release(text, uuid, timestamptz)',
    'public.crm_set_connection_tokens(text, uuid, text, text, timestamptz, jsonb, timestamptz)',
    'public.crm_set_needs_reconnect(text, uuid, text, text)',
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
