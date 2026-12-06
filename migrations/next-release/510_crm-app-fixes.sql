-- ============================================================
-- Migration: 510_crm-app-fixes
-- Date:      2026-12-03
-- Purpose:   What the app's side of the connectors needs from the database (review of selltonai #1068 and #1069, findings
--            4, 6, 7, 9 and 12). Vendor neutral.
--            1. crm_oauth_states with crm_oauth_state_create and crm_oauth_state_take: the one-time state of a sign-in. Only
--               its sha256 is kept, at most 10 minutes; taking it deletes it, so it is used once.
--            2. crm_receive_webhook: the receiver's one entry. At most 5,000 unread deliveries a connection; the next one is
--               refused (54000, too_many_unread: the app answers 429). crm_store_webhook_events itself has no such limit:
--               the engine stores through it what it read.
--            3. crm_close_connection: a disconnect that first lets the engine remove the webhooks. The connection is
--               disconnected at once; its sealed sign-in stays (closing_until, 24 hours) until the unregister job
--               (closing_job_id) has ended, then crm_sweep_closing clears it (pg_cron, every 5 minutes). Nothing to remove,
--               or a sign-in that does not work: cleared at once. A connection that comes back ends its closing.
--            4. crm_save_connection_maps and crm_set_user_pairs: what the screen saves in one go is saved whole or not at all.
-- Projects:  selltonai-database/supabase (owner); selltonai api/crm-connect (calls 1 to 4); selltonai-modal crm_connect
--            (runs the job of 3: webhook_process with action unregister and closing true, also when disconnected).
-- Contract:  Additive. No function of an earlier migration is changed. docs/CONTRACT_CRM.md 9.13.
-- Depends:   480, 481, 501, 502, 505, 506. Merged after 506 to 509.
-- Rollback:  rollback/510_crm-app-fixes.rollback.sql
-- ============================================================

SET LOCAL lock_timeout = '10s';

-- 1. The state of an OAuth sign-in ------------------------------------------------------------------------------------------
CREATE TABLE IF NOT EXISTS public.crm_oauth_states (
  state_sha256    text PRIMARY KEY CHECK (state_sha256 ~ '^[0-9a-f]{64}$'),
  organization_id text NOT NULL REFERENCES public.organization(id) ON DELETE CASCADE,
  user_id         text NOT NULL CHECK (btrim(user_id) <> ''),
  provider        text NOT NULL,
  created_at      timestamptz NOT NULL DEFAULT now(),
  expires_at      timestamptz NOT NULL,
  CONSTRAINT crm_oauth_states_ten_minutes CHECK (expires_at <= created_at + interval '10 minutes')
);
CREATE INDEX IF NOT EXISTS idx_crm_oauth_states_expires ON public.crm_oauth_states (expires_at);
CREATE INDEX IF NOT EXISTS idx_crm_oauth_states_organization ON public.crm_oauth_states (organization_id, user_id);
ALTER TABLE public.crm_oauth_states ENABLE ROW LEVEL SECURITY;

-- At most 20 open states a person of a workspace: the oldest go.
CREATE OR REPLACE FUNCTION public.crm_oauth_state_create(
  p_organization_id text,
  p_user_id         text,
  p_provider        text,
  p_state_sha256    text,
  p_seconds         integer DEFAULT 600
) RETURNS void
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = public, pg_temp
AS $$
BEGIN
  IF NULLIF(btrim(p_organization_id), '') IS NULL OR NULLIF(btrim(p_user_id), '') IS NULL
     OR lower(p_state_sha256) !~ '^[0-9a-f]{64}$' OR p_state_sha256 IS NULL
     OR COALESCE(p_seconds, 0) NOT BETWEEN 1 AND 600 OR NOT COALESCE(public.crm_provider_is_crm(p_provider), false) THEN
    RAISE EXCEPTION 'crm_oauth_state_create: workspace, person, connector, sha256 and 1 to 600 seconds are required'
      USING ERRCODE = '22023';
  END IF;
  IF NOT EXISTS (SELECT 1 FROM public.organization o WHERE o.id = p_organization_id) THEN
    RAISE EXCEPTION 'crm_oauth_state_create: no such workspace' USING ERRCODE = 'P0002';
  END IF;
  DELETE FROM public.crm_oauth_states s
   WHERE s.state_sha256 IN (SELECT e.state_sha256 FROM public.crm_oauth_states e WHERE e.expires_at <= now()
                             ORDER BY e.expires_at LIMIT 200 FOR UPDATE SKIP LOCKED);
  DELETE FROM public.crm_oauth_states s
   WHERE s.state_sha256 IN (SELECT e.state_sha256 FROM public.crm_oauth_states e
                             WHERE e.organization_id = p_organization_id AND e.user_id = btrim(p_user_id)
                             ORDER BY e.created_at DESC, e.state_sha256 OFFSET 19);
  INSERT INTO public.crm_oauth_states (state_sha256, organization_id, user_id, provider, expires_at)
  VALUES (lower(p_state_sha256), p_organization_id, btrim(p_user_id), p_provider, now() + make_interval(secs => p_seconds));
