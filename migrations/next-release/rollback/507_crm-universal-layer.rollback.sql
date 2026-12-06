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
DROP FUNCTION IF EXISTS public.crm_set_needs_reconnect(text, uuid, text, text, timestamptz);
DROP FUNCTION IF EXISTS public.crm_set_connection_tokens(text, uuid, text, text, timestamptz, jsonb, timestamptz, text);
DROP FUNCTION IF EXISTS public.crm_token_release(text, uuid, timestamptz);
DROP FUNCTION IF EXISTS public.crm_token_lease(text, uuid, integer);
DROP TRIGGER IF EXISTS trg_crm_wake_for_budget ON public.crm_connections;
DROP FUNCTION IF EXISTS public.crm_wake_for_budget();
DROP FUNCTION IF EXISTS public.crm_skipped_to_retry(text, uuid, text, integer);
DROP FUNCTION IF EXISTS public.crm_create_ended(text, uuid, text, uuid);
DROP FUNCTION IF EXISTS public.crm_create_started(text, uuid, text, uuid);
DROP TABLE IF EXISTS public.crm_create_attempts;
DROP INDEX IF EXISTS public.idx_crm_sync_records_skipped;
DROP INDEX IF EXISTS public.idx_crm_jobs_waiting_org_kind_run_after;

-- 480's, 501's, 502's and 505's bodies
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
         status = 'active', last_error = NULL, updated_at = now()
   WHERE c.id = p_connection_id;
END;
$$;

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
BEGIN
  PERFORM public.crm_connection_of(p_organization_id, p_connection_id);
  IF p_rows IS NULL OR jsonb_typeof(p_rows) <> 'array' OR jsonb_array_length(p_rows) > 1000 THEN
    RAISE EXCEPTION 'crm_set_field_maps: rows must be an array of at most 1000' USING ERRCODE = '22023';
  END IF;
  DELETE FROM public.crm_field_maps m
   WHERE m.connection_id = p_connection_id AND m.organization_id = p_organization_id AND m.map_kind = p_map_kind;
  INSERT INTO public.crm_field_maps (organization_id, connection_id, object, map_kind, remote_key, remote_value,
                                     sellton_key, direction, wins, created_by)
  SELECT p_organization_id, p_connection_id, r->>'object', p_map_kind, r->>'remote_key',
         NULLIF(r->>'remote_value', ''), NULLIF(r->>'sellton_key', ''), COALESCE(NULLIF(r->>'direction', ''), 'pull'),
         COALESCE(NULLIF(r->>'wins', ''), 'remote'), NULLIF(btrim(p_actor_user_id), '')
    FROM jsonb_array_elements(p_rows) r;
  GET DIAGNOSTICS n = ROW_COUNT;
  RETURN n;
END;
$$;

CREATE OR REPLACE FUNCTION public.crm_update_contacts(
  p_organization_id text,
  p_rows            jsonb
) RETURNS jsonb
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = public, pg_temp
AS $$
DECLARE
  v_count integer;
