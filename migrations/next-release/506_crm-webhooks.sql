-- ============================================================
-- Migration: 506_crm-webhooks
-- Date:      2026-12-02
-- Purpose:   The generic webhook path of the connectors (F-k, I-16; approved by Borce 2026-12-02). Vendor neutral: the
--            receiver stores a delivery as it came, the webhook_process job reads it through the connection's adapter.
--              1. crm_webhook_events: raw (at most 256 KB) and headers (an allow-list); object, action and remote_id
--                 are null until the delivery is read; attempts; outcome 'parsed'. crm_providers.webhook_headers: the
--                 header names one connector's adapter needs beside the common ones.
--              2. crm_store_webhook_events also takes rows {raw, headers}; crm_claim_webhook_events counts attempts and
--                 ends an event after ten; crm_finish_webhook_events takes outcome 'retry' and clears the raw text of
--                 what is read; crm_webhook_queue_jobs (pg_cron, every minute) queues a job for events that are due.
--              3. crm_stage_records: staging without moving a pull's cursor; crm_set_links_deleted and crm_move_link:
--                 what a delete and a merge do to a link.
--              4. crm_external_ids.remote_read_at: when the record was read from the remote (finding "last_pulled_at is
--                 stamped when the pull writes, not when it read").
--              5. crm_connections.webhook_secret_ciphertext with crm_set_webhook_secret: the generated basic-auth
--                 password, sealed like the token (481), so a webhook the remote dropped is made again with it.
--              6. purge_crm_sync (502): the raw text of a delivery that could not be read goes after 3 days, the row
--                 after 14 as before, one nobody has read after 30. purge_crm_ended with purge_crm_ended_all (pg_cron,
--                 every 5 minutes from 03:03 to 03:58 UTC, at most 5 seconds each): done and failed jobs, and webhook runs
--                 with their staged rows, 30 days after they ended. No audit row and nothing open is deleted.
--              7. A merge of two records Sellton keeps apart (second review, finding 1): the merged-away link stays at its
--                 own Sellton record, marked merged and deleted there, so that record is never made again there; a merged
--                 link still counts as synced for D33 (crm_deal_is_synced, crm_aged_open_deals: 505's bodies, one condition
--                 more). This changes D23's sentence "A merge points both Pipedrive ids at the surviving Sellton record"
--                 for that one case. An opt-out of either contact holds for both: crm_opt_out_notes, written at the merge and
--                 by a trigger on contacts when a flag is set later, carried by crm_carry_opt_outs (pg_cron, every minute, at
--                 most 100 notes and about 0.4 seconds a call, all in the call's own transaction).
--                 That an opt-out was taken off is never shared.
--                 What a person's own write can meet: its trigger reads links and writes a note, no lock another write holds.
--                 A contact that a call (or the end of a merge) has just set stays locked until that call ends, so a write of
--                 that contact waits at most about half a second: 0.4 seconds and the last contact's update, whose lock the call
--                 waits for no longer than the time it has left (at most a tenth of a second, a tenth in all of a call). That
--                 is under deadlock_timeout (1 second): a person's write is never the one a deadlock ends.
--              8. crm_sync_records.skip_tries: the tries of a skipped record outlive the payload.
--            The cap of 256 KB: a delivery carries one record or a list of ids. 256 KB holds a record of 400 fields of
--            640 bytes; a claim of 100 deliveries at the cap is 25 MB in one worker call. A larger one is ended
--            'ignored' (raw_too_large) without its text; the hourly poll reads the change.
-- Projects:  selltonai-database/supabase (owner); selltonai-modal sellton_api/services/crm_connect (webhooks.py,
--            webhook_setup.py, store.py); selltonai api/crm-connect/[provider]/webhook (the receiver, not built here).
-- Contract:  Additive. Seven functions replaced (502: store, claim, finish, purge_crm_sync; 501:
--            crm_clear_connection_secret; 505: crm_deal_is_synced, crm_aged_open_deals); a call that worked before works the same. 503's functions are not touched.
--            docs/CONTRACT_CRM.md 9.8.
-- Depends:   480, 481, 482, 501, 502, 505.
-- Rollback:  rollback/506_crm-webhooks.rollback.sql
-- ============================================================

SET LOCAL lock_timeout = '10s';

-- 1. The inbox ----------------------------------------------------------------------------------------------------------
ALTER TABLE public.crm_webhook_events
  ADD COLUMN IF NOT EXISTS raw      text,
  ADD COLUMN IF NOT EXISTS headers  jsonb,
  ADD COLUMN IF NOT EXISTS attempts integer NOT NULL DEFAULT 0,
  ALTER COLUMN object DROP NOT NULL,
  ALTER COLUMN action DROP NOT NULL,
  ALTER COLUMN remote_id DROP NOT NULL;

ALTER TABLE public.crm_webhook_events DROP CONSTRAINT IF EXISTS crm_webhook_events_raw_check;
ALTER TABLE public.crm_webhook_events ADD CONSTRAINT crm_webhook_events_raw_check
  CHECK (raw IS NULL OR octet_length(raw) <= 262144);
ALTER TABLE public.crm_webhook_events DROP CONSTRAINT IF EXISTS crm_webhook_events_headers_check;
ALTER TABLE public.crm_webhook_events ADD CONSTRAINT crm_webhook_events_headers_check
  CHECK (headers IS NULL OR (jsonb_typeof(headers) = 'object' AND NOT (headers ?| ARRAY[
    'authorization', 'proxy-authorization', 'cookie', 'set-cookie', 'x-api-key', 'x-api-token'])));
-- only a delivery nobody has read has no object, action and record
ALTER TABLE public.crm_webhook_events DROP CONSTRAINT IF EXISTS crm_webhook_events_parsed_check;
ALTER TABLE public.crm_webhook_events ADD CONSTRAINT crm_webhook_events_parsed_check
  CHECK (event_id LIKE 'raw:%' OR (object IS NOT NULL AND action IS NOT NULL AND remote_id IS NOT NULL));
ALTER TABLE public.crm_webhook_events DROP CONSTRAINT IF EXISTS crm_webhook_events_outcome_check;
ALTER TABLE public.crm_webhook_events ADD CONSTRAINT crm_webhook_events_outcome_check
  CHECK (outcome IS NULL OR outcome IN ('applied', 'echo', 'ignored', 'failed', 'parsed'));

COMMENT ON TABLE public.crm_webhook_events IS
  'Webhook inbox (plan 7.2, I-16): a delivery is stored as it came (raw), answered 200 and read by the webhook_process job through the connection''s adapter, which stores its events here once each (a duplicate event id is ignored). Purged after 14 days.';
COMMENT ON COLUMN public.crm_webhook_events.raw IS
  'The body as received, at most 256 KB; cleared when it is read; of a delivery that could not be read, after 3 days.';
COMMENT ON COLUMN public.crm_webhook_events.headers IS
  'Allow-listed headers of the delivery only (crm_webhook_safe_headers); never authorization or cookies.';

-- what the claim ends (too_many_attempts) and gives out alone, found without reading every unread event

ALTER TABLE public.crm_providers ADD COLUMN IF NOT EXISTS webhook_headers text[] NOT NULL DEFAULT '{}'::text[];
ALTER TABLE public.crm_providers DROP CONSTRAINT IF EXISTS crm_providers_webhook_headers_check;
ALTER TABLE public.crm_providers ADD CONSTRAINT crm_providers_webhook_headers_check
  CHECK (cardinality(webhook_headers) <= 10 AND webhook_headers::text = lower(webhook_headers::text)
         AND NOT (webhook_headers && ARRAY['authorization', 'proxy-authorization', 'cookie', 'set-cookie', 'x-api-key',
                                           'x-api-token']::text[]));
COMMENT ON COLUMN public.crm_providers.webhook_headers IS
  'Header names (lower case) this connector''s adapter needs to read a webhook, beside the common ones; never a credential.';

CREATE OR REPLACE FUNCTION public.crm_webhook_safe_headers(p_provider text, p_headers jsonb)
RETURNS jsonb
LANGUAGE sql
STABLE
SECURITY DEFINER
SET search_path = public, pg_temp
AS $$
  SELECT COALESCE(jsonb_object_agg(lower(h.key), left(h.value, 300)), '{}'::jsonb)
    FROM jsonb_each_text(CASE WHEN jsonb_typeof(p_headers) = 'object' THEN p_headers ELSE '{}'::jsonb END) h
   WHERE lower(h.key) = ANY (
           ARRAY['content-type', 'user-agent', 'date', 'x-request-id', 'x-correlation-id']::text[]
           || COALESCE((SELECT p.webhook_headers FROM public.crm_providers p WHERE p.provider = p_provider),
                       '{}'::text[]))
$$;

-- 2. Store, claim, finish, queue ----------------------------------------------------------------------------------------
-- 502's function; also rows {raw, headers}: a delivery nobody has read yet, stored under an id made here, so two equal
-- bodies are two deliveries. A body over the cap is ended at once without its text.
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
  v_raw integer := 0;
  v_total integer;
  v_queued boolean := false;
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
     WHERE r->>'raw' IS NULL
    ON CONFLICT (connection_id, event_id) DO NOTHING
    RETURNING 1
  )
  SELECT count(*) INTO v_stored FROM ins;
  -- a delivery as it came, named here: the remote's own event ids are known only to its adapter
  WITH ins AS (
    INSERT INTO public.crm_webhook_events (organization_id, connection_id, event_id, raw, headers, processed_at, outcome,
                                           error_code)
    SELECT p_organization_id, p_connection_id, 'raw:' || gen_random_uuid()::text,
           CASE WHEN f.fits THEN r->>'raw' END,
           CASE WHEN f.fits THEN public.crm_webhook_safe_headers(v_conn.provider, r->'headers') END,
           CASE WHEN NOT f.fits THEN now() END, CASE WHEN NOT f.fits THEN 'ignored' END,
           CASE WHEN NOT f.fits THEN 'raw_too_large' END
      FROM jsonb_array_elements(p_rows) r, LATERAL (SELECT octet_length(r->>'raw') <= 262144 AS fits) f
     WHERE r->>'raw' IS NOT NULL
    RETURNING processed_at
  )
  SELECT count(*) INTO v_raw FROM ins WHERE processed_at IS NULL;
  v_stored := v_stored + v_raw;
  IF v_stored > 0 THEN
    -- a job that cannot be queued never takes the delivery with it: crm_webhook_queue_jobs queues it within a minute
    BEGIN
      PERFORM public.crm_enqueue_job(p_organization_id, 'webhook_process',
                                     jsonb_build_object('source', 'crm_connect', 'connection_id', p_connection_id,
                                                        'workspace_id', p_organization_id),
                                     'webhook_process:' || p_connection_id::text, NULL);
      v_queued := true;
    EXCEPTION WHEN OTHERS THEN
      RAISE WARNING 'crm_store_webhook_events: connection % not queued: % %', p_connection_id, SQLSTATE, SQLERRM;
    END;
  END IF;
  RETURN jsonb_build_object('stored', v_stored, 'dropped', v_total - v_stored, 'job_queued', v_queued);
END;
$$;

-- 502's function; an event is given out at most ten times, after five alone, so that one that kills its worker does not
-- end the others of its claim with it.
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
  UPDATE public.crm_webhook_events e
     SET processed_at = now(), claimed_until = NULL, outcome = 'failed',
         error_code = COALESCE(e.error_code, 'too_many_attempts')
   WHERE e.connection_id = p_connection_id AND e.organization_id = p_organization_id AND e.processed_at IS NULL
     AND e.attempts >= 10 AND (e.claimed_until IS NULL OR e.claimed_until < now());
  RETURN QUERY
  WITH due AS (
    SELECT e.id FROM public.crm_webhook_events e
     WHERE e.connection_id = p_connection_id AND e.organization_id = p_organization_id AND e.processed_at IS NULL
       AND (e.claimed_until IS NULL OR e.claimed_until < now())
       AND e.attempts < 5
     ORDER BY e.id
     LIMIT LEAST(GREATEST(COALESCE(p_limit, 500), 1), 500)
     FOR UPDATE SKIP LOCKED
  )
  UPDATE public.crm_webhook_events e SET claimed_until = now() + interval '5 minutes', attempts = e.attempts + 1
    FROM due WHERE e.id = due.id
  RETURNING e.*;
  IF FOUND THEN
    RETURN;
  END IF;
  RETURN QUERY
  WITH due AS (
    SELECT e.id FROM public.crm_webhook_events e
     WHERE e.connection_id = p_connection_id AND e.organization_id = p_organization_id AND e.processed_at IS NULL
       AND (e.claimed_until IS NULL OR e.claimed_until < now())
       AND e.attempts >= 5
     ORDER BY e.id
     LIMIT 1
     FOR UPDATE SKIP LOCKED
  )
  UPDATE public.crm_webhook_events e SET claimed_until = now() + interval '5 minutes', attempts = e.attempts + 1
    FROM due WHERE e.id = due.id
  RETURNING e.*;
END;
$$;

-- 502's function; also outcome 'parsed' (a delivery whose events are stored) and 'retry' with retry_after_seconds
-- (1 to 86400, 60 without) and count.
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
  -- not ended: due again later; `count` false gives the attempt back (a budget or a lock was in the way, not the event)
  UPDATE public.crm_webhook_events e
     SET claimed_until = now() + make_interval(secs => LEAST(GREATEST(
           COALESCE((r.v->>'retry_after_seconds')::double precision, 60), 1), 86400)),
         attempts = GREATEST(e.attempts - CASE WHEN r.v->>'count' = 'false' THEN 1 ELSE 0 END, 0),
         error_code = left(r.v->>'error_code', 100)
    FROM jsonb_array_elements(p_rows) AS r(v)
   WHERE r.v->>'outcome' = 'retry' AND e.id = (r.v->>'id')::bigint AND e.connection_id = p_connection_id
     AND e.organization_id = p_organization_id AND e.processed_at IS NULL;
  UPDATE public.crm_webhook_events e
     SET processed_at = now(), claimed_until = NULL, outcome = COALESCE(NULLIF(r.v->>'outcome', ''), 'applied'),
         error_code = left(r.v->>'error_code', 100),
         raw = CASE WHEN r.v->>'outcome' = 'failed' THEN e.raw END,
         headers = CASE WHEN r.v->>'outcome' = 'failed' THEN e.headers END
    FROM jsonb_array_elements(p_rows) AS r(v)
   WHERE r.v->>'outcome' IS DISTINCT FROM 'retry' AND e.id = (r.v->>'id')::bigint AND e.connection_id = p_connection_id
     AND e.organization_id = p_organization_id AND e.processed_at IS NULL;
  GET DIAGNOSTICS n = ROW_COUNT;
  RETURN n;
END;
$$;

-- One webhook_process job per open connection with events that are due: after a retry, a worker that died, a pause,
-- and for what arrived while a job was at its end. Every minute by pg_cron.
CREATE OR REPLACE FUNCTION public.crm_webhook_queue_jobs()
RETURNS integer
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = public, pg_temp
AS $$
DECLARE
  v_row record;
  v_count integer := 0;
BEGIN
  FOR v_row IN
    SELECT c.organization_id, c.id
      FROM public.crm_connections c
     WHERE c.status = 'active' AND NOT c.paused
       AND EXISTS (SELECT 1 FROM public.crm_webhook_events e
                    WHERE e.connection_id = c.id AND e.processed_at IS NULL
                      AND (e.claimed_until IS NULL OR e.claimed_until < now()))
  LOOP
    BEGIN
      PERFORM public.crm_enqueue_job(v_row.organization_id, 'webhook_process',
                                     jsonb_build_object('source', 'crm_connect', 'connection_id', v_row.id,
                                                        'workspace_id', v_row.organization_id),
                                     'webhook_process:' || v_row.id::text, NULL);
      v_count := v_count + 1;
    EXCEPTION WHEN OTHERS THEN
      RAISE WARNING 'crm_webhook_queue_jobs: connection % not queued: % %', v_row.id, SQLSTATE, SQLERRM;
    END;
  END LOOP;
  RETURN v_count;
END;
$$;

-- 3. Staging without a cursor, and the links of a delete and a merge ------------------------------------------------------
ALTER TABLE public.crm_sync_records ADD COLUMN IF NOT EXISTS skip_tries integer;
COMMENT ON COLUMN public.crm_sync_records.skip_tries IS
  'Of a row that was read again because an earlier one was skipped: the how-manieth time (the payload is cut after 14 days, this stays; 507 crm_skipped_to_retry).';

CREATE OR REPLACE FUNCTION public.crm_stage_records(
  p_organization_id text,
  p_connection_id   uuid,
  p_run_id          uuid,
  p_object          text,
  p_rows            jsonb
) RETURNS integer
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = public, pg_temp
AS $$
DECLARE
  v_count integer;
BEGIN
  IF p_rows IS NULL OR jsonb_typeof(p_rows) <> 'array' OR jsonb_array_length(p_rows) > 1000 THEN
    RAISE EXCEPTION 'crm_stage_records: rows must be an array of at most 1000' USING ERRCODE = '22023';
  END IF;
  IF NOT EXISTS (SELECT 1 FROM public.crm_sync_runs r
                  WHERE r.id = p_run_id AND r.connection_id = p_connection_id
                    AND r.organization_id = p_organization_id) THEN
    RAISE EXCEPTION 'crm_stage_records: no such run in this workspace' USING ERRCODE = 'P0002';
  END IF;
  INSERT INTO public.crm_sync_records (organization_id, connection_id, run_id, object, remote_id, email_norm,
                                       domain_norm, linkedin_norm, raw_hash, payload, skip_tries)
  SELECT p_organization_id, p_connection_id, p_run_id, p_object, e->>'remote_id', NULLIF(e->>'email_norm', ''),
         NULLIF(e->>'domain_norm', ''), NULLIF(e->>'linkedin_norm', ''), e->>'raw_hash', e->'payload',
         CASE WHEN jsonb_typeof(e->'payload'->'skip_tries') = 'number' THEN (e->'payload'->>'skip_tries')::integer END
    FROM jsonb_array_elements(p_rows) AS e;
  GET DIAGNOSTICS v_count = ROW_COUNT;
  RETURN v_count;
END;
$$;

-- The remote deleted these records (D23): the links are marked, one remote_deleted issue each; nothing else changes.
-- p_deleted false: the remote has them again, the mark goes and the next read writes them (field_hash is emptied); a
-- link that was merged away stays. Answers the links changed; a second call changes none.
CREATE OR REPLACE FUNCTION public.crm_set_links_deleted(
  p_organization_id text,
  p_connection_id   uuid,
  p_run_id          uuid,
  p_object          text,
  p_remote_ids      text[],
  p_deleted         boolean
) RETURNS integer
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = public, pg_temp
AS $$
DECLARE
  v_count integer;
BEGIN
  PERFORM public.crm_connection_of(p_organization_id, p_connection_id);
  IF p_deleted IS NULL THEN
    RAISE EXCEPTION 'crm_set_links_deleted: deleted or not is required' USING ERRCODE = '22023';
  END IF;
  IF p_run_id IS NOT NULL AND NOT EXISTS (
    SELECT 1 FROM public.crm_sync_runs r WHERE r.id = p_run_id AND r.connection_id = p_connection_id) THEN
    RAISE EXCEPTION 'crm_set_links_deleted: no such run of this connection'
      USING ERRCODE = 'P0002', DETAIL = 'run_not_found';
  END IF;
  IF p_deleted THEN
    WITH u AS (
      UPDATE public.crm_external_ids x SET remote_deleted_at = now(), updated_at = now()
       WHERE x.organization_id = p_organization_id AND x.connection_id = p_connection_id AND x.object = p_object
         AND x.remote_id = ANY (p_remote_ids) AND x.remote_deleted_at IS NULL AND x.tombstoned_at IS NULL
      RETURNING x.remote_id, x.sellton_id
    )
    INSERT INTO public.crm_sync_issues (organization_id, connection_id, run_id, object, remote_id, kind, sellton_id)
    SELECT p_organization_id, p_connection_id, p_run_id, p_object, u.remote_id, 'remote_deleted', u.sellton_id FROM u;
  ELSE
    UPDATE public.crm_external_ids x SET remote_deleted_at = NULL, field_hash = NULL, updated_at = now()
     WHERE x.organization_id = p_organization_id AND x.connection_id = p_connection_id AND x.object = p_object
       AND x.remote_id = ANY (p_remote_ids) AND x.remote_deleted_at IS NOT NULL AND x.tombstoned_at IS NULL
       AND x.merged_into_remote_id IS NULL;
  END IF;
  GET DIAGNOSTICS v_count = ROW_COUNT;
  RETURN v_count;
END;
$$;

-- Contacts that are one human (the remote merged them) are opted out together. Only an opt-out is shared, never that one was
-- taken off: who takes it off a contact takes it off that contact, and nothing sets it there again but a new opt-out. A write on
-- a contact never touches another one: a trigger notes that a flag was set (nothing else, and whatever happens to the note the
-- person's own write stands), and crm_carry_opt_outs (pg_cron, every minute) carries the notes to the others, a hundred a call, each
-- note in a block of its own. A contact the group only reaches through a disconnected connection is left out; the note remembers it
-- (missed) and is opened again when the connection comes back.
CREATE TABLE IF NOT EXISTS public.crm_opt_out_notes (
  id              bigint GENERATED ALWAYS AS IDENTITY PRIMARY KEY,
  organization_id text NOT NULL,
  contact_id      uuid NOT NULL,
  flag            text NOT NULL CHECK (flag IN ('do_not_contact', 'unsubscribed_at', 'check')),
  seen            text[] NOT NULL DEFAULT '{}'::text[],
  targets         uuid[],
  missed          uuid[],
  at              timestamptz NOT NULL DEFAULT clock_timestamp(),
  done_at         timestamptz,
  result          text,
  tries           integer NOT NULL DEFAULT 0,
  run_after       timestamptz NOT NULL DEFAULT now(),
  error_code      text
);
CREATE INDEX IF NOT EXISTS idx_crm_opt_out_notes_open ON public.crm_opt_out_notes (id) WHERE done_at IS NULL;
CREATE INDEX IF NOT EXISTS idx_crm_opt_out_notes_contact ON public.crm_opt_out_notes (contact_id, flag, id);
CREATE INDEX IF NOT EXISTS idx_crm_opt_out_notes_done ON public.crm_opt_out_notes (done_at) WHERE done_at IS NOT NULL;
CREATE INDEX IF NOT EXISTS idx_crm_opt_out_notes_missed ON public.crm_opt_out_notes (organization_id) WHERE missed IS NOT NULL;
ALTER TABLE public.crm_opt_out_notes ENABLE ROW LEVEL SECURITY;
REVOKE ALL ON public.crm_opt_out_notes FROM PUBLIC, anon, authenticated;
GRANT SELECT, INSERT, UPDATE, DELETE ON public.crm_opt_out_notes TO service_role;
COMMENT ON TABLE public.crm_opt_out_notes IS
  'A contact that the remote merged with others was opted out (Do Not Contact or the unsubscribe was set); crm_carry_opt_outs carries it to the others. flag check: looked at a minute after a merge, for an opt-out that was written while it was merged (seen: what any of them had then). targets: only these contacts. Kept 30 days after it was done (missed: a year).';

-- The other contacts of the human this one is: all that are joined to it by merged links, over every connection of the
-- workspace (p_all false: not over disconnected ones). NULL when it is joined to none. Reads links only.
CREATE OR REPLACE FUNCTION public.crm_opt_out_group(p_organization_id text, p_contact_id uuid, p_all boolean)
RETURNS uuid[]
LANGUAGE plpgsql
STABLE
SECURITY DEFINER
SET search_path = public, pg_temp
AS $$
DECLARE
  v_group uuid[] := ARRAY[p_contact_id];
  v_new uuid[] := ARRAY[p_contact_id];
BEGIN
  WHILE v_new IS NOT NULL AND cardinality(v_group) < 500 LOOP
    SELECT array_agg(DISTINCT t.sellton_id) INTO v_new
      FROM (SELECT DISTINCT m.connection_id, COALESCE(m.merged_into_remote_id, m.remote_id) AS survivor
              FROM public.crm_external_ids m
              JOIN public.crm_connections c ON c.id = m.connection_id AND (p_all OR c.status <> 'disconnected')
             WHERE m.organization_id = p_organization_id AND m.object = 'person' AND m.sellton_id = ANY (v_new)) m
     CROSS JOIN LATERAL (
       SELECT o.sellton_id FROM public.crm_external_ids o
        WHERE o.connection_id = m.connection_id AND o.object = 'person' AND o.remote_id = m.survivor
       UNION ALL
       SELECT o.sellton_id FROM public.crm_external_ids o
        WHERE o.connection_id = m.connection_id AND o.object = 'person' AND o.merged_into_remote_id = m.survivor
     ) t
     WHERE NOT t.sellton_id = ANY (v_group);
    v_group := v_group || v_new;
  END LOOP;
  RETURN CASE WHEN cardinality(v_group) > 1 THEN array_remove(v_group, p_contact_id) END;
END;
$$;

CREATE OR REPLACE FUNCTION public.crm_note_opt_out()
RETURNS trigger
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = public, pg_temp
AS $$
BEGIN
  IF current_setting('app.crm_opt_out_carry', true) = 'on' OR NOT EXISTS (
    SELECT 1 FROM public.crm_external_ids m
     WHERE m.organization_id = NEW.organization_id AND m.object = 'person' AND m.sellton_id = NEW.id
       AND (m.merged_into_remote_id IS NOT NULL OR EXISTS (
             SELECT 1 FROM public.crm_external_ids o
              WHERE o.connection_id = m.connection_id AND o.object = 'person' AND o.merged_into_remote_id = m.remote_id))) THEN
    RETURN NULL;
  END IF;
  INSERT INTO public.crm_opt_out_notes (organization_id, contact_id, flag)
  SELECT NEW.organization_id, NEW.id, f.flag
    FROM (VALUES ('do_not_contact', COALESCE(NEW.do_not_contact, false) AND NOT COALESCE(OLD.do_not_contact, false)),
                 ('unsubscribed_at', NEW.unsubscribed_at IS NOT NULL AND OLD.unsubscribed_at IS NULL)) AS f(flag, was_set)
   WHERE f.was_set;
  RETURN NULL;
EXCEPTION WHEN query_canceled OR OTHERS THEN   -- the person's own write stands, whatever becomes of the note
  RAISE WARNING 'crm_note_opt_out: contact % not noted: %', NEW.id, SQLSTATE;
  RETURN NULL;
END;
$$;

-- A note that could not be carried waits: half a minute, twice as long each time, at most an hour, and never ends by itself. The
-- fifth time it is listed for the screen.
CREATE OR REPLACE FUNCTION public.crm_opt_out_note_failed(p_id bigint, p_code text)
RETURNS void
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = public, pg_temp
AS $$
DECLARE
  v public.crm_opt_out_notes;
BEGIN
  UPDATE public.crm_opt_out_notes n
     SET tries = n.tries + 1, error_code = left(p_code, 100),
         run_after = now() + LEAST(interval '30 seconds' * power(2, LEAST(n.tries, 10)), interval '1 hour')
   WHERE n.id = p_id AND n.done_at IS NULL
  RETURNING * INTO v;
  IF v.tries = 5 THEN
    INSERT INTO public.crm_sync_issues (organization_id, connection_id, object, remote_id, kind, reason, sellton_id)
    SELECT v.organization_id, x.connection_id, 'person', x.remote_id, 'skipped',
           left(format('opt_out_not_shared: an opt-out is not yet with every contact of this person (%s)', p_code), 300), v.contact_id
      FROM public.crm_external_ids x
     WHERE x.organization_id = v.organization_id AND x.object = 'person' AND x.sellton_id = v.contact_id
     ORDER BY x.id LIMIT 1;
  END IF;
END;
$$;

-- One note. The contact must still be opted out (taken off meanwhile: nothing). Every other contact of the group gets the flag, or
-- only the note's targets; one that cannot be written now (locked, refused; at most p_wait_ms for a lock, a tenth of a second, so that
-- a person's own write is never the victim of a deadlock, which is looked for after a second) makes the note wait for that one alone,
-- and the others of the note no longer wait for theirs. p_until: what is left then is the note's targets (never before one contact
-- was tried), those that failed last; none failed: it is due at once ('goes_on'); NULL: no end. Answers what became of it.
CREATE OR REPLACE FUNCTION public.crm_carry_opt_out_note(
  p_id      bigint,
  p_until   timestamptz DEFAULT clock_timestamp() + interval '400 milliseconds',
  p_wait_ms integer DEFAULT 100
)
RETURNS text
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = public, pg_temp
SET lock_timeout = '100ms'
SET app.crm_opt_out_carry = 'on'
AS $$
DECLARE
  v public.crm_opt_out_notes;
  v_contact record;
  v_flags text[];
  v_all uuid[];
  v_want uuid[];
  v_live uuid[];
  v_missed uuid[];
  v_failed uuid[] := '{}'::uuid[];
  v_rest uuid[] := '{}'::uuid[];
  v_one uuid;
  v_wait integer := LEAST(GREATEST(COALESCE(p_wait_ms, 100), 5), 100);
  v_error text;
  v_result text;
BEGIN
  SELECT * INTO v FROM public.crm_opt_out_notes n WHERE n.id = p_id AND n.done_at IS NULL FOR UPDATE SKIP LOCKED;
  IF v.id IS NULL THEN
    RETURN 'not_open';
  END IF;
  SELECT COALESCE(ct.do_not_contact, false) AS stop, ct.unsubscribed_at AS left_at INTO v_contact
    FROM public.contacts ct WHERE ct.id = v.contact_id AND ct.organization_id = v.organization_id;
  IF NOT FOUND THEN
    v_result := 'contact_gone';
  ELSE
    v_all := public.crm_opt_out_group(v.organization_id, v.contact_id, true);
    v_live := public.crm_opt_out_group(v.organization_id, v.contact_id, false);
    -- a look: what was not there at the merge and what no note of this person has brought since
    SELECT COALESCE(array_agg(f.flag), '{}'::text[]) INTO v_flags
      FROM (VALUES ('do_not_contact', v_contact.stop), ('unsubscribed_at', v_contact.left_at IS NOT NULL)) AS f(flag, holds)
     WHERE f.holds AND (f.flag = v.flag OR (v.flag = 'check' AND NOT f.flag = ANY (v.seen) AND NOT EXISTS (
             SELECT 1 FROM public.crm_opt_out_notes n
              WHERE n.contact_id = ANY (v.contact_id || COALESCE(v_all, '{}'::uuid[])) AND n.flag = f.flag AND n.id > v.id)));
    v_want := ARRAY(SELECT u.t FROM unnest(COALESCE(v.targets, v_all)) WITH ORDINALITY u(t, n) WHERE u.t = ANY (v_all)
                     ORDER BY CASE WHEN v.tries > 0 THEN u.n END, u.t);   -- tried before: those that failed are its last
    v_missed := ARRAY(SELECT t FROM unnest(v_want) t WHERE NOT COALESCE(t = ANY (v_live), false));
    IF cardinality(v_flags) = 0 THEN
      v_result := CASE v.flag WHEN 'check' THEN 'nothing' ELSE 'superseded' END;
      v_missed := '{}'::uuid[];
    ELSIF cardinality(v_want) = 0 THEN
      v_result := 'not_merged';
    ELSE
      FOR i IN 1..cardinality(v_want) LOOP
        v_one := v_want[i];
        CONTINUE WHEN v_one = ANY (v_missed);
        BEGIN
          PERFORM set_config('lock_timeout', GREATEST(LEAST(v_wait, ceil(extract(epoch FROM p_until - clock_timestamp()) * 1000)), 5) || 'ms', true);
          UPDATE public.contacts ct
             SET do_not_contact = ct.do_not_contact OR 'do_not_contact' = ANY (v_flags),
                 unsubscribed_at = COALESCE(ct.unsubscribed_at, CASE WHEN 'unsubscribed_at' = ANY (v_flags) THEN v_contact.left_at END),
                 updated_at = now()
           WHERE ct.id = v_one AND ct.organization_id = v.organization_id
             AND (('do_not_contact' = ANY (v_flags) AND ct.do_not_contact IS DISTINCT FROM true)
                  OR ('unsubscribed_at' = ANY (v_flags) AND ct.unsubscribed_at IS NULL));
        EXCEPTION WHEN query_canceled OR OTHERS THEN   -- the others are carried; the note waits for this one
          v_failed := v_failed || v_one;
          v_error := SQLSTATE;
          v_wait := CASE WHEN SQLSTATE = '55P03' THEN 5 ELSE v_wait END;
        END;
        IF clock_timestamp() >= p_until THEN
          v_rest := ARRAY(SELECT t FROM unnest(v_want[i + 1:]) t WHERE NOT t = ANY (v_missed));
          EXIT;
        END IF;
      END LOOP;
      v_result := CASE WHEN cardinality(v_failed || v_rest) > 0 THEN NULL
                       WHEN cardinality(v_missed) = cardinality(v_want) THEN 'disconnected' ELSE 'carried' END;
    END IF;
  END IF;
  UPDATE public.crm_opt_out_notes n
     SET done_at = CASE WHEN v_result IS NOT NULL THEN now() END, result = v_result,
         targets = CASE WHEN v_result IS NULL THEN v_rest || v_failed ELSE n.targets END,
         missed = NULLIF(ARRAY(SELECT DISTINCT t FROM unnest(COALESCE(n.missed, '{}'::uuid[]) || COALESCE(v_missed, '{}'::uuid[])) t),
                         '{}'::uuid[])
   WHERE n.id = v.id;
  IF cardinality(v_failed) > 0 THEN
    PERFORM public.crm_opt_out_note_failed(v.id, v_error);
  END IF;
  RETURN COALESCE(v_result, CASE WHEN cardinality(v_failed) > 0 THEN 'waits' ELSE 'goes_on' END);
END;
$$;

-- The open notes in their order: at most p_limit (100) of them and p_seconds (0.4) a call, one call at a time (another one ends at
-- once); what is left waits for the next minute. All in the call's one transaction, so a contact that was set stays locked until
-- the call ends, and a call is short. A note that fails altogether stops none of the others; after one lock that was not had, the
-- call waits no longer for any. Answers how many notes were tried. What was done 30 days ago goes (before a contact is locked).
CREATE OR REPLACE FUNCTION public.crm_carry_opt_outs(p_limit integer DEFAULT 100, p_seconds numeric DEFAULT 0.4)
RETURNS integer
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = public, pg_temp
SET lock_timeout = '100ms'
AS $$
DECLARE
  v_until timestamptz;
  v_id bigint := 0;
  v_wait integer := 100;
  v_count integer := 0;
BEGIN
  IF NOT pg_try_advisory_xact_lock(hashtextextended('crm_carry_opt_outs', 0)) THEN
    RETURN 0;
  END IF;
  BEGIN
    DELETE FROM public.crm_opt_out_notes d WHERE d.id IN (
      SELECT n.id FROM public.crm_opt_out_notes n
       WHERE n.done_at < now() - interval '30 days' AND (n.missed IS NULL OR n.done_at < now() - interval '1 year') LIMIT 1000);
  EXCEPTION WHEN query_canceled OR OTHERS THEN   -- the next call tries again
    RAISE WARNING 'crm_carry_opt_outs: the old notes stay: %', SQLSTATE;
  END;
  v_until := clock_timestamp() + make_interval(secs => LEAST(GREATEST(COALESCE(p_seconds, 0.4), 0.01), 0.4));
  FOR i IN 1..LEAST(GREATEST(COALESCE(p_limit, 100), 1), 100) LOOP
    SELECT n.id INTO v_id FROM public.crm_opt_out_notes n
     WHERE n.done_at IS NULL AND n.run_after <= clock_timestamp() AND n.id > v_id ORDER BY n.id LIMIT 1;
    EXIT WHEN v_id IS NULL;
    v_count := v_count + 1;
    BEGIN
      IF public.crm_carry_opt_out_note(v_id, v_until, v_wait) = 'waits' THEN
        v_wait := 5;
      END IF;
    EXCEPTION WHEN query_canceled OR OTHERS THEN
      RAISE WARNING 'crm_carry_opt_outs: note % not carried: %', v_id, SQLSTATE;
      BEGIN
        PERFORM public.crm_opt_out_note_failed(v_id, SQLSTATE);
      EXCEPTION WHEN query_canceled OR OTHERS THEN   -- it stays open and due
        RAISE WARNING 'crm_carry_opt_outs: note % not put back: %', v_id, SQLSTATE;
      END;
    END;
    EXIT WHEN clock_timestamp() >= v_until;
  END LOOP;
  RETURN v_count;
END;
$$;

-- A connection that comes back (crm_connect, D37) joins its contacts again: what was opted out meanwhile, and still is, is
-- carried now to those it left out.
CREATE OR REPLACE FUNCTION public.crm_reopen_opt_out_notes()
RETURNS trigger
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = public, pg_temp
AS $$
BEGIN
  UPDATE public.crm_opt_out_notes n
     SET done_at = CASE WHEN o.still THEN NULL ELSE n.done_at END, result = CASE WHEN o.still THEN NULL ELSE 'superseded' END,
         tries = 0, run_after = now(), targets = n.missed, missed = NULL
    FROM (SELECT w.id, COALESCE(CASE w.flag WHEN 'do_not_contact' THEN ct.do_not_contact
                                            WHEN 'unsubscribed_at' THEN ct.unsubscribed_at IS NOT NULL ELSE true END, false) AS still
            FROM public.crm_opt_out_notes w
            LEFT JOIN public.contacts ct ON ct.id = w.contact_id AND ct.organization_id = w.organization_id
           WHERE w.organization_id = NEW.organization_id AND w.missed IS NOT NULL AND w.done_at IS NOT NULL) o
   WHERE n.id = o.id;
  RETURN NULL;
EXCEPTION WHEN OTHERS THEN   -- the sign-in stands
  RAISE WARNING 'crm_reopen_opt_out_notes: %: %', NEW.id, SQLSTATE;
  RETURN NULL;
END;
$$;

-- The remote merged p_from into p_into. The survivor is the record of p_into when that is linked; else the record of p_from,
-- whose link is copied to p_into (no hash: the next read writes it). A survivor that was merged on is followed to its end, and
-- what was merged into p_from before is pointed there too. The link of p_from stays at its own Sellton record, marked merged
-- and deleted there: a record whose only link is merged away is never made again there and stays under D33. When the two
-- Sellton records differ, one 'merged' issue names the one that is left without a live link, and an opt-out of either
-- contact is noted for the others and carried (at most 100 notes and 0.4 seconds, as a call of crm_carry_opt_outs; the rest, and what
-- cannot be written now, by its next call). Answers moved, joined (both were linked), already, not_linked or tombstoned. Nothing else of a
-- Sellton record is changed, and none is deleted.
CREATE OR REPLACE FUNCTION public.crm_move_link(
  p_organization_id text,
  p_connection_id   uuid,
  p_run_id          uuid,
  p_object          text,
  p_from            text,
  p_into            text
) RETURNS text
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = public, pg_temp
AS $$
DECLARE
  v_from public.crm_external_ids;
  v_into public.crm_external_ids;
  v_target text := p_into;
  v_next text;
  v_note bigint;
  v_wait integer := 100;
  v_until timestamptz;
  v_side_from uuid[];
  v_side_into uuid[];
  v_answer text := 'joined';
BEGIN
  PERFORM public.crm_connection_of(p_organization_id, p_connection_id);
  IF COALESCE(p_from, '') = '' OR COALESCE(p_into, '') = '' OR p_from = p_into THEN
    RAISE EXCEPTION 'crm_move_link: two remote ids are required' USING ERRCODE = '22023';
  END IF;
  IF p_run_id IS NOT NULL AND NOT EXISTS (
    SELECT 1 FROM public.crm_sync_runs r WHERE r.id = p_run_id AND r.connection_id = p_connection_id) THEN
    RAISE EXCEPTION 'crm_move_link: no such run of this connection' USING ERRCODE = 'P0002', DETAIL = 'run_not_found';
  END IF;
  -- merges of one connection and kind one after the other: a chain is read and written as one
  PERFORM pg_advisory_xact_lock(hashtext('crm_move_link:' || p_connection_id::text || ':' || p_object));
  PERFORM 1 FROM public.crm_external_ids x
   WHERE x.connection_id = p_connection_id AND x.object = p_object AND x.remote_id IN (p_from, p_into)
   ORDER BY x.id FOR UPDATE;
  SELECT * INTO v_from FROM public.crm_external_ids x
   WHERE x.connection_id = p_connection_id AND x.object = p_object AND x.remote_id = p_from;
  IF v_from.id IS NULL THEN RETURN 'not_linked'; END IF;
  FOR i IN 1..20 LOOP
    SELECT x.merged_into_remote_id INTO v_next FROM public.crm_external_ids x
     WHERE x.connection_id = p_connection_id AND x.object = p_object AND x.remote_id = v_target;
    EXIT WHEN v_next IS NULL;
    v_target := v_next;
    EXIT WHEN v_target = p_from;
  END LOOP;
  -- merged the other way round before, or into this one already: one of the two stays alive
  IF v_target = p_from OR v_from.merged_into_remote_id = v_target THEN RETURN 'already'; END IF;
  IF v_from.tombstoned_at IS NOT NULL THEN RETURN 'tombstoned'; END IF;
  SELECT * INTO v_into FROM public.crm_external_ids x
   WHERE x.connection_id = p_connection_id AND x.object = p_object AND x.remote_id = v_target FOR UPDATE;
  IF v_into.tombstoned_at IS NOT NULL THEN
    -- Sellton deleted the survivor: it is never made again (D23), so the merged record has no remote any more
    UPDATE public.crm_external_ids x
       SET remote_deleted_at = COALESCE(x.remote_deleted_at, now()), merged_into_remote_id = v_target, updated_at = now()
     WHERE x.id = v_from.id;
    RETURN 'tombstoned';
  END IF;
  IF v_into.id IS NULL THEN
    v_answer := 'moved';
    INSERT INTO public.crm_external_ids (organization_id, connection_id, object, sellton_id, remote_id, last_pulled_at,
                                         remote_owner_id, owner_frozen_at)
    VALUES (p_organization_id, p_connection_id, p_object, v_from.sellton_id, v_target, v_from.last_pulled_at,
            v_from.remote_owner_id, v_from.owner_frozen_at)
    ON CONFLICT (connection_id, object, remote_id) DO NOTHING
    RETURNING * INTO v_into;
    IF v_into.id IS NULL THEN   -- made in between
      SELECT * INTO v_into FROM public.crm_external_ids x
       WHERE x.connection_id = p_connection_id AND x.object = p_object AND x.remote_id = v_target;
      v_answer := 'joined';
    END IF;
  ELSE
    UPDATE public.crm_external_ids x SET remote_deleted_at = NULL, field_hash = NULL, updated_at = now()
     WHERE x.id = v_into.id AND x.remote_deleted_at IS NOT NULL;
  END IF;
  IF p_object = 'person' THEN   -- the two humans as they were, before they are joined
    v_side_from := v_from.sellton_id || COALESCE(public.crm_opt_out_group(p_organization_id, v_from.sellton_id, true), '{}'::uuid[]);
    v_side_into := v_into.sellton_id || COALESCE(public.crm_opt_out_group(p_organization_id, v_into.sellton_id, true), '{}'::uuid[]);
  END IF;
  IF v_into.sellton_id <> v_from.sellton_id THEN
    INSERT INTO public.crm_sync_issues (organization_id, connection_id, run_id, object, remote_id, kind, reason,
                                        sellton_id)
    VALUES (p_organization_id, p_connection_id, p_run_id, p_object, p_from, 'merged',
            left(format('merged_into=%s', v_target), 300), v_from.sellton_id);
  END IF;
  UPDATE public.crm_external_ids x
     SET merged_into_remote_id = v_target, remote_deleted_at = COALESCE(x.remote_deleted_at, now()),
         created_run_id = NULL, updated_at = now()
   WHERE x.id = v_from.id;
  UPDATE public.crm_external_ids x SET merged_into_remote_id = v_target, updated_at = now()
   WHERE x.connection_id = p_connection_id AND x.object = p_object AND x.merged_into_remote_id = p_from;
  IF p_object = 'person' AND NOT v_side_into && v_side_from THEN
    v_until := clock_timestamp() + interval '400 milliseconds';
    -- what either side holds now goes to the other side; a minute later both are looked at once more, for an opt-out that was
    -- being written while the two were joined (its trigger saw no merge, and this call not its flag)
    FOR v_note IN
      WITH sides AS (
        SELECT t AS id, v_side_into AS others FROM unnest(v_side_from) t
        UNION ALL SELECT t, v_side_from FROM unnest(v_side_into) t
      ), made AS (
        INSERT INTO public.crm_opt_out_notes (organization_id, contact_id, flag, seen, targets, run_after)
        SELECT p_organization_id, ct.id, f.flag,
               CASE WHEN f.flag = 'check' THEN (SELECT array_remove(ARRAY[
                 CASE WHEN bool_or(h.do_not_contact) THEN 'do_not_contact' END,
                 CASE WHEN bool_or(h.unsubscribed_at IS NOT NULL) THEN 'unsubscribed_at' END], NULL)
                   FROM public.contacts h WHERE h.organization_id = p_organization_id AND h.id = ANY (v_side_from || v_side_into))
                    ELSE '{}'::text[] END,
               s.others, CASE WHEN f.flag = 'check' THEN now() + interval '1 minute' ELSE now() END
          FROM sides s
          JOIN public.contacts ct ON ct.id = s.id AND ct.organization_id = p_organization_id
         CROSS JOIN LATERAL (VALUES ('do_not_contact', COALESCE(ct.do_not_contact, false)),
                                    ('unsubscribed_at', ct.unsubscribed_at IS NOT NULL), ('check', true)) AS f(flag, holds)
         WHERE f.holds
        RETURNING id, flag)
      SELECT m.id FROM made m WHERE m.flag <> 'check' ORDER BY m.id LIMIT 100
    LOOP
      BEGIN
        IF public.crm_carry_opt_out_note(v_note, v_until, v_wait) = 'waits' THEN
          v_wait := 5;
        END IF;
      EXCEPTION WHEN query_canceled OR OTHERS THEN   -- the next run carries it
        RAISE WARNING 'crm_move_link: opt-out note % not carried: %', v_note, SQLSTATE;
      END;
      EXIT WHEN clock_timestamp() >= v_until;
    END LOOP;
  END IF;
  RETURN v_answer;
END;
$$;

-- A record whose link was merged away still counts as synced (D33): the remote knows it under the survivor's id, and
-- Sellton's automation leaves it alone. 505's bodies, one condition more.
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
      AND (e.remote_deleted_at IS NULL OR e.merged_into_remote_id IS NOT NULL)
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
        AND (e.remote_deleted_at IS NULL OR e.merged_into_remote_id IS NOT NULL)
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

-- 4. When a record was read ---------------------------------------------------------------------------------------------
ALTER TABLE public.crm_external_ids ADD COLUMN IF NOT EXISTS remote_read_at timestamptz;
COMMENT ON COLUMN public.crm_external_ids.remote_read_at IS
  'When the record was asked from the remote for the last pull that wrote it (the engine stamps it, a second early). A remote change after this moment is not in Sellton. NULL: not known, read last_pulled_at. 502''s owner pair writes and 503''s functions leave it alone: they read nothing from the remote.';

-- 5. The sealed basic-auth password ---------------------------------------------------------------------------------------
ALTER TABLE public.crm_connections
  ADD COLUMN IF NOT EXISTS webhook_secret_ciphertext text
    CHECK (webhook_secret_ciphertext IS NULL OR webhook_secret_ciphertext LIKE 'v1:%');
COMMENT ON COLUMN public.crm_connections.webhook_secret_ciphertext IS
  'The webhooks'' generated basic-auth password, AES-256-GCM "v1:<iv b64>:<ciphertext+tag b64>", associated data "<organization_id>:<id>:<provider>:webhook". Only the engine opens it; the receiver checks webhook_secret_hash.';

CREATE OR REPLACE FUNCTION public.crm_set_webhook_secret(
  p_organization_id   text,
  p_connection_id     uuid,
  p_secret_ciphertext text
) RETURNS void
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = public, pg_temp
AS $$
BEGIN
  PERFORM public.crm_connection_of(p_organization_id, p_connection_id);
  -- of a disconnected connection it is only taken away
  UPDATE public.crm_connections c SET webhook_secret_ciphertext = p_secret_ciphertext, updated_at = now()
   WHERE c.id = p_connection_id AND (p_secret_ciphertext IS NULL OR c.status <> 'disconnected');
END;
$$;

-- The receiver's address of this connection, written before the first webhook is made: webhooks that were made and whose
-- ids were never stored (a worker that died in between) are found at the remote by it. NULL takes it away.
CREATE OR REPLACE FUNCTION public.crm_set_webhook_url(
  p_organization_id text,
  p_connection_id   uuid,
  p_url             text
) RETURNS void
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = public, pg_temp
AS $$
BEGIN
  PERFORM public.crm_connection_of(p_organization_id, p_connection_id);
  IF p_url IS NOT NULL AND (p_url NOT LIKE 'https://%' OR length(p_url) > 500) THEN
    RAISE EXCEPTION 'crm_set_webhook_url: an https address of at most 500 characters' USING ERRCODE = '22023';
  END IF;
  UPDATE public.crm_connections c
     SET settings = CASE WHEN p_url IS NULL THEN c.settings - 'webhook_url'
                         ELSE c.settings || jsonb_build_object('webhook_url', p_url) END, updated_at = now()
   WHERE c.id = p_connection_id AND (p_url IS NULL OR c.status <> 'disconnected');
END;
$$;

-- 501's function; the webhooks' password goes with the token.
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
     SET secret_ciphertext = NULL, refresh_token_ciphertext = NULL, secret_expires_at = NULL,
         webhook_secret_ciphertext = NULL, updated_at = now()
   WHERE c.id = p_connection_id;
END;
$$;

-- 6. Retention ------------------------------------------------------------------------------------------------------------
-- 502's function and the raw text; an event nobody has read (a paused connection) is kept 30 days.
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
  v_events integer; v_outbox integer; v_audit integer; v_cut integer; v_staged integer; v_budget integer; v_raw integer;
BEGIN
  IF NULLIF(btrim(p_organization_id), '') IS NULL THEN
    RAISE EXCEPTION 'purge_crm_sync: workspace is required' USING ERRCODE = '22023';
  END IF;

  DELETE FROM public.crm_webhook_events e WHERE e.id IN (
    SELECT id FROM public.crm_webhook_events
     WHERE organization_id = p_organization_id AND received_at < p_now - interval '14 days'
       AND (processed_at IS NOT NULL OR received_at < p_now - interval '30 days') LIMIT v_batch);
  GET DIAGNOSTICS v_events = ROW_COUNT;

  -- the raw text of a delivery that could not be read is kept 3 days; every other one is cleared when it is read
  UPDATE public.crm_webhook_events e SET raw = NULL, headers = NULL WHERE e.id IN (
    SELECT id FROM public.crm_webhook_events
     WHERE organization_id = p_organization_id AND raw IS NOT NULL
       AND processed_at < p_now - interval '3 days' LIMIT v_batch);
  GET DIAGNOSTICS v_raw = ROW_COUNT;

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
                            'payloads_cut', v_cut, 'staging_deleted', v_staged, 'budget', v_budget,
                            'raw_cut', v_raw);