END;
$$;

-- Once, whoever asks: the row is deleted and answered; an old one is deleted and not answered. The caller compares the
-- workspace, the person and the connector.
CREATE OR REPLACE FUNCTION public.crm_oauth_state_take(
  p_state_sha256 text
) RETURNS TABLE (organization_id text, user_id text, provider text)
LANGUAGE sql
VOLATILE
SECURITY DEFINER
SET search_path = public, pg_temp
AS $$
  WITH taken AS (
    DELETE FROM public.crm_oauth_states s WHERE s.state_sha256 = lower(p_state_sha256)
    RETURNING s.organization_id, s.user_id, s.provider, s.expires_at
  )
  SELECT t.organization_id, t.user_id, t.provider FROM taken t WHERE t.expires_at > now()
$$;

-- 2. Receiving a webhook ----------------------------------------------------------------------------------------------------
CREATE OR REPLACE FUNCTION public.crm_webhook_unread_limit()
RETURNS integer
LANGUAGE sql
IMMUTABLE
AS $$ SELECT 5000 $$;

-- One delivery as it came. Deliveries at the same moment may pass the limit by their number.
CREATE OR REPLACE FUNCTION public.crm_receive_webhook(
  p_organization_id text,
  p_connection_id   uuid,
  p_raw             text,
  p_headers         jsonb
) RETURNS jsonb
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = public, pg_temp
AS $$
DECLARE
  v_unread integer;
BEGIN
  IF p_raw IS NULL THEN
    RAISE EXCEPTION 'crm_receive_webhook: the delivery is required' USING ERRCODE = '22023';
  END IF;
  PERFORM public.crm_connection_of(p_organization_id, p_connection_id);
  SELECT count(*) INTO v_unread FROM (
    (SELECT 1 FROM public.crm_webhook_events e
      WHERE e.connection_id = p_connection_id AND e.processed_at IS NULL AND e.object IS NULL
      LIMIT public.crm_webhook_unread_limit())
    UNION ALL
    -- one too large to keep is ended as it is stored: it counts for a day, else there would be no limit for them
    (SELECT 1 FROM public.crm_webhook_events e
      WHERE e.organization_id = p_organization_id AND e.connection_id = p_connection_id
        AND e.received_at > now() - interval '24 hours' AND e.error_code = 'raw_too_large'
      LIMIT public.crm_webhook_unread_limit())) u;
  IF v_unread >= public.crm_webhook_unread_limit() THEN
    RAISE EXCEPTION 'crm_receive_webhook: too many unread deliveries' USING ERRCODE = '54000', DETAIL = 'too_many_unread';
  END IF;
  RETURN public.crm_store_webhook_events(p_organization_id, p_connection_id,
                                         jsonb_build_array(jsonb_build_object('raw', p_raw, 'headers', p_headers)));
END;
$$;

-- 3. Closing a connection ---------------------------------------------------------------------------------------------------
ALTER TABLE public.crm_connections
  ADD COLUMN IF NOT EXISTS closing_until  timestamptz,
  ADD COLUMN IF NOT EXISTS closing_job_id uuid;

COMMENT ON COLUMN public.crm_connections.closing_until IS
  'Disconnected, and its sealed sign-in is kept until the unregister job (closing_job_id) has ended, at the latest until then.';

CREATE INDEX IF NOT EXISTS idx_crm_connections_closing
  ON public.crm_connections (closing_until) WHERE closing_until IS NOT NULL;

