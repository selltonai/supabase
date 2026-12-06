-- ============================================================
-- Migration: 502_crm-pipedrive-outbox-webhooks-audit
-- Date:      2026-12-02
-- Purpose:   PLAN_SELLTON_CRM_AND_CONNECTORS_A_TO_Z_2026_11_30 sections 7.2, 9.1, 9.8, tasks I-15 and I-16;
--            PLAN_PIPEDRIVE_FULL_SYNC_2026_11_30 D21 to D24, C64; docs/CONTRACT_CRM.md section 9.5. Lane P2's G10, G12
--            to G15, G17 and G18, accepted by the main session 2026-12-02 (PR B of three, on top of 501).
--              1. crm_sync_outbox: one row per Sellton change to push; one waiting row per record (a later change folds
--                 its fields in). crm_outbox_add (callers named in contract 9.5; no trigger on hot tables, G11),
--                 crm_outbox_claim (in_flight = the echo guard's "write in flight" mark), crm_outbox_finish (the link's
--                 hash and push time; back-off 1, 5, 30 minutes, then failed with a push_failed issue at the fourth failure).
--              2. crm_echo_check: which incoming rows are our own write (an in-flight push or an unchanged hash).
--              3. crm_webhook_events with crm_webhook_connection (the receiver's basic-auth check by hash),
--                 crm_set_webhook_credentials, crm_store_webhook_events, crm_claim_webhook_events,
--                 crm_finish_webhook_events. A disconnected connection's events are dropped.
--              4. crm_sync_audit with crm_audit_write and crm_sync_history (C64, "Sync history").
--              5. crm_sync_runs modes push and webhook.
--              6. crm_reconcile_finish (D24: the 2% stop).
--              7. crm_record_links (the app's "Owner in Pipedrive", "Deleted in Pipedrive" chips).
--              8. purge_crm_sync (9.8).
-- Projects:  selltonai-database/supabase (owner); selltonai-modal crm_connect (push.py, webhooks, reconcile; I-15,
--            I-16) and selltonai (the webhook route, the record chips, the outbox callers of contract 9.5).
-- Contract:  Additive. Three new tables, two columns on crm_connections, one widened check, new functions. Service
--            role only, RLS on, no policies.
-- Depends:   480 to 482, 501.
-- Rollback:  rollback/502_crm-pipedrive-outbox-webhooks-audit.rollback.sql
-- ============================================================

SET LOCAL lock_timeout = '10s';

-- ------------------------------------------------------------
-- 1. crm_sync_outbox
-- ------------------------------------------------------------
CREATE TABLE IF NOT EXISTS public.crm_sync_outbox (
  id              bigint GENERATED ALWAYS AS IDENTITY PRIMARY KEY,
  organization_id text NOT NULL REFERENCES public.organization(id) ON DELETE CASCADE,
  connection_id   uuid NOT NULL REFERENCES public.crm_connections(id) ON DELETE CASCADE,
  object          text NOT NULL,
  sellton_id      uuid NOT NULL,
  operation       text NOT NULL,
  fields          text[] NOT NULL DEFAULT '{}'::text[],
  status          text NOT NULL DEFAULT 'waiting',
  attempts        integer NOT NULL DEFAULT 0 CHECK (attempts >= 0),
  run_after       timestamptz NOT NULL DEFAULT now(),
  in_flight_until timestamptz,
  remote_id       text,
  pushed_hash     text,
  error_code      text,
  error_text      text CHECK (error_text IS NULL OR length(error_text) <= 300),
  created_at      timestamptz NOT NULL DEFAULT now(),
  updated_at      timestamptz NOT NULL DEFAULT now(),
  finished_at     timestamptz,
  CONSTRAINT crm_sync_outbox_object_check CHECK (object IN (
    'user', 'company', 'person', 'pipeline', 'stage', 'offer', 'deal', 'deal_line', 'note', 'activity', 'label',
    'close_reason')),
  CONSTRAINT crm_sync_outbox_operation_check CHECK (operation IN ('create', 'update', 'delete_mark')),
  CONSTRAINT crm_sync_outbox_status_check CHECK (status IN ('waiting', 'in_flight', 'done', 'failed'))
);

COMMENT ON TABLE public.crm_sync_outbox IS
  'Sellton changes to push (plan 7.2, I-15). One waiting row per record; in_flight marks a write in flight (echo guard). Written only through crm_outbox_add by the callers of contract 9.5.';

CREATE UNIQUE INDEX IF NOT EXISTS uq_crm_sync_outbox_waiting_record
  ON public.crm_sync_outbox (connection_id, object, sellton_id) WHERE status = 'waiting';
CREATE INDEX IF NOT EXISTS idx_crm_sync_outbox_waiting_run_after
  ON public.crm_sync_outbox (connection_id, run_after, id) WHERE status = 'waiting';
CREATE INDEX IF NOT EXISTS idx_crm_sync_outbox_in_flight
  ON public.crm_sync_outbox (connection_id, object, sellton_id) WHERE status = 'in_flight';
CREATE INDEX IF NOT EXISTS idx_crm_sync_outbox_finished
  ON public.crm_sync_outbox (organization_id, finished_at) WHERE status IN ('done', 'failed');

-- rows [{object, sellton_id, operation, fields}]. A disconnected or csv connection takes nothing (dropped); a
-- tombstoned record is dropped; a paused connection keeps the rows for later. Queues one sync_push job.
CREATE OR REPLACE FUNCTION public.crm_outbox_add(
  p_organization_id text,
  p_connection_id   uuid,
  p_rows            jsonb
) RETURNS jsonb
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = public, pg_temp
AS $$
DECLARE
  v_conn public.crm_connections := public.crm_connection_of(p_organization_id, p_connection_id);
  v_added integer := 0;
  v_total integer;
BEGIN
  IF p_rows IS NULL OR jsonb_typeof(p_rows) <> 'array' OR jsonb_array_length(p_rows) > 1000 THEN
    RAISE EXCEPTION 'crm_outbox_add: rows must be an array of at most 1000' USING ERRCODE = '22023';
  END IF;
  v_total := jsonb_array_length(p_rows);
  IF v_conn.status = 'disconnected' OR v_conn.provider = 'csv' THEN
    RETURN jsonb_build_object('added', 0, 'dropped', v_total, 'job_queued', false);
  END IF;

  WITH input AS (
    SELECT r->>'object' AS object, (r->>'sellton_id')::uuid AS sellton_id,
           COALESCE(NULLIF(r->>'operation', ''), 'update') AS operation,
           COALESCE(ARRAY(SELECT jsonb_array_elements_text(COALESCE(r->'fields', '[]'::jsonb))), '{}'::text[]) AS fields
      FROM jsonb_array_elements(p_rows) r
  ), kept AS (
    SELECT DISTINCT ON (i.object, i.sellton_id) i.*
      FROM input i
     WHERE NOT EXISTS (SELECT 1 FROM public.crm_external_ids x
                        WHERE x.organization_id = p_organization_id AND x.object = i.object
                          AND x.sellton_id = i.sellton_id AND x.connection_id = p_connection_id
                          AND x.tombstoned_at IS NOT NULL)
     ORDER BY i.object, i.sellton_id, (i.operation = 'create') DESC
  ), ins AS (
    INSERT INTO public.crm_sync_outbox AS o (organization_id, connection_id, object, sellton_id, operation, fields)
    SELECT p_organization_id, p_connection_id, k.object, k.sellton_id, k.operation, k.fields FROM kept k
    ON CONFLICT (connection_id, object, sellton_id) WHERE status = 'waiting' DO UPDATE
       SET fields = ARRAY(SELECT DISTINCT f FROM unnest(o.fields || EXCLUDED.fields) f ORDER BY f),
           operation = CASE WHEN o.operation = 'create' OR EXCLUDED.operation = 'create' THEN 'create'
                            WHEN EXCLUDED.operation = 'delete_mark' THEN 'delete_mark' ELSE o.operation END,
           updated_at = now()
    RETURNING 1
  )
  SELECT count(*) INTO v_added FROM ins;

  IF v_added > 0 THEN
    PERFORM public.crm_enqueue_job(p_organization_id, 'sync_push', jsonb_build_object('connection_id', p_connection_id),
                                   'sync_push:' || p_connection_id::text, NULL);
  END IF;
  RETURN jsonb_build_object('added', v_added, 'dropped', v_total - v_added, 'job_queued', v_added > 0);
END;
$$;

-- Due waiting rows, oldest first, marked in_flight for 5 minutes; an in_flight row past its time is taken back (the
-- worker died). Nothing while the connection is paused or not active.
CREATE OR REPLACE FUNCTION public.crm_outbox_claim(
  p_organization_id text,
  p_connection_id   uuid,
  p_limit           integer DEFAULT 100
) RETURNS SETOF public.crm_sync_outbox
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = public, pg_temp
AS $$
DECLARE
  v_conn public.crm_connections := public.crm_connection_of(p_organization_id, p_connection_id);
BEGIN
  IF v_conn.status <> 'active' OR v_conn.paused THEN
    RETURN;
  END IF;
  -- a stale in-flight row goes back to waiting unless a newer waiting row of the record exists (then it folds in)
  UPDATE public.crm_sync_outbox o
     SET status = 'waiting', in_flight_until = NULL, updated_at = now()
   WHERE o.connection_id = p_connection_id AND o.organization_id = p_organization_id AND o.status = 'in_flight'
     AND o.in_flight_until < now()
     AND NOT EXISTS (SELECT 1 FROM public.crm_sync_outbox w
                      WHERE w.connection_id = o.connection_id AND w.object = o.object
                        AND w.sellton_id = o.sellton_id AND w.status = 'waiting');
  UPDATE public.crm_sync_outbox w
     SET fields = ARRAY(SELECT DISTINCT f FROM unnest(w.fields || s.fields) f ORDER BY f),
         operation = CASE WHEN s.operation = 'create' THEN 'create' ELSE w.operation END, updated_at = now()
    FROM public.crm_sync_outbox s
   WHERE s.connection_id = p_connection_id AND s.organization_id = p_organization_id AND s.status = 'in_flight'
     AND s.in_flight_until < now()
     AND w.connection_id = s.connection_id AND w.object = s.object AND w.sellton_id = s.sellton_id
     AND w.status = 'waiting';
  UPDATE public.crm_sync_outbox o
     SET status = 'done', error_code = 'folded', finished_at = now(), updated_at = now()
   WHERE o.connection_id = p_connection_id AND o.organization_id = p_organization_id AND o.status = 'in_flight'
     AND o.in_flight_until < now();

  RETURN QUERY
  WITH due AS (
    SELECT o.id FROM public.crm_sync_outbox o
     WHERE o.connection_id = p_connection_id AND o.organization_id = p_organization_id
       AND o.status = 'waiting' AND o.run_after <= now()
     ORDER BY o.run_after, o.id
     LIMIT LEAST(GREATEST(COALESCE(p_limit, 100), 1), 100)
     FOR UPDATE SKIP LOCKED
  )
  UPDATE public.crm_sync_outbox o
     SET status = 'in_flight', in_flight_until = now() + interval '5 minutes', updated_at = now()
    FROM due WHERE o.id = due.id
  RETURNING o.*;
END;
$$;

-- rows [{id, ok, remote_id, pushed_hash, error_code, error_text, retry_after_seconds}]. Only in_flight rows of this
-- connection are ended. ok: done, the link's field_hash and last_pushed_at (a create makes the link). Not ok: back-off
-- 1, 5, 30 minutes (or the remote's retry_after); the fourth failure is failed with one push_failed issue.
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

-- The safety net under the callers of contract 9.5 (G11): linked deals, companies and contacts changed in Sellton more
-- than a minute after their last pull or push get an update row (fields empty = the engine compares the whole hash
-- and pushes only a difference); a deal made in Sellton in the push pipeline and not linked gets a create row (D21).
-- Run by the hourly poll; at most p_limit records of each kind a call, oldest first.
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
  IF v_conn.status <> 'active' OR v_conn.provider NOT IN ('pipedrive', 'hubspot') THEN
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

-- The echo guard: rows [{remote_id, raw_hash}] of one object; echo = the link's hash equals the incoming hash (our
-- own write came back, or nothing changed) or a push of that record is in flight.
CREATE OR REPLACE FUNCTION public.crm_echo_check(
  p_organization_id text,
  p_connection_id   uuid,
  p_object          text,
  p_rows            jsonb
) RETURNS TABLE (remote_id text, echo boolean, in_flight boolean)
LANGUAGE plpgsql
STABLE
SECURITY DEFINER
SET search_path = public, pg_temp
AS $$
BEGIN
  PERFORM public.crm_connection_of(p_organization_id, p_connection_id);
  IF p_rows IS NULL OR jsonb_typeof(p_rows) <> 'array' OR jsonb_array_length(p_rows) > 1000 THEN
    RAISE EXCEPTION 'crm_echo_check: rows must be an array of at most 1000' USING ERRCODE = '22023';
  END IF;
  RETURN QUERY
  SELECT i.rid,
         (l.field_hash IS NOT NULL AND l.field_hash = i.h) OR f.id IS NOT NULL,
         f.id IS NOT NULL
    FROM (SELECT r->>'remote_id' AS rid, r->>'raw_hash' AS h FROM jsonb_array_elements(p_rows) r) i
    LEFT JOIN public.crm_external_ids l
      ON l.connection_id = p_connection_id AND l.object = p_object AND l.remote_id = i.rid
    LEFT JOIN LATERAL (
      SELECT o.id FROM public.crm_sync_outbox o
       WHERE o.connection_id = p_connection_id AND o.object = p_object AND o.sellton_id = l.sellton_id
         AND o.status = 'in_flight'
       LIMIT 1) f ON true;
END;
$$;

-- ------------------------------------------------------------
-- 3. crm_webhook_events and the receiver's check
-- ------------------------------------------------------------
ALTER TABLE public.crm_connections
  ADD COLUMN IF NOT EXISTS webhook_user        text,
  ADD COLUMN IF NOT EXISTS webhook_secret_hash text CHECK (webhook_secret_hash IS NULL OR webhook_secret_hash ~ '^[0-9a-f]{64}$');

COMMENT ON COLUMN public.crm_connections.webhook_secret_hash IS
  'sha256 (hex) of the basic-auth password given to the remote''s webhooks; the password itself is never stored.';

CREATE TABLE IF NOT EXISTS public.crm_webhook_events (
  id                    bigint GENERATED ALWAYS AS IDENTITY PRIMARY KEY,
  organization_id       text NOT NULL REFERENCES public.organization(id) ON DELETE CASCADE,
  connection_id         uuid NOT NULL REFERENCES public.crm_connections(id) ON DELETE CASCADE,
  event_id              text NOT NULL CHECK (length(event_id) BETWEEN 1 AND 300),
  object                text NOT NULL,
  action                text NOT NULL,
  remote_id             text NOT NULL CHECK (length(remote_id) BETWEEN 1 AND 300),
  merged_into_remote_id text,
  change_source         text,
  payload               jsonb,
  occurred_at           timestamptz,
  received_at           timestamptz NOT NULL DEFAULT now(),
  claimed_until         timestamptz,
  processed_at          timestamptz,
  outcome               text,
  error_code            text,
  CONSTRAINT crm_webhook_events_connection_event_key UNIQUE (connection_id, event_id),
  CONSTRAINT crm_webhook_events_object_check CHECK (object IN (
    'user', 'company', 'person', 'pipeline', 'stage', 'offer', 'deal', 'deal_line', 'note', 'activity', 'label',
    'close_reason')),
  CONSTRAINT crm_webhook_events_action_check CHECK (action IN ('create', 'change', 'delete', 'merge')),
  CONSTRAINT crm_webhook_events_outcome_check CHECK (outcome IS NULL OR outcome IN ('applied', 'echo', 'ignored', 'failed'))
);

COMMENT ON TABLE public.crm_webhook_events IS
  'Webhook inbox (plan 7.2, I-16): stored, answered 200, processed by the webhook_process job; a duplicate event id is ignored. Purged after 14 days.';

CREATE INDEX IF NOT EXISTS idx_crm_webhook_events_unprocessed
  ON public.crm_webhook_events (connection_id, id) WHERE processed_at IS NULL;
CREATE INDEX IF NOT EXISTS idx_crm_webhook_events_received
  ON public.crm_webhook_events (organization_id, received_at);

-- The receiver knows only the connection id of its address: this is the one connector function that takes no
-- workspace (like crm_claim_jobs); it answers the workspace when the basic-auth user and the password's hash match.
CREATE OR REPLACE FUNCTION public.crm_webhook_connection(
  p_connection_id   uuid,
  p_user            text,
  p_password_sha256 text
) RETURNS TABLE (organization_id text, provider text, status text)
LANGUAGE sql
STABLE
SECURITY DEFINER
SET search_path = public, pg_temp
AS $$
  SELECT c.organization_id, c.provider, c.status FROM public.crm_connections c
   WHERE c.id = p_connection_id AND c.webhook_user IS NOT NULL AND c.webhook_secret_hash IS NOT NULL
     AND c.webhook_user = p_user AND c.webhook_secret_hash = lower(p_password_sha256)
$$;

CREATE OR REPLACE FUNCTION public.crm_set_webhook_credentials(
  p_organization_id text,
  p_connection_id   uuid,
  p_user            text,
  p_password_sha256 text,
  p_webhook_ids     jsonb
) RETURNS void
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = public, pg_temp
AS $$
BEGIN
  PERFORM public.crm_connection_of(p_organization_id, p_connection_id);
  UPDATE public.crm_connections c
     SET webhook_user = NULLIF(btrim(p_user), ''), webhook_secret_hash = lower(NULLIF(btrim(p_password_sha256), '')),
         settings = CASE WHEN p_webhook_ids IS NULL THEN c.settings - 'webhook_ids'
                         ELSE c.settings || jsonb_build_object('webhook_ids', p_webhook_ids) END,
         updated_at = now()
   WHERE c.id = p_connection_id;
END;
$$;

-- rows [{event_id, object, action, remote_id, merged_into_remote_id, change_source, payload, occurred_at}]. Stores new
-- events once; a disconnected connection's events are dropped (the receiver answers 200 either way). Queues one
-- webhook_process job when something was stored.
CREATE OR REPLACE FUNCTION public.crm_store_webhook_events(
  p_organization_id text,
  p_connection_id   uuid,
  p_rows            jsonb
) RETURNS jsonb
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = public, pg_temp
AS $$
DECLARE
  v_conn public.crm_connections := public.crm_connection_of(p_organization_id, p_connection_id);
  v_stored integer := 0;
  v_total integer;
BEGIN
  IF p_rows IS NULL OR jsonb_typeof(p_rows) <> 'array' OR jsonb_array_length(p_rows) > 500 THEN
    RAISE EXCEPTION 'crm_store_webhook_events: rows must be an array of at most 500' USING ERRCODE = '22023';
  END IF;
  v_total := jsonb_array_length(p_rows);
  IF v_conn.status = 'disconnected' THEN
    RETURN jsonb_build_object('stored', 0, 'dropped', v_total, 'job_queued', false);
  END IF;
  WITH ins AS (
    INSERT INTO public.crm_webhook_events (organization_id, connection_id, event_id, object, action, remote_id,
                                           merged_into_remote_id, change_source, payload, occurred_at)
    SELECT p_organization_id, p_connection_id, r->>'event_id', r->>'object', r->>'action', r->>'remote_id',
           NULLIF(r->>'merged_into_remote_id', ''), NULLIF(r->>'change_source', ''), r->'payload',
           NULLIF(r->>'occurred_at', '')::timestamptz
      FROM jsonb_array_elements(p_rows) r
    ON CONFLICT (connection_id, event_id) DO NOTHING
    RETURNING 1
  )
  SELECT count(*) INTO v_stored FROM ins;
  IF v_stored > 0 THEN
    PERFORM public.crm_enqueue_job(p_organization_id, 'webhook_process',
                                   jsonb_build_object('connection_id', p_connection_id),
                                   'webhook_process:' || p_connection_id::text, NULL);
  END IF;
  RETURN jsonb_build_object('stored', v_stored, 'dropped', v_total - v_stored, 'job_queued', v_stored > 0);
END;
$$;

-- Unprocessed events in arrival order, held for 5 minutes (a crashed worker's events come back).
CREATE OR REPLACE FUNCTION public.crm_claim_webhook_events(
  p_organization_id text,
  p_connection_id   uuid,
  p_limit           integer DEFAULT 500
) RETURNS SETOF public.crm_webhook_events
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = public, pg_temp
AS $$
BEGIN
  PERFORM public.crm_connection_of(p_organization_id, p_connection_id);
  RETURN QUERY
  WITH due AS (
    SELECT e.id FROM public.crm_webhook_events e
     WHERE e.connection_id = p_connection_id AND e.organization_id = p_organization_id AND e.processed_at IS NULL
       AND (e.claimed_until IS NULL OR e.claimed_until < now())
     ORDER BY e.id
     LIMIT LEAST(GREATEST(COALESCE(p_limit, 500), 1), 500)
     FOR UPDATE SKIP LOCKED
  )
  UPDATE public.crm_webhook_events e SET claimed_until = now() + interval '5 minutes'
    FROM due WHERE e.id = due.id
  RETURNING e.*;
END;
$$;

-- rows [{id, outcome, error_code}].
CREATE OR REPLACE FUNCTION public.crm_finish_webhook_events(
  p_organization_id text,
  p_connection_id   uuid,
  p_rows            jsonb
) RETURNS integer
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = public, pg_temp
AS $$
DECLARE
  n integer;
BEGIN
  PERFORM public.crm_connection_of(p_organization_id, p_connection_id);
  IF p_rows IS NULL OR jsonb_typeof(p_rows) <> 'array' OR jsonb_array_length(p_rows) > 500 THEN
    RAISE EXCEPTION 'crm_finish_webhook_events: rows must be an array of at most 500' USING ERRCODE = '22023';
  END IF;
  UPDATE public.crm_webhook_events e
     SET processed_at = now(), claimed_until = NULL, outcome = COALESCE(NULLIF(r.v->>'outcome', ''), 'applied'),
         error_code = left(r.v->>'error_code', 100)
    FROM jsonb_array_elements(p_rows) AS r(v)
   WHERE e.id = (r.v->>'id')::bigint AND e.connection_id = p_connection_id
     AND e.organization_id = p_organization_id AND e.processed_at IS NULL;
  GET DIAGNOSTICS n = ROW_COUNT;
  RETURN n;
END;
$$;

-- ------------------------------------------------------------
-- 4. crm_sync_audit (C64)
-- ------------------------------------------------------------
CREATE TABLE IF NOT EXISTS public.crm_sync_audit (
  id              bigint GENERATED ALWAYS AS IDENTITY PRIMARY KEY,
  organization_id text NOT NULL REFERENCES public.organization(id) ON DELETE CASCADE,
  connection_id   uuid NOT NULL REFERENCES public.crm_connections(id) ON DELETE CASCADE,
  run_id          uuid REFERENCES public.crm_sync_runs(id) ON DELETE SET NULL,
  object          text NOT NULL,
  sellton_id      uuid,
  remote_id       text,
  field           text NOT NULL CHECK (length(field) BETWEEN 1 AND 100),
  before_value    text CHECK (before_value IS NULL OR length(before_value) <= 500),
  after_value     text CHECK (after_value IS NULL OR length(after_value) <= 500),
  direction       text NOT NULL,
  created_at      timestamptz NOT NULL DEFAULT now(),
  CONSTRAINT crm_sync_audit_object_check CHECK (object IN (
    'user', 'company', 'person', 'pipeline', 'stage', 'offer', 'deal', 'deal_line', 'note', 'activity', 'label',
    'close_reason')),
  CONSTRAINT crm_sync_audit_direction_check CHECK (direction IN ('pull', 'push'))
);

COMMENT ON TABLE public.crm_sync_audit IS
  'Every write across the line (C64): record, field, before, after, direction, run. Kept 90 days; "Sync history" on a record.';

CREATE INDEX IF NOT EXISTS idx_crm_sync_audit_record
  ON public.crm_sync_audit (organization_id, object, sellton_id, created_at DESC);
CREATE INDEX IF NOT EXISTS idx_crm_sync_audit_created
  ON public.crm_sync_audit (organization_id, created_at);

-- rows [{object, sellton_id, remote_id, field, before, after, direction}]; values cut to 500 characters.
CREATE OR REPLACE FUNCTION public.crm_audit_write(
  p_organization_id text,
  p_connection_id   uuid,
  p_run_id          uuid,
  p_rows            jsonb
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
    RAISE EXCEPTION 'crm_audit_write: rows must be an array of at most 1000' USING ERRCODE = '22023';
  END IF;
  IF p_run_id IS NOT NULL AND NOT EXISTS (SELECT 1 FROM public.crm_sync_runs s
                                           WHERE s.id = p_run_id AND s.connection_id = p_connection_id) THEN
    RAISE EXCEPTION 'crm_audit_write: the run is not this connection''s' USING ERRCODE = 'P0002', DETAIL = 'run_not_found';
  END IF;
  INSERT INTO public.crm_sync_audit (organization_id, connection_id, run_id, object, sellton_id, remote_id, field,
                                     before_value, after_value, direction)
  SELECT p_organization_id, p_connection_id, p_run_id, r->>'object', NULLIF(r->>'sellton_id', '')::uuid,
         NULLIF(r->>'remote_id', ''), left(r->>'field', 100), left(r->>'before', 500), left(r->>'after', 500),
         r->>'direction'
    FROM jsonb_array_elements(p_rows) r;
  GET DIAGNOSTICS n = ROW_COUNT;
  RETURN n;
END;
$$;

CREATE OR REPLACE FUNCTION public.crm_sync_history(
  p_organization_id text,
  p_object          text,
  p_sellton_id      uuid,
  p_limit           integer DEFAULT 50
) RETURNS TABLE (id bigint, provider text, field text, before_value text, after_value text, direction text,
                 created_at timestamptz)
LANGUAGE sql
STABLE
SECURITY DEFINER
SET search_path = public, pg_temp
AS $$
  SELECT a.id, c.provider, a.field, a.before_value, a.after_value, a.direction, a.created_at
    FROM public.crm_sync_audit a
    JOIN public.crm_connections c ON c.id = a.connection_id
   WHERE a.organization_id = p_organization_id AND a.object = p_object AND a.sellton_id = p_sellton_id
   ORDER BY a.created_at DESC, a.id DESC
   LIMIT LEAST(GREATEST(COALESCE(p_limit, 50), 1), 200)
$$;

-- ------------------------------------------------------------
-- 5. Run modes push and webhook
-- ------------------------------------------------------------
ALTER TABLE public.crm_sync_runs DROP CONSTRAINT IF EXISTS crm_sync_runs_mode_check;
ALTER TABLE public.crm_sync_runs ADD CONSTRAINT crm_sync_runs_mode_check
  CHECK (mode IN ('first_import', 'poll', 'reconcile', 'push', 'webhook'));

-- ------------------------------------------------------------
-- 6. Reconciliation (D24)
-- ------------------------------------------------------------
-- The reconcile run stages list_ids pages in crm_sync_records (payload NULL). Links of the object made before the run
-- began, not deleted, not tombstoned and not seen by the run are missing. At or under p_max_ratio of the links they
-- get remote_deleted_at and one remote_deleted issue each; over it nothing is marked and one reconcile_stopped issue
-- says how many.
CREATE OR REPLACE FUNCTION public.crm_reconcile_finish(
  p_organization_id text,
  p_connection_id   uuid,
  p_run_id          uuid,
  p_object          text,
  p_max_ratio       numeric DEFAULT 0.02
) RETURNS jsonb
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = public, pg_temp
AS $$
DECLARE
  v_run public.crm_sync_runs;
  v_linked integer;
  v_missing integer;
  v_marked integer := 0;
BEGIN
  PERFORM public.crm_connection_of(p_organization_id, p_connection_id);
  SELECT * INTO v_run FROM public.crm_sync_runs s
   WHERE s.id = p_run_id AND s.connection_id = p_connection_id AND s.organization_id = p_organization_id;
  IF v_run.id IS NULL OR v_run.mode <> 'reconcile' THEN
    RAISE EXCEPTION 'crm_reconcile_finish: not a reconcile run of this connection'
      USING ERRCODE = 'P0002', DETAIL = 'run_not_found';
  END IF;

  CREATE TEMP TABLE IF NOT EXISTS pg_temp.crm_reconcile_missing (link_id bigint, sellton_id uuid, remote_id text)
    ON COMMIT DROP;
  TRUNCATE pg_temp.crm_reconcile_missing;

  SELECT count(*) INTO v_linked FROM public.crm_external_ids x
   WHERE x.connection_id = p_connection_id AND x.organization_id = p_organization_id AND x.object = p_object
     AND x.remote_deleted_at IS NULL AND x.tombstoned_at IS NULL AND x.created_at < v_run.started_at;

  INSERT INTO pg_temp.crm_reconcile_missing
  SELECT x.id, x.sellton_id, x.remote_id FROM public.crm_external_ids x
   WHERE x.connection_id = p_connection_id AND x.organization_id = p_organization_id AND x.object = p_object
     AND x.remote_deleted_at IS NULL AND x.tombstoned_at IS NULL AND x.created_at < v_run.started_at
     AND NOT EXISTS (SELECT 1 FROM public.crm_sync_records s
                      WHERE s.connection_id = p_connection_id AND s.object = p_object
                        AND s.remote_id = x.remote_id AND s.run_id = p_run_id);
  GET DIAGNOSTICS v_missing = ROW_COUNT;

  IF v_missing = 0 THEN
    RETURN jsonb_build_object('linked', v_linked, 'missing', 0, 'marked', 0, 'stopped', false);
  END IF;
  IF v_missing > v_linked * COALESCE(p_max_ratio, 0.02) THEN
    INSERT INTO public.crm_sync_issues (organization_id, connection_id, run_id, object, kind, reason)
    VALUES (p_organization_id, p_connection_id, p_run_id, p_object, 'reconcile_stopped',
            format('missing=%s linked=%s', v_missing, v_linked));
    RETURN jsonb_build_object('linked', v_linked, 'missing', v_missing, 'marked', 0, 'stopped', true);
  END IF;

  UPDATE public.crm_external_ids x SET remote_deleted_at = now(), updated_at = now()
    FROM pg_temp.crm_reconcile_missing m WHERE x.id = m.link_id;
  GET DIAGNOSTICS v_marked = ROW_COUNT;
  INSERT INTO public.crm_sync_issues (organization_id, connection_id, run_id, object, remote_id, kind, sellton_id)
  SELECT p_organization_id, p_connection_id, p_run_id, p_object, m.remote_id, 'remote_deleted', m.sellton_id
    FROM pg_temp.crm_reconcile_missing m;
  RETURN jsonb_build_object('linked', v_linked, 'missing', v_missing, 'marked', v_marked, 'stopped', false);
END;
$$;

-- ------------------------------------------------------------
-- 7. The app's record chips
-- ------------------------------------------------------------
CREATE OR REPLACE FUNCTION public.crm_record_links(
  p_organization_id text,
  p_object          text,
  p_sellton_ids     uuid[]
) RETURNS TABLE (sellton_id uuid, connection_id uuid, provider text, remote_id text, remote_owner_id text,
                 remote_owner_name text, owner_paired boolean, owner_frozen_at timestamptz,
                 remote_deleted_at timestamptz, archived_remote_at timestamptz)
LANGUAGE sql
STABLE
SECURITY DEFINER
SET search_path = public, pg_temp
AS $$
  SELECT x.sellton_id, x.connection_id, c.provider, x.remote_id, x.remote_owner_id, p.name,
         p.sellton_user_id IS NOT NULL, x.owner_frozen_at, x.remote_deleted_at, x.archived_remote_at
    FROM public.crm_external_ids x
    JOIN public.crm_connections c ON c.id = x.connection_id AND c.status <> 'disconnected'
         AND c.provider IN ('pipedrive', 'hubspot')
    LEFT JOIN public.crm_user_pairs p ON p.connection_id = x.connection_id AND p.remote_user_id = x.remote_owner_id
   WHERE x.organization_id = p_organization_id AND x.object = p_object
     AND x.sellton_id = ANY (COALESCE(p_sellton_ids[1:500], '{}'::uuid[]))
     AND x.tombstoned_at IS NULL
   ORDER BY x.sellton_id, x.id
$$;

-- ------------------------------------------------------------
-- 8. Purge (9.8), per workspace, in batches
-- ------------------------------------------------------------
CREATE OR REPLACE FUNCTION public.purge_crm_sync(
  p_organization_id text,
  p_now             timestamptz DEFAULT now(),
  p_batch           integer DEFAULT 5000
) RETURNS jsonb
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = public, pg_temp
AS $$
DECLARE
  v_batch integer := LEAST(GREATEST(COALESCE(p_batch, 5000), 1), 50000);
  v_events integer; v_outbox integer; v_audit integer; v_cut integer; v_staged integer; v_budget integer;
BEGIN
  IF NULLIF(btrim(p_organization_id), '') IS NULL THEN
    RAISE EXCEPTION 'purge_crm_sync: workspace is required' USING ERRCODE = '22023';
  END IF;

  DELETE FROM public.crm_webhook_events e WHERE e.id IN (
    SELECT id FROM public.crm_webhook_events
     WHERE organization_id = p_organization_id AND received_at < p_now - interval '14 days' LIMIT v_batch);
  GET DIAGNOSTICS v_events = ROW_COUNT;

  DELETE FROM public.crm_sync_outbox o WHERE o.id IN (
    SELECT id FROM public.crm_sync_outbox
     WHERE organization_id = p_organization_id AND status IN ('done', 'failed')
       AND finished_at < p_now - interval '30 days' LIMIT v_batch);
  GET DIAGNOSTICS v_outbox = ROW_COUNT;

  DELETE FROM public.crm_sync_audit a WHERE a.id IN (
    SELECT id FROM public.crm_sync_audit
     WHERE organization_id = p_organization_id AND created_at < p_now - interval '90 days' LIMIT v_batch);
  GET DIAGNOSTICS v_audit = ROW_COUNT;

  -- staging payloads cut to keys and hash after 14 days (482: not at resolve)
  UPDATE public.crm_sync_records s SET payload = NULL WHERE s.id IN (
    SELECT id FROM public.crm_sync_records
     WHERE organization_id = p_organization_id AND payload IS NOT NULL
       AND created_at < p_now - interval '14 days' LIMIT v_batch);
  GET DIAGNOSTICS v_cut = ROW_COUNT;

  -- staging rows of a connection disconnected 30 days ago
  DELETE FROM public.crm_sync_records s WHERE s.id IN (
    SELECT r.id FROM public.crm_sync_records r
      JOIN public.crm_connections c ON c.id = r.connection_id
     WHERE r.organization_id = p_organization_id AND c.status = 'disconnected'
       AND c.disconnected_at < p_now - interval '30 days' LIMIT v_batch);
  GET DIAGNOSTICS v_staged = ROW_COUNT;

  DELETE FROM public.crm_api_budget b
   WHERE b.organization_id = p_organization_id AND b.day < (p_now - interval '90 days')::date;
  GET DIAGNOSTICS v_budget = ROW_COUNT;

  RETURN jsonb_build_object('webhook_events', v_events, 'outbox', v_outbox, 'audit', v_audit,
                            'payloads_cut', v_cut, 'staging_deleted', v_staged, 'budget', v_budget);
END;
$$;

-- ------------------------------------------------------------
-- Rights: service role only
-- ------------------------------------------------------------
REVOKE ALL ON TABLE public.crm_sync_outbox, public.crm_webhook_events, public.crm_sync_audit FROM anon, authenticated;
GRANT ALL ON TABLE public.crm_sync_outbox, public.crm_webhook_events, public.crm_sync_audit TO service_role;
ALTER TABLE public.crm_sync_outbox ENABLE ROW LEVEL SECURITY;
ALTER TABLE public.crm_webhook_events ENABLE ROW LEVEL SECURITY;
ALTER TABLE public.crm_sync_audit ENABLE ROW LEVEL SECURITY;

DO $$
DECLARE
  f text;
BEGIN
  FOREACH f IN ARRAY ARRAY[
    'public.crm_outbox_add(text, uuid, jsonb)',
    'public.crm_outbox_claim(text, uuid, integer)',
    'public.crm_outbox_finish(text, uuid, jsonb)',
    'public.crm_outbox_sweep(text, uuid, integer)',
    'public.crm_echo_check(text, uuid, text, jsonb)',
    'public.crm_webhook_connection(uuid, text, text)',
    'public.crm_set_webhook_credentials(text, uuid, text, text, jsonb)',
    'public.crm_store_webhook_events(text, uuid, jsonb)',
    'public.crm_claim_webhook_events(text, uuid, integer)',
    'public.crm_finish_webhook_events(text, uuid, jsonb)',
    'public.crm_audit_write(text, uuid, uuid, jsonb)',
    'public.crm_sync_history(text, text, uuid, integer)',
    'public.crm_reconcile_finish(text, uuid, uuid, text, numeric)',
    'public.crm_record_links(text, text, uuid[])',
    'public.purge_crm_sync(text, timestamptz, integer)'
  ] LOOP
    EXECUTE format('REVOKE ALL ON FUNCTION %s FROM PUBLIC, anon, authenticated', f);
    EXECUTE format('GRANT EXECUTE ON FUNCTION %s TO service_role', f);
  END LOOP;
END;
$$;

-- ------------------------------------------------------------
-- 501 owner pair writes stamp their links as pulled (lane P2, moved here by the main session 2026-12-02 because 501
-- was already applied on stage): crm_apply_owner_pair and crm_clear_owner_pair mark the links they changed with
-- last_pulled_at, so this migration's outbox sweep never reads an owner fill as a Sellton change and pushes it back.
-- Same signatures as 501; CREATE OR REPLACE keeps 501's grants.
-- ------------------------------------------------------------

CREATE OR REPLACE FUNCTION public.crm_apply_owner_pair(
  p_organization_id text,
  p_connection_id   uuid,
  p_remote_user_id  text,
  p_sellton_user_id text
) RETURNS jsonb
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = public, pg_temp
AS $$
DECLARE
  v_companies integer; v_contacts integer; v_deals integer;
  v_old_suppress text := current_setting('app.crm_suppress_notifications', true);
BEGIN
  PERFORM public.crm_connection_of(p_organization_id, p_connection_id);
  IF public.crm_member_or_null(p_organization_id, p_sellton_user_id) IS NULL THEN
    RAISE EXCEPTION 'crm_apply_owner_pair: the user is not a member of this workspace'
      USING ERRCODE = '23514', DETAIL = 'member_not_in_workspace';
  END IF;
  PERFORM set_config('app.crm_suppress_notifications', 'true', true);

  WITH u AS (
    UPDATE public.companies c SET assigned_to_user_id = p_sellton_user_id, updated_at = now()
      FROM public.crm_external_ids x
     WHERE x.connection_id = p_connection_id AND x.organization_id = p_organization_id AND x.object = 'company'
       AND x.remote_owner_id = p_remote_user_id AND x.owner_frozen_at IS NULL AND x.tombstoned_at IS NULL
       AND c.id = x.sellton_id AND c.organization_id = p_organization_id AND c.assigned_to_user_id IS NULL
    RETURNING x.id AS link_id
  )
  UPDATE public.crm_external_ids l SET last_pulled_at = now(), updated_at = now() FROM u WHERE l.id = u.link_id;
  GET DIAGNOSTICS v_companies = ROW_COUNT;

  WITH u AS (
    UPDATE public.contacts ct SET assigned_to_user_id = p_sellton_user_id, updated_at = now()
      FROM public.crm_external_ids x
     WHERE x.connection_id = p_connection_id AND x.organization_id = p_organization_id AND x.object = 'person'
       AND x.remote_owner_id = p_remote_user_id AND x.owner_frozen_at IS NULL AND x.tombstoned_at IS NULL
       AND ct.id = x.sellton_id AND ct.organization_id = p_organization_id AND ct.assigned_to_user_id IS NULL
    RETURNING x.id AS link_id
  )
  UPDATE public.crm_external_ids l SET last_pulled_at = now(), updated_at = now() FROM u WHERE l.id = u.link_id;
  GET DIAGNOSTICS v_contacts = ROW_COUNT;

  WITH u AS (
    UPDATE public.deals d SET owner_user_id = p_sellton_user_id
      FROM public.crm_external_ids x
     WHERE x.connection_id = p_connection_id AND x.organization_id = p_organization_id AND x.object = 'deal'
       AND x.remote_owner_id = p_remote_user_id AND x.owner_frozen_at IS NULL AND x.tombstoned_at IS NULL
       AND d.id = x.sellton_id AND d.organization_id = p_organization_id AND d.owner_user_id IS NULL
    RETURNING x.id AS link_id
  )
  UPDATE public.crm_external_ids l SET last_pulled_at = now(), updated_at = now() FROM u WHERE l.id = u.link_id;
  GET DIAGNOSTICS v_deals = ROW_COUNT;

  PERFORM set_config('app.crm_suppress_notifications', COALESCE(v_old_suppress, ''), true);
  RETURN jsonb_build_object('companies', v_companies, 'contacts', v_contacts, 'deals', v_deals);
END;
$$;

CREATE OR REPLACE FUNCTION public.crm_clear_owner_pair(
  p_organization_id text,
  p_connection_id   uuid,
  p_sellton_user_id text
) RETURNS jsonb
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = public, pg_temp
AS $$
DECLARE
  v_companies integer; v_contacts integer; v_deals integer;
  v_old_suppress text := current_setting('app.crm_suppress_notifications', true);
BEGIN
  PERFORM public.crm_connection_of(p_organization_id, p_connection_id);
  IF NULLIF(btrim(p_sellton_user_id), '') IS NULL THEN
    RAISE EXCEPTION 'crm_clear_owner_pair: a user is required' USING ERRCODE = '22023';
  END IF;
  PERFORM set_config('app.crm_suppress_notifications', 'true', true);

  WITH u AS (
    UPDATE public.companies c SET assigned_to_user_id = NULL, updated_at = now()
      FROM public.crm_external_ids x
     WHERE x.connection_id = p_connection_id AND x.organization_id = p_organization_id AND x.object = 'company'
       AND c.id = x.sellton_id AND c.organization_id = p_organization_id AND c.assigned_to_user_id = p_sellton_user_id
    RETURNING x.id AS link_id
  )
  UPDATE public.crm_external_ids l SET last_pulled_at = now(), updated_at = now() FROM u WHERE l.id = u.link_id;
  GET DIAGNOSTICS v_companies = ROW_COUNT;

  WITH u AS (
    UPDATE public.contacts ct SET assigned_to_user_id = NULL, updated_at = now()
      FROM public.crm_external_ids x
     WHERE x.connection_id = p_connection_id AND x.organization_id = p_organization_id AND x.object = 'person'
       AND ct.id = x.sellton_id AND ct.organization_id = p_organization_id AND ct.assigned_to_user_id = p_sellton_user_id
    RETURNING x.id AS link_id
  )
  UPDATE public.crm_external_ids l SET last_pulled_at = now(), updated_at = now() FROM u WHERE l.id = u.link_id;
  GET DIAGNOSTICS v_contacts = ROW_COUNT;

  WITH u AS (
    UPDATE public.deals d SET owner_user_id = NULL
      FROM public.crm_external_ids x
     WHERE x.connection_id = p_connection_id AND x.organization_id = p_organization_id AND x.object = 'deal'
       AND d.id = x.sellton_id AND d.organization_id = p_organization_id AND d.owner_user_id = p_sellton_user_id
    RETURNING x.id AS link_id
  )
  UPDATE public.crm_external_ids l SET last_pulled_at = now(), updated_at = now() FROM u WHERE l.id = u.link_id;
  GET DIAGNOSTICS v_deals = ROW_COUNT;

  PERFORM set_config('app.crm_suppress_notifications', COALESCE(v_old_suppress, ''), true);
  RETURN jsonb_build_object('companies', v_companies, 'contacts', v_contacts, 'deals', v_deals);
END;
$$;
