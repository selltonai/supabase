-- Reverses 507: 480's and 501's function bodies come back; the new functions, forms, columns and the index go. Associations
-- that were still to be made are lost with their column (the records themselves stay linked); a stored refresh token stays.
SET LOCAL lock_timeout = '10s';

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

CREATE OR REPLACE FUNCTION public.crm_budget_spend(
  p_organization_id  text,
  p_connection_id    uuid,
  p_day              date,
  p_units            integer,
  p_remote_budget    integer DEFAULT NULL,
  p_remote_remaining integer DEFAULT NULL,
  p_headers          jsonb DEFAULT NULL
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
            OR (v_budget IS NOT NULL AND v_row.units_spent * 2 >= v_budget)
            OR (v_budget IS NOT NULL AND v_row.remote_day_remaining IS NOT NULL
                AND v_row.remote_day_remaining * 4 < v_budget);
  IF v_stop AND v_row.stopped_at IS NULL THEN
    UPDATE public.crm_api_budget b SET stopped_at = now() WHERE b.connection_id = p_connection_id AND b.day = p_day;
  END IF;
  units_spent := v_row.units_spent; day_budget := v_budget; day_remaining := v_row.remote_day_remaining;
  stop := v_stop;
  RETURN NEXT;
END;
$$;

DROP FUNCTION IF EXISTS public.crm_claim_jobs(timestamptz, integer, integer, text[], integer);
DROP FUNCTION IF EXISTS public.crm_budget_spend(text, uuid, date, integer, integer, integer, jsonb, numeric, numeric);
DROP FUNCTION IF EXISTS public.crm_set_needs_reconnect(text, uuid, text, text);
DROP FUNCTION IF EXISTS public.crm_set_connection_tokens(text, uuid, text, text, timestamptz, jsonb, timestamptz);
DROP FUNCTION IF EXISTS public.crm_token_release(text, uuid, timestamptz);
DROP FUNCTION IF EXISTS public.crm_token_lease(text, uuid, integer);
DROP INDEX IF EXISTS public.idx_crm_jobs_waiting_org_kind_run_after;

COMMENT ON COLUMN public.crm_connections.refresh_token_ciphertext IS NULL;
ALTER TABLE public.crm_connections DROP COLUMN IF EXISTS refresh_locked_until;
ALTER TABLE public.crm_external_ids DROP CONSTRAINT IF EXISTS crm_external_ids_pending_associations_check;
ALTER TABLE public.crm_external_ids DROP COLUMN IF EXISTS pending_associations;

DO $$
DECLARE
  f text;
BEGIN
  FOREACH f IN ARRAY ARRAY[
    'public.crm_budget_spend(text, uuid, date, integer, integer, integer, jsonb)',
    'public.crm_claim_jobs(timestamptz, integer, integer, text[])'
  ] LOOP
    EXECUTE format('REVOKE ALL ON FUNCTION %s FROM PUBLIC, anon, authenticated', f);
    EXECUTE format('GRANT EXECUTE ON FUNCTION %s TO service_role', f);
  END LOOP;
END;
$$;
