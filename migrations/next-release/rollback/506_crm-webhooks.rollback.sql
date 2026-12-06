-- Reverses 506: 502's and 501's function bodies come back; the new columns, functions and the schedule go. Deliveries
-- nobody has read (rows without an object) are deleted: 502's table cannot hold them, and the poll reads their changes.
-- The opt-outs that are noted and not carried yet are carried first (crm_carry_opt_out_note, every open note); one that cannot be
-- carried now (a locked contact, a disconnected connection) is named in a warning and lost with the table: run this again
-- before it is committed, or write the named contacts by hand.
SET LOCAL lock_timeout = '10s';

DO $$
BEGIN
  IF to_regnamespace('cron') IS NOT NULL THEN
    IF EXISTS (SELECT 1 FROM cron.job WHERE jobname = 'sellton-crm-webhook-events') THEN
      PERFORM cron.unschedule('sellton-crm-webhook-events');
    END IF;
    IF EXISTS (SELECT 1 FROM cron.job WHERE jobname = 'sellton-crm-purge-ended') THEN
      PERFORM cron.unschedule('sellton-crm-purge-ended');
    END IF;
    IF EXISTS (SELECT 1 FROM cron.job WHERE jobname = 'sellton-crm-opt-out-notes') THEN
      PERFORM cron.unschedule('sellton-crm-opt-out-notes');
    END IF;
  END IF;
END;
$$;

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

CREATE OR REPLACE FUNCTION public.crm_clear_connection_secret(
  p_organization_id text,
  p_connection_id   uuid
) RETURNS void
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = public, pg_temp
AS $$
DECLARE
  v public.crm_connections := public.crm_connection_of(p_organization_id, p_connection_id);
BEGIN
  IF v.status <> 'disconnected' THEN
    RAISE EXCEPTION 'crm_clear_connection_secret: disconnect first' USING ERRCODE = '55000', DETAIL = 'connection_open';
  END IF;
  UPDATE public.crm_connections c
     SET secret_ciphertext = NULL, refresh_token_ciphertext = NULL, secret_expires_at = NULL, updated_at = now()
   WHERE c.id = p_connection_id;
END;
$$;

DROP FUNCTION IF EXISTS public.crm_webhook_safe_headers(text, jsonb);
DROP FUNCTION IF EXISTS public.crm_webhook_queue_jobs();
DROP FUNCTION IF EXISTS public.crm_stage_records(text, uuid, uuid, text, jsonb);
DROP FUNCTION IF EXISTS public.crm_set_links_deleted(text, uuid, uuid, text, text[], boolean);
DROP FUNCTION IF EXISTS public.crm_move_link(text, uuid, uuid, text, text, text);
DROP TRIGGER IF EXISTS trg_crm_note_opt_out ON public.contacts;
DROP TRIGGER IF EXISTS trg_crm_reopen_opt_out_notes ON public.crm_connections;
DO $$
DECLARE
  r record;
BEGIN
  IF to_regclass('public.crm_opt_out_notes') IS NULL THEN
    RETURN;
  END IF;
  FOR r IN SELECT n.id, n.contact_id FROM public.crm_opt_out_notes n WHERE n.done_at IS NULL ORDER BY n.id LOOP
    BEGIN
      PERFORM public.crm_carry_opt_out_note(r.id, NULL);   -- each to its end
    EXCEPTION WHEN OTHERS THEN
      RAISE WARNING '506 rollback: note of contact %: %', r.contact_id, SQLSTATE;
    END;
  END LOOP;
  FOR r IN SELECT DISTINCT n.contact_id, n.flag FROM public.crm_opt_out_notes n WHERE n.done_at IS NULL OR n.missed IS NOT NULL LOOP
    RAISE WARNING '506 rollback: the opt-out of contact % (%) is not with every contact of that person', r.contact_id, r.flag;
  END LOOP;
END;
$$;
DROP FUNCTION IF EXISTS public.crm_note_opt_out();
DROP FUNCTION IF EXISTS public.crm_reopen_opt_out_notes();
DROP FUNCTION IF EXISTS public.crm_carry_opt_outs(integer, numeric);
DROP FUNCTION IF EXISTS public.crm_carry_opt_out_note(bigint, timestamptz, integer);
DROP FUNCTION IF EXISTS public.crm_opt_out_note_failed(bigint, text);
DROP FUNCTION IF EXISTS public.crm_opt_out_group(text, uuid, boolean);
DROP TABLE IF EXISTS public.crm_opt_out_notes;
DROP INDEX IF EXISTS public.idx_crm_sync_records_org_skips;
DROP INDEX IF EXISTS public.idx_crm_imports_job;
DROP INDEX IF EXISTS public.idx_crm_imports_run;
DROP INDEX IF EXISTS public.idx_crm_sync_cursors_run;
ALTER TABLE public.crm_sync_records DROP COLUMN IF EXISTS skip_tries;
DROP FUNCTION IF EXISTS public.crm_set_webhook_secret(text, uuid, text);
DROP FUNCTION IF EXISTS public.crm_set_webhook_url(text, uuid, text);
DROP FUNCTION IF EXISTS public.purge_crm_ended_all(integer, numeric);
DROP FUNCTION IF EXISTS public.purge_crm_ended(text, timestamptz, integer);
DROP INDEX IF EXISTS public.idx_crm_jobs_ended;
DROP INDEX IF EXISTS public.idx_crm_sync_runs_webhook_ended;
DROP INDEX IF EXISTS public.idx_crm_sync_records_run;
DROP INDEX IF EXISTS public.idx_crm_sync_audit_run;
DROP INDEX IF EXISTS public.idx_crm_external_ids_merged;
DROP INDEX IF EXISTS public.idx_crm_webhook_events_worn;