-- Answers {closing: the sign-in is kept for the unregister job, job_id}. A connection that needs a new sign-in: here its
-- secrets are cleared at once, for no job could sign in; there its webhooks stay, named in the settings, answered 410, and
-- made anew by the next connect of the same account. A job that is making webhooks now ends within 10
-- minutes (a worker's whole time); the unregister waits for that.
CREATE OR REPLACE FUNCTION public.crm_close_connection(
  p_organization_id text,
  p_connection_id   uuid,
  p_actor_user_id   text
) RETURNS jsonb
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = public, pg_temp
AS $$
DECLARE
  v public.crm_connections;
  v_setup text := 'webhook_setup:' || p_connection_id::text;
  v_made boolean;
  v_making boolean;
  v_job uuid;
BEGIN
  PERFORM public.crm_connection_of(p_organization_id, p_connection_id);
  SELECT * INTO v FROM public.crm_connections c
   WHERE c.id = p_connection_id AND c.organization_id = p_organization_id FOR UPDATE;
  IF v.status = 'disconnected' AND v.closing_until > now() THEN
    RETURN jsonb_build_object('closing', true, 'job_id', v.closing_job_id);
  END IF;
  v_making := EXISTS (SELECT 1 FROM public.crm_jobs j WHERE j.organization_id = p_organization_id
                       AND j.dedupe_key = v_setup AND j.status = 'running');
  v_made := (jsonb_typeof(v.settings->'webhook_ids') = 'array' AND jsonb_array_length(v.settings->'webhook_ids') > 0)
            OR NULLIF(v.settings->>'webhook_url', '') IS NOT NULL;
  PERFORM public.crm_disconnect(p_organization_id, p_connection_id, p_actor_user_id);
  IF v.status = 'active' AND v.secret_ciphertext IS NOT NULL AND (v_made OR v_making) THEN
    BEGIN
      SELECT j.id INTO v_job FROM public.crm_enqueue_job(
        p_organization_id, 'webhook_process',
        jsonb_build_object('source', 'crm_connect', 'connection_id', p_connection_id, 'workspace_id', p_organization_id,
                           'action', 'unregister', 'closing', true),
        -- the moment of this close: a connection that came back while its unregister job ran, and is closed again, must not
        -- be given that job, which may have left the webhooks as they are
        format('webhook_close:%s:%s', p_connection_id, (extract(epoch FROM clock_timestamp()) * 1000000)::bigint),
        CASE WHEN v_making THEN now() + interval '10 minutes' ELSE now() END) j;
    EXCEPTION WHEN OTHERS THEN
      -- a job that cannot be queued never holds up a disconnect
      RAISE WARNING 'crm_close_connection: connection % not queued: % %', p_connection_id, SQLSTATE, SQLERRM;
      v_job := NULL;
    END;
  END IF;
  IF v_job IS NULL THEN
    PERFORM public.crm_clear_connection_secret(p_organization_id, p_connection_id);
    RETURN jsonb_build_object('closing', false, 'job_id', NULL);
  END IF;
  UPDATE public.crm_connections c
     SET closing_until = now() + interval '24 hours', closing_job_id = v_job, updated_at = now()
   WHERE c.id = p_connection_id;
  RETURN jsonb_build_object('closing', true, 'job_id', v_job);
END;
$$;

-- Clears what closing connections kept: the job has ended (or is gone), or the day is over. Answers how many.
CREATE OR REPLACE FUNCTION public.crm_sweep_closing()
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
    SELECT c.id, c.organization_id, c.closing_job_id
      FROM public.crm_connections c
     WHERE c.closing_until IS NOT NULL AND c.status = 'disconnected'
       AND (c.closing_until <= now()
            OR NOT EXISTS (SELECT 1 FROM public.crm_jobs j
                            WHERE j.id = c.closing_job_id AND j.status IN ('waiting', 'running')))
     ORDER BY c.closing_until
     LIMIT 500
       FOR UPDATE SKIP LOCKED
  LOOP
    PERFORM public.crm_clear_connection_secret(v_row.organization_id, v_row.id);
    UPDATE public.crm_jobs j
       SET status = 'failed', error_code = 'disconnected', finished_at = now(), updated_at = now()
     WHERE j.id = v_row.closing_job_id AND j.organization_id = v_row.organization_id AND j.status = 'waiting';
    UPDATE public.crm_connections c SET closing_until = NULL, closing_job_id = NULL WHERE c.id = v_row.id;
    v_count := v_count + 1;
  END LOOP;
  DELETE FROM public.crm_oauth_states s WHERE s.expires_at <= now();
  RETURN v_count;
END;
$$;

-- A connection that comes back is not closing any more; an unregister that waits is not run (a running one sees the status).
CREATE OR REPLACE FUNCTION public.crm_end_closing()
RETURNS trigger
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = public, pg_temp
AS $$
BEGIN
  UPDATE public.crm_jobs j
     SET status = 'failed', error_code = 'reconnected', finished_at = now(), updated_at = now()
   WHERE j.id = OLD.closing_job_id AND j.organization_id = OLD.organization_id AND j.status = 'waiting';
  NEW.closing_until := NULL;
  NEW.closing_job_id := NULL;
  RETURN NEW;
END;
$$;

DROP TRIGGER IF EXISTS trg_crm_end_closing ON public.crm_connections;
CREATE TRIGGER trg_crm_end_closing
  BEFORE UPDATE OF status ON public.crm_connections
  FOR EACH ROW
  WHEN (OLD.status = 'disconnected' AND NEW.status <> 'disconnected' AND OLD.closing_until IS NOT NULL)
  EXECUTE FUNCTION public.crm_end_closing();

-- 4. Saved whole or not at all ----------------------------------------------------------------------------------------------
-- p_maps [{kind, rows}]: each kind once, its rows as crm_set_field_maps takes them. A refusal of one leaves everything as it
-- was, the settings too.
CREATE OR REPLACE FUNCTION public.crm_save_connection_maps(
  p_organization_id text,
  p_connection_id   uuid,
  p_settings        jsonb,
  p_maps            jsonb,
  p_actor_user_id   text
) RETURNS jsonb
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = public, pg_temp
AS $$
DECLARE
  v_map jsonb;
  v_settings jsonb;
BEGIN
  PERFORM public.crm_connection_of(p_organization_id, p_connection_id);
  IF p_maps IS NULL OR jsonb_typeof(p_maps) <> 'array' OR jsonb_array_length(p_maps) > 20
     OR EXISTS (SELECT 1 FROM jsonb_array_elements(p_maps) m WHERE jsonb_typeof(m) <> 'object' OR m->>'kind' IS NULL)
     OR (SELECT count(DISTINCT m->>'kind') <> count(*) FROM jsonb_array_elements(p_maps) m) THEN
    RAISE EXCEPTION 'crm_save_connection_maps: an array of {kind, rows}, each kind once, is required' USING ERRCODE = '22023';
  END IF;
  PERFORM 1 FROM public.crm_connections c WHERE c.id = p_connection_id AND c.organization_id = p_organization_id FOR UPDATE;
  v_settings := public.crm_set_connection_settings(p_organization_id, p_connection_id, p_settings);
  FOR v_map IN SELECT m FROM jsonb_array_elements(p_maps) m LOOP
    PERFORM public.crm_set_field_maps(p_organization_id, p_connection_id, v_map->>'kind', v_map->'rows', p_actor_user_id);
  END LOOP;
  RETURN v_settings;
END;
$$;

-- p_pairs [{remote_user_id, sellton_user_id or null}]
CREATE OR REPLACE FUNCTION public.crm_set_user_pairs(
  p_organization_id text,
  p_connection_id   uuid,
  p_pairs           jsonb,
  p_actor_user_id   text
) RETURNS integer
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = public, pg_temp
AS $$
DECLARE
  v_pair jsonb;
  n integer := 0;
BEGIN
  PERFORM public.crm_connection_of(p_organization_id, p_connection_id);
  IF p_pairs IS NULL OR jsonb_typeof(p_pairs) <> 'array' OR jsonb_array_length(p_pairs) NOT BETWEEN 1 AND 1000 THEN
    RAISE EXCEPTION 'crm_set_user_pairs: an array of 1 to 1000 pairs is required' USING ERRCODE = '22023';
  END IF;
  FOR v_pair IN SELECT p FROM jsonb_array_elements(p_pairs) p LOOP
    PERFORM public.crm_set_user_pair(p_organization_id, p_connection_id, v_pair->>'remote_user_id',
                                     v_pair->>'sellton_user_id', p_actor_user_id);
    n := n + 1;
  END LOOP;
  RETURN n;
END;
$$;

-- Rights: service role only -------------------------------------------------------------------------------------------------
REVOKE ALL ON public.crm_oauth_states FROM PUBLIC, anon, authenticated;
GRANT SELECT, INSERT, UPDATE, DELETE ON public.crm_oauth_states TO service_role;
DO $$
DECLARE
  f text;
BEGIN
  FOREACH f IN ARRAY ARRAY[
    'FUNCTION public.crm_oauth_state_create(text, text, text, text, integer)',
    'FUNCTION public.crm_oauth_state_take(text)',
    'FUNCTION public.crm_webhook_unread_limit()',
    'FUNCTION public.crm_receive_webhook(text, uuid, text, jsonb)',
    'FUNCTION public.crm_close_connection(text, uuid, text)',
    'FUNCTION public.crm_sweep_closing()',
    'FUNCTION public.crm_save_connection_maps(text, uuid, jsonb, jsonb, text)',
    'FUNCTION public.crm_set_user_pairs(text, uuid, jsonb, text)'
  ] LOOP
    EXECUTE format('REVOKE ALL ON %s FROM PUBLIC, anon, authenticated', f);
    EXECUTE format('GRANT EXECUTE ON %s TO service_role', f);
  END LOOP;
  REVOKE ALL ON FUNCTION public.crm_end_closing() FROM PUBLIC, anon, authenticated;
END;
$$;

DO $$
BEGIN
  IF to_regnamespace('cron') IS NULL THEN
    RAISE NOTICE '510: pg_cron is not installed here; the closing schedule is not created';
    RETURN;
  END IF;
  IF EXISTS (SELECT 1 FROM cron.job WHERE jobname = 'sellton-crm-closing') THEN
    PERFORM cron.unschedule('sellton-crm-closing');
  END IF;
  PERFORM cron.schedule('sellton-crm-closing', '*/5 * * * *', $cron$SELECT public.crm_sweep_closing();$cron$);
END;
$$;

NOTIFY pgrst, 'reload schema';
