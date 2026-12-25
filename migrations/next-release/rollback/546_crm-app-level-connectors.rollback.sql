-- Reverses 546: crm_connect gets 505's body back, crm_close_connection 510's, the new function and the three settings go.
-- A connection that is closing keeps its job; one closed meanwhile without webhooks is cleared by crm_sweep_closing.
SET LOCAL lock_timeout = '10s';

DROP FUNCTION IF EXISTS public.crm_receive_app_webhook(text, jsonb, jsonb);

-- crm_connect: 505's body, without the two refusals
CREATE OR REPLACE FUNCTION public.crm_connect(
  p_organization_id   text,
  p_provider          text,
  p_remote_account_id text,
  p_auth_type         text,
  p_settings          jsonb,
  p_actor_user_id     text
) RETURNS public.crm_connections
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = public, pg_temp
AS $$
DECLARE
  v public.crm_connections;
  v_settings jsonb := COALESCE(p_settings, '{}'::jsonb);
BEGIN
  IF NOT public.crm_provider_is_crm(p_provider) OR NULLIF(btrim(p_remote_account_id), '') IS NULL
     OR p_auth_type NOT IN ('api_token', 'oauth') OR jsonb_typeof(v_settings) <> 'object' THEN
    RAISE EXCEPTION 'crm_connect: provider, remote account and auth type are required' USING ERRCODE = '22023';
  END IF;
  IF NOT EXISTS (SELECT 1 FROM public.organization o WHERE o.id = p_organization_id) THEN
    RAISE EXCEPTION 'crm_connect: no such workspace' USING ERRCODE = 'P0002';
  END IF;
  PERFORM pg_advisory_xact_lock(hashtext('crm_connect:' || p_organization_id || ':' || p_provider));

  SELECT * INTO v FROM public.crm_connections c
   WHERE c.organization_id = p_organization_id AND c.provider = p_provider AND c.status <> 'disconnected';
  IF v.id IS NOT NULL AND v.remote_account_id IS DISTINCT FROM p_remote_account_id THEN
    RAISE EXCEPTION 'crm_connect: the workspace is connected to another account'
      USING ERRCODE = '55000', DETAIL = 'other_account_connected';
  END IF;
  IF v.id IS NULL THEN
    -- D37: the same remote account connected before: its row (and its links) come back
    SELECT * INTO v FROM public.crm_connections c
     WHERE c.organization_id = p_organization_id AND c.provider = p_provider AND c.status = 'disconnected'
       AND c.remote_account_id = p_remote_account_id
     ORDER BY c.disconnected_at DESC NULLS LAST, c.created_at DESC
     LIMIT 1;
  END IF;

  IF v.id IS NOT NULL THEN
    UPDATE public.crm_connections c
       SET status = 'active', disconnected_at = NULL, auth_type = p_auth_type, last_error = NULL,
           settings = c.settings || v_settings, updated_at = now()
     WHERE c.id = v.id
    RETURNING * INTO v;
  ELSE
    INSERT INTO public.crm_connections (organization_id, provider, status, auth_type, remote_account_id, settings,
                                        created_by)
    VALUES (p_organization_id, p_provider, 'active', p_auth_type, p_remote_account_id, v_settings,
            NULLIF(btrim(p_actor_user_id), ''))
    RETURNING * INTO v;
  END IF;
  RETURN v;
END;
$$;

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

REVOKE ALL ON FUNCTION public.crm_close_connection(text, uuid, text) FROM PUBLIC, anon, authenticated;
GRANT EXECUTE ON FUNCTION public.crm_close_connection(text, uuid, text) TO service_role;

DROP INDEX IF EXISTS public.idx_crm_connections_provider_account_open;
ALTER TABLE public.crm_providers DROP CONSTRAINT IF EXISTS crm_providers_app_webhook_account_key_check;
ALTER TABLE public.crm_providers
  DROP COLUMN IF EXISTS one_workspace_per_account,
  DROP COLUMN IF EXISTS app_webhook_account_key,
  DROP COLUMN IF EXISTS uninstall_at_close;