END;
$$;

-- What has ended and nobody reads any more, 30 days after it ended, at most p_batch rows of each table a call: done and
-- failed jobs (not one an import names); webhook runs with their staged rows (a run of which a staged row was never
-- resolved stays, and so does one an audit row names; a row that came after a skipped row of its record stays with it, or the
-- old skip would be the newest again); attempts of a create (507) whose record is linked, or whose connection ended. Never a
-- waiting or running row, never an audit row. Of the skips of one state of a record the older ones, a day after they were made.
CREATE OR REPLACE FUNCTION public.purge_crm_ended(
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
  v_before timestamptz := p_now - interval '30 days';
  v_jobs integer; v_staged integer; v_runs integer; v_skips integer; v_attempts integer := 0;
BEGIN
  IF NULLIF(btrim(p_organization_id), '') IS NULL OR p_now IS NULL OR p_now > now() + interval '1 minute' THEN
    RAISE EXCEPTION 'purge_crm_ended: a workspace and a time that is not ahead are required' USING ERRCODE = '22023';
  END IF;
  DELETE FROM public.crm_jobs j WHERE j.id IN (
    SELECT x.id FROM public.crm_jobs x
     WHERE x.organization_id = p_organization_id AND x.status IN ('done', 'failed') AND x.finished_at < v_before
       AND NOT EXISTS (SELECT 1 FROM public.crm_imports i WHERE i.job_id = x.id)
     ORDER BY x.finished_at LIMIT v_batch);
  GET DIAGNOSTICS v_jobs = ROW_COUNT;

  DELETE FROM public.crm_sync_records s WHERE s.id IN (
    SELECT r.id FROM public.crm_sync_runs w
      JOIN public.crm_sync_records r ON r.run_id = w.id AND r.resolved_at IS NOT NULL
     WHERE w.organization_id = p_organization_id AND w.mode = 'webhook' AND w.status IN ('done', 'failed')
       AND w.finished_at < v_before
       AND NOT EXISTS (SELECT 1 FROM public.crm_sync_records s
                        WHERE s.connection_id = r.connection_id AND s.object = r.object AND s.remote_id = r.remote_id
                          AND s.id < r.id AND s.skip_reason IS NOT NULL)
     LIMIT v_batch);
  GET DIAGNOSTICS v_staged = ROW_COUNT;

  DELETE FROM public.crm_sync_runs w WHERE w.id IN (
    SELECT x.id FROM public.crm_sync_runs x
     WHERE x.organization_id = p_organization_id AND x.mode = 'webhook' AND x.status IN ('done', 'failed')
       AND x.finished_at < v_before
       AND NOT EXISTS (SELECT 1 FROM public.crm_sync_records r WHERE r.run_id = x.id)
       AND NOT EXISTS (SELECT 1 FROM public.crm_sync_audit a WHERE a.run_id = x.id)
     ORDER BY x.finished_at LIMIT v_batch);
  GET DIAGNOSTICS v_runs = ROW_COUNT;

  -- of the skips of one state of a record only the newest counts (crm_skipped_to_retry)
  DELETE FROM public.crm_sync_records d WHERE d.id IN (
    SELECT r.id FROM public.crm_sync_records r
     WHERE r.organization_id = p_organization_id AND r.skip_reason IS NOT NULL AND r.resolved_at < p_now - interval '1 day'
       AND EXISTS (SELECT 1 FROM public.crm_sync_records n
                    WHERE n.connection_id = r.connection_id AND n.object = r.object AND n.remote_id = r.remote_id AND n.id > r.id
                      AND n.skip_reason IS NOT NULL AND n.resolved_at IS NOT NULL AND n.raw_hash IS NOT DISTINCT FROM r.raw_hash
                      AND COALESCE(n.skip_tries, 0) >= COALESCE(r.skip_tries, 0))
     LIMIT v_batch);
  GET DIAGNOSTICS v_skips = ROW_COUNT;

  IF to_regclass('public.crm_create_attempts') IS NOT NULL THEN   -- 507's
    EXECUTE $q$
      DELETE FROM public.crm_create_attempts d
       WHERE (d.connection_id, d.object, d.sellton_id) IN (
         SELECT a.connection_id, a.object, a.sellton_id FROM public.crm_create_attempts a
          WHERE a.organization_id = $1 AND a.started_at < $2
            AND (EXISTS (SELECT 1 FROM public.crm_external_ids x
                          WHERE x.connection_id = a.connection_id AND x.organization_id = $1 AND x.object = a.object
                            AND x.sellton_id = a.sellton_id)
                 OR EXISTS (SELECT 1 FROM public.crm_connections c
                             WHERE c.id = a.connection_id AND c.status = 'disconnected' AND c.disconnected_at < $2))
          LIMIT $3)
    $q$ USING p_organization_id, v_before, v_batch;
    GET DIAGNOSTICS v_attempts = ROW_COUNT;
  END IF;
  RETURN jsonb_build_object('jobs', v_jobs, 'webhook_staged', v_staged, 'webhook_runs', v_runs, 'skips', v_skips,
                            'create_attempts', v_attempts);
END;
$$;

-- Every workspace, batch after batch in turn until nothing is left or p_seconds are over (one transaction stays short, the
-- next run goes on); the faults of one never stop the others. Every five minutes of one hour of the night by pg_cron.
CREATE OR REPLACE FUNCTION public.purge_crm_ended_all(p_batch integer DEFAULT 1000, p_seconds numeric DEFAULT 5)
RETURNS integer
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = public, pg_temp
AS $$
DECLARE
  v_until timestamptz := clock_timestamp() + make_interval(secs => LEAST(GREATEST(COALESCE(p_seconds, 5), 0), 60));
  v_orgs text[];
  v_more text[];
  v_org text;
  v_count integer := 0;
  v_done integer;
BEGIN
  SELECT array_agg(o.id ORDER BY random()) INTO v_orgs FROM public.organization o
   WHERE EXISTS (SELECT 1 FROM public.crm_jobs j
                  WHERE j.organization_id = o.id AND j.status IN ('done', 'failed')
                    AND j.finished_at < now() - interval '30 days')
      OR EXISTS (SELECT 1 FROM public.crm_sync_runs w
                  WHERE w.organization_id = o.id AND w.mode = 'webhook' AND w.status IN ('done', 'failed')
                    AND w.finished_at < now() - interval '30 days')
      OR EXISTS (SELECT 1 FROM public.crm_sync_records r
                  WHERE r.organization_id = o.id AND r.skip_tries > 1 AND r.resolved_at < now() - interval '1 day');
  v_count := COALESCE(cardinality(v_orgs), 0);
  WHILE COALESCE(cardinality(v_orgs), 0) > 0 LOOP
    v_more := '{}'::text[];
    FOREACH v_org IN ARRAY v_orgs LOOP
      BEGIN
        SELECT sum(e.value::integer) INTO v_done
          FROM jsonb_each_text(public.purge_crm_ended(v_org, now(), p_batch)) e;
        IF v_done > 0 THEN v_more := v_more || v_org; END IF;
      EXCEPTION WHEN OTHERS THEN
        RAISE WARNING 'purge_crm_ended_all: % %', SQLSTATE, SQLERRM;
      END;
      IF clock_timestamp() >= v_until THEN RETURN v_count; END IF;
    END LOOP;
    v_orgs := v_more;
  END LOOP;
  RETURN v_count;
END;
$$;

-- Rights: service role only -----------------------------------------------------------------------------------------------
DO $$
DECLARE
  f text;
BEGIN
  FOREACH f IN ARRAY ARRAY[
    'public.crm_webhook_safe_headers(text, jsonb)',
    'public.crm_store_webhook_events(text, uuid, jsonb)',
    'public.crm_claim_webhook_events(text, uuid, integer)',
    'public.crm_finish_webhook_events(text, uuid, jsonb)',
    'public.crm_webhook_queue_jobs()',
    'public.crm_stage_records(text, uuid, uuid, text, jsonb)',
    'public.crm_set_links_deleted(text, uuid, uuid, text, text[], boolean)',
    'public.crm_move_link(text, uuid, uuid, text, text, text)',
    'public.crm_set_webhook_secret(text, uuid, text)',
    'public.crm_set_webhook_url(text, uuid, text)',
    'public.crm_deal_is_synced(text, uuid)',
    'public.crm_aged_open_deals(text[], timestamptz, integer, uuid, boolean)',
    'public.purge_crm_ended(text, timestamptz, integer)',
    'public.purge_crm_ended_all(integer, numeric)',
    'public.crm_note_opt_out()',
    'public.crm_opt_out_group(text, uuid, boolean)',
    'public.crm_opt_out_note_failed(bigint, text)',
    'public.crm_reopen_opt_out_notes()',
    'public.crm_carry_opt_out_note(bigint, timestamptz, integer)',
    'public.crm_carry_opt_outs(integer, numeric)',
    'public.crm_clear_connection_secret(text, uuid)',
    'public.purge_crm_sync(text, timestamptz, integer)'
  ] LOOP
    EXECUTE format('REVOKE ALL ON FUNCTION %s FROM PUBLIC, anon, authenticated', f);
    EXECUTE format('GRANT EXECUTE ON FUNCTION %s TO service_role', f);
  END LOOP;
END;
$$;

-- The schedule (idempotent; as 487).
DO $$
BEGIN
  IF to_regnamespace('cron') IS NULL THEN
    RAISE NOTICE '506: pg_cron is not installed here; the webhook schedule is not created';
    RETURN;
  END IF;
  IF EXISTS (SELECT 1 FROM cron.job WHERE jobname = 'sellton-crm-webhook-events') THEN
    PERFORM cron.unschedule('sellton-crm-webhook-events');
  END IF;
  PERFORM cron.schedule('sellton-crm-webhook-events', '* * * * *',
                        $cron$SELECT public.crm_webhook_queue_jobs();$cron$);
  IF EXISTS (SELECT 1 FROM cron.job WHERE jobname = 'sellton-crm-purge-ended') THEN
    PERFORM cron.unschedule('sellton-crm-purge-ended');
  END IF;
  PERFORM cron.schedule('sellton-crm-purge-ended', '3-58/5 3 * * *',
                        $cron$SELECT public.purge_crm_ended_all();$cron$);
  IF EXISTS (SELECT 1 FROM cron.job WHERE jobname = 'sellton-crm-opt-out-notes') THEN
    PERFORM cron.unschedule('sellton-crm-opt-out-notes');
  END IF;
  PERFORM cron.schedule('sellton-crm-opt-out-notes', '* * * * *', $cron$SELECT public.crm_carry_opt_outs();$cron$);
END;
$$;

-- Last: what takes a lock on a table others write (each index build blocks its writers, a trigger the writers of its table), so
-- that no lock is held while the rest of this file runs.
CREATE INDEX IF NOT EXISTS idx_crm_webhook_events_raw
  ON public.crm_webhook_events (organization_id, processed_at) WHERE raw IS NOT NULL;
CREATE INDEX IF NOT EXISTS idx_crm_webhook_events_worn
  ON public.crm_webhook_events (connection_id, id) WHERE processed_at IS NULL AND attempts >= 5;
CREATE INDEX IF NOT EXISTS idx_crm_external_ids_merged
  ON public.crm_external_ids (connection_id, object, merged_into_remote_id) WHERE merged_into_remote_id IS NOT NULL;
CREATE INDEX IF NOT EXISTS idx_crm_jobs_ended
  ON public.crm_jobs (organization_id, finished_at) WHERE status IN ('done', 'failed');
CREATE INDEX IF NOT EXISTS idx_crm_sync_runs_webhook_ended
  ON public.crm_sync_runs (organization_id, finished_at) WHERE mode = 'webhook' AND status IN ('done', 'failed');
CREATE INDEX IF NOT EXISTS idx_crm_sync_records_run ON public.crm_sync_records (run_id);
CREATE INDEX IF NOT EXISTS idx_crm_sync_audit_run ON public.crm_sync_audit (run_id) WHERE run_id IS NOT NULL;
CREATE INDEX IF NOT EXISTS idx_crm_imports_job ON public.crm_imports (job_id) WHERE job_id IS NOT NULL;
CREATE INDEX IF NOT EXISTS idx_crm_imports_run ON public.crm_imports (run_id) WHERE run_id IS NOT NULL;
CREATE INDEX IF NOT EXISTS idx_crm_sync_cursors_run ON public.crm_sync_cursors (run_id) WHERE run_id IS NOT NULL;
CREATE INDEX IF NOT EXISTS idx_crm_sync_records_org_skips
  ON public.crm_sync_records (organization_id, resolved_at) WHERE skip_reason IS NOT NULL;

DROP TRIGGER IF EXISTS trg_crm_note_opt_out ON public.contacts;
CREATE TRIGGER trg_crm_note_opt_out
  AFTER UPDATE OF do_not_contact, unsubscribed_at ON public.contacts
  FOR EACH ROW
  WHEN ((COALESCE(NEW.do_not_contact, false) AND NOT COALESCE(OLD.do_not_contact, false))
        OR (NEW.unsubscribed_at IS NOT NULL AND OLD.unsubscribed_at IS NULL))
  EXECUTE FUNCTION public.crm_note_opt_out();

DROP TRIGGER IF EXISTS trg_crm_reopen_opt_out_notes ON public.crm_connections;
CREATE TRIGGER trg_crm_reopen_opt_out_notes
  AFTER UPDATE OF status ON public.crm_connections
  FOR EACH ROW
  WHEN (OLD.status = 'disconnected' AND NEW.status <> 'disconnected')
  EXECUTE FUNCTION public.crm_reopen_opt_out_notes();

NOTIFY pgrst, 'reload schema';