-- 505's bodies
CREATE OR REPLACE FUNCTION public.crm_deal_is_synced(p_organization_id TEXT, p_deal_id UUID)
RETURNS BOOLEAN
LANGUAGE sql
STABLE
SECURITY DEFINER
SET search_path = public, pg_temp
AS $$
  SELECT EXISTS (
    SELECT 1
    FROM public.crm_external_ids e
    JOIN public.crm_connections c ON c.id = e.connection_id AND c.organization_id = e.organization_id
    WHERE e.organization_id = p_organization_id
      AND e.object = 'deal'
      AND e.sellton_id = p_deal_id
      AND e.remote_deleted_at IS NULL
      AND public.crm_provider_is_crm(c.provider)
      AND c.status <> 'disconnected'
  );
$$;

CREATE OR REPLACE FUNCTION public.crm_aged_open_deals(
  p_organization_ids TEXT[],
  p_cutoff TIMESTAMPTZ,
  p_limit INTEGER DEFAULT 200,
  p_pipeline_id UUID DEFAULT NULL,
  p_linked BOOLEAN DEFAULT FALSE
)
RETURNS TABLE (
  id UUID,
  organization_id TEXT,
  company_id UUID,
  name TEXT,
  stage TEXT,
  owner_user_id TEXT,
  primary_contact_id UUID,
  last_activity_at TIMESTAMPTZ,
  pipeline_id UUID
)
LANGUAGE sql
STABLE
SECURITY DEFINER
SET search_path = public, pg_temp
AS $$
  SELECT d.id, d.organization_id, d.company_id, d.name, d.stage, d.owner_user_id, d.primary_contact_id,
         d.last_activity_at, d.pipeline_id
  FROM public.deals d
  WHERE d.organization_id = ANY (p_organization_ids)
    AND d.closed_at IS NULL
    AND d.last_activity_at < p_cutoff
    AND (p_pipeline_id IS NULL OR d.pipeline_id = p_pipeline_id)
    AND NOT EXISTS (
      SELECT 1 FROM public.pipeline_nurture_prefs p
      WHERE p.organization_id = d.organization_id AND p.pipeline_id = d.pipeline_id
        AND d.last_activity_at >= NOW() - MAKE_INTERVAL(days => p.close_days)
    )
    -- The same rule as crm_deal_is_synced (474).
    AND COALESCE(p_linked, FALSE) = EXISTS (
      SELECT 1
      FROM public.crm_external_ids e
      JOIN public.crm_connections c ON c.id = e.connection_id AND c.organization_id = e.organization_id
      WHERE e.organization_id = d.organization_id
        AND e.object = 'deal'
        AND e.sellton_id = d.id
        AND e.remote_deleted_at IS NULL
        AND EXISTS (SELECT 1 FROM public.crm_providers pr WHERE pr.provider = c.provider AND pr.is_crm)
        AND c.status <> 'disconnected'
    )
    AND (NOT COALESCE(p_linked, FALSE) OR NOT EXISTS (
      SELECT 1 FROM public.deal_activities a
      WHERE a.organization_id = d.organization_id
        AND a.source_event_key = 'crm_sync_guard:aged_close:' || d.id::TEXT
    ))
  ORDER BY d.last_activity_at
  LIMIT LEAST(GREATEST(COALESCE(p_limit, 200), 0), 1000);
$$;


DELETE FROM public.crm_webhook_events WHERE object IS NULL OR action IS NULL OR remote_id IS NULL;
UPDATE public.crm_webhook_events SET outcome = 'ignored' WHERE outcome = 'parsed';
DROP INDEX IF EXISTS public.idx_crm_webhook_events_raw;
ALTER TABLE public.crm_webhook_events DROP CONSTRAINT IF EXISTS crm_webhook_events_outcome_check;
ALTER TABLE public.crm_webhook_events ADD CONSTRAINT crm_webhook_events_outcome_check
  CHECK (outcome IS NULL OR outcome IN ('applied', 'echo', 'ignored', 'failed'));
ALTER TABLE public.crm_webhook_events
  DROP CONSTRAINT IF EXISTS crm_webhook_events_parsed_check,
  DROP CONSTRAINT IF EXISTS crm_webhook_events_raw_check,
  DROP CONSTRAINT IF EXISTS crm_webhook_events_headers_check,
  DROP COLUMN IF EXISTS raw,
  DROP COLUMN IF EXISTS headers,
  DROP COLUMN IF EXISTS attempts,
  ALTER COLUMN object SET NOT NULL,
  ALTER COLUMN action SET NOT NULL,
  ALTER COLUMN remote_id SET NOT NULL;
ALTER TABLE public.crm_external_ids DROP COLUMN IF EXISTS remote_read_at;
ALTER TABLE public.crm_connections DROP COLUMN IF EXISTS webhook_secret_ciphertext;
ALTER TABLE public.crm_providers DROP COLUMN IF EXISTS webhook_headers;

COMMENT ON TABLE public.crm_webhook_events IS
  'Webhook inbox (plan 7.2, I-16): stored, answered 200, processed by the webhook_process job; a duplicate event id is ignored. Purged after 14 days.';

NOTIFY pgrst, 'reload schema';