BEGIN
  IF p_rows IS NULL OR jsonb_typeof(p_rows) <> 'array' OR jsonb_array_length(p_rows) > 1000 THEN
    RAISE EXCEPTION 'crm_update_contacts: rows must be an array of at most 1000' USING ERRCODE = '22023';
  END IF;

  UPDATE public.contacts ct
     -- name is never written (a 'name' key is ignored); first and last name only fill an empty field
     SET firstname = CASE WHEN NULLIF(btrim(ct.firstname), '') IS NULL
                          THEN COALESCE(NULLIF(btrim(r.v->>'firstname'), ''), ct.firstname) ELSE ct.firstname END,
         lastname = CASE WHEN NULLIF(btrim(ct.lastname), '') IS NULL
                         THEN COALESCE(NULLIF(btrim(r.v->>'lastname'), ''), ct.lastname) ELSE ct.lastname END,
         email = CASE WHEN r.v ? 'email' AND NULLIF(btrim(r.v->>'email'), '') IS NOT NULL
                      THEN lower(btrim(r.v->>'email')) ELSE ct.email END,
         linkedin_url = CASE WHEN r.v ? 'linkedin_url' THEN NULLIF(r.v->>'linkedin_url', '') ELSE ct.linkedin_url END,
         phone = CASE WHEN r.v ? 'phone' THEN NULLIF(r.v->>'phone', '') ELSE ct.phone END,
         headline = CASE WHEN r.v ? 'headline' THEN NULLIF(r.v->>'headline', '') ELSE ct.headline END,
         do_not_contact = ct.do_not_contact OR COALESCE((r.v->>'do_not_contact')::boolean, false),
         -- D31: an owner only fills an empty one
         assigned_to_user_id = CASE WHEN ct.assigned_to_user_id IS NULL
                                    THEN public.crm_member_or_null(p_organization_id, r.v->>'assigned_to_user_id')
                                    ELSE ct.assigned_to_user_id END,
         updated_at = now()
    FROM jsonb_array_elements(p_rows) AS r(v)
   WHERE ct.id = (r.v->>'id')::uuid
     AND ct.organization_id = p_organization_id;
  GET DIAGNOSTICS v_count = ROW_COUNT;
  RETURN jsonb_build_object('updated', v_count);
END;
$$;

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
      END IF;
      v_done := v_done + 1;
    ELSE
      SELECT w.id INTO v_twin FROM public.crm_sync_outbox w
       WHERE w.connection_id = o.connection_id AND w.object = o.object AND w.sellton_id = o.sellton_id
         AND w.status = 'waiting';
      IF o.attempts + 1 > 3 THEN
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
               attempts = GREATEST(w.attempts, o.attempts + 1), updated_at = now()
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
           SET status = 'waiting', attempts = o.attempts + 1, run_after = now() + v_wait,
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
  v_rows jsonb;
BEGIN
  IF v_conn.status <> 'active' OR NOT public.crm_provider_is_crm(v_conn.provider) THEN
    RETURN jsonb_build_object('added', 0, 'dropped', 0, 'job_queued', false);
  END IF;
  WITH changed AS (
    SELECT x.object, x.sellton_id, r.updated_at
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
                          AND o.sellton_id = x.sellton_id AND o.status IN ('waiting', 'in_flight'))
     ORDER BY r.updated_at
     LIMIT LEAST(GREATEST(COALESCE(p_limit, 1000), 1), 1000)
  ), unlinked AS (
    -- D21: a deal made in Sellton (by a person or by a reply) in the connection's push pipeline, not yet linked
    SELECT 'deal'::text AS object, d.id AS sellton_id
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
     LIMIT LEAST(GREATEST(COALESCE(p_limit, 1000), 1), 1000)
  )
  SELECT COALESCE(jsonb_agg(z.row), '[]'::jsonb) INTO v_rows FROM (
    SELECT jsonb_build_object('object', ch.object, 'sellton_id', ch.sellton_id, 'operation', 'update') AS row FROM changed ch
    UNION ALL
    SELECT jsonb_build_object('object', u.object, 'sellton_id', u.sellton_id, 'operation', 'create') FROM unlinked u
  ) z;
  IF jsonb_array_length(v_rows) = 0 THEN
    RETURN jsonb_build_object('added', 0, 'dropped', 0, 'job_queued', false);
  END IF;
  RETURN public.crm_outbox_add(p_organization_id, p_connection_id, v_rows);
END;
$$;


COMMENT ON COLUMN public.crm_connections.refresh_token_ciphertext IS NULL;
ALTER TABLE public.crm_connections DROP COLUMN IF EXISTS refresh_locked_until;
ALTER TABLE public.crm_external_ids DROP CONSTRAINT IF EXISTS crm_external_ids_pending_associations_check;
ALTER TABLE public.crm_external_ids DROP COLUMN IF EXISTS pending_associations;
ALTER TABLE public.crm_external_ids DROP COLUMN IF EXISTS opt_out_pushed_at;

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

NOTIFY pgrst, 'reload schema';
