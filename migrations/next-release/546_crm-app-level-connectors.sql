-- ============================================================
-- Migration: 546_crm-app-level-connectors
-- Date:      2026-12-12
-- Purpose:   What a connector that is one app for all its customers needs from the database (PLAN_HUBSPOT_CONNECTOR_
--            2026_12_12.md rev 2, E1, E2, E4; decisions H5, H10, H16, H19). Vendor neutral: what a connector does is a
--            setting on its crm_providers row; no function names a vendor.
--              1. crm_providers gets three settings:
--                   one_workspace_per_account  one account of the CRM is connected to one Sellton workspace at most (H5)
--                   app_webhook_account_key    the key in each webhook event that names the account; set: the CRM sends
--                                              every account's events to one address of the app (E1)
--                   uninstall_at_close         a disconnect keeps the sign-in until the engine has undone the install
--                                              there (E4): the closing job is queued also without webhooks of its own
--                 Seeded for hubspot only; pipedrive and csv keep false, null, false.
--              2. crm_connect: two refusals before 505's body, each under its own lock (two connects at the same
--                 second: one wins). 55000 with DETAIL account_in_other_workspace (an open connection of another
--                 workspace holds the account, for a provider with one_workspace_per_account) or other_crm_connected
--                 (the workspace has an open connection of another CRM, H16: every CRM; a csv import is no CRM;
--                 pipelines inside the one CRM are not limited). Only a new connection is refused: a sign-in again of
--                 a connection the workspace holds open passes, and no existing row is read or changed by the
--                 migration itself. The account id is trimmed.
--              3. crm_receive_app_webhook(provider, events, headers): one delivery of an app-level webhook, split by
--                 account in SQL; each account's part stored as one delivery on its open connection(s)
--                 (crm_store_webhook_events). Unknown, disconnected and full accounts (crm_webhook_unread_limit) are
--                 skipped and counted, never raised: the route answers 200 after a good signature.
--              4. crm_close_connection: 510's body; a provider with uninstall_at_close queues the closing job also
--                 when no webhook was made, so the engine can undo the install before the sign-in is cleared.
-- Projects:  selltonai-database/supabase (owner); selltonai api/crm-connect (calls 2, 3, 4); selltonai-modal
--            crm_connect (runs the closing job of 4).
-- Contract:  crm_connect refuses a second CRM in a workspace and, for a provider with one_workspace_per_account, an
--            account open in another workspace; same signature, same row. crm_receive_webhook and
--            crm_store_webhook_events are unchanged. crm_close_connection changes only for a provider with
--            uninstall_at_close (hubspot).
-- Depends:   481, 501, 502, 505, 506, 510.
-- Rollback:  rollback/546_crm-app-level-connectors.rollback.sql
-- ============================================================

SET LOCAL lock_timeout = '10s';

-- 1. The settings -------------------------------------------------------------------------------------------------------
ALTER TABLE public.crm_providers
  ADD COLUMN IF NOT EXISTS one_workspace_per_account boolean NOT NULL DEFAULT false,
  ADD COLUMN IF NOT EXISTS app_webhook_account_key   text,
  ADD COLUMN IF NOT EXISTS uninstall_at_close        boolean NOT NULL DEFAULT false;

ALTER TABLE public.crm_providers DROP CONSTRAINT IF EXISTS crm_providers_app_webhook_account_key_check;
ALTER TABLE public.crm_providers ADD CONSTRAINT crm_providers_app_webhook_account_key_check
  CHECK (app_webhook_account_key IS NULL OR app_webhook_account_key ~ '^[A-Za-z][A-Za-z0-9_]{0,40}$');
-- the app webhook split and the account check of crm_connect look an open connection up by its account
CREATE INDEX IF NOT EXISTS idx_crm_connections_provider_account_open
  ON public.crm_connections (provider, remote_account_id) WHERE status <> 'disconnected';

COMMENT ON COLUMN public.crm_providers.one_workspace_per_account IS
  'One account of this CRM is connected to one Sellton workspace at most (crm_connect).';
COMMENT ON COLUMN public.crm_providers.app_webhook_account_key IS
  'The key in each webhook event that names the account; set: one address of the app takes every account''s events (crm_receive_app_webhook).';
COMMENT ON COLUMN public.crm_providers.uninstall_at_close IS
  'A disconnect queues the closing job so the engine undoes the install at the CRM before the sign-in is cleared.';

UPDATE public.crm_providers
   SET one_workspace_per_account = true, app_webhook_account_key = 'portalId', uninstall_at_close = true
 WHERE provider = 'hubspot';

-- 2. The connect, checked ----------------------------------------------------------------------------------------------
-- 505's body with two refusals before it, each under its own lock (two connects at the same second: one wins), and the
-- account id trimmed. The calls of 505 are unchanged otherwise.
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
  v_one boolean;
  v_account text := btrim(p_remote_account_id);
BEGIN
  IF NOT public.crm_provider_is_crm(p_provider) OR NULLIF(v_account, '') IS NULL
     OR p_auth_type NOT IN ('api_token', 'oauth') OR jsonb_typeof(v_settings) <> 'object' THEN
    RAISE EXCEPTION 'crm_connect: provider, remote account and auth type are required' USING ERRCODE = '22023';
  END IF;
  IF NOT EXISTS (SELECT 1 FROM public.organization o WHERE o.id = p_organization_id) THEN
    RAISE EXCEPTION 'crm_connect: no such workspace' USING ERRCODE = 'P0002';
  END IF;
  -- 546: the account first, then the workspace, then the provider: every caller takes the locks in this order
  SELECT p.one_workspace_per_account INTO v_one FROM public.crm_providers p WHERE p.provider = p_provider;
  IF v_one THEN
    PERFORM pg_advisory_xact_lock(hashtext('crm_connect_account:' || p_provider || ':' || v_account));
    IF EXISTS (SELECT 1 FROM public.crm_connections c
                WHERE c.provider = p_provider AND c.remote_account_id = v_account
                  AND c.status <> 'disconnected' AND c.organization_id <> p_organization_id) THEN
      RAISE EXCEPTION 'crm_connect: the account is connected to another workspace'
        USING ERRCODE = '55000', DETAIL = 'account_in_other_workspace';
    END IF;
  END IF;
  PERFORM pg_advisory_xact_lock(hashtext('crm_connect_crm:' || p_organization_id));
  -- one CRM per workspace, every CRM (Borce 2026-12-12: "1 CRM per workspace, yes. Multiple pipelines."). Only a NEW
  -- connection is refused: a sign-in again of a connection the workspace already holds open passes, so a pair made
  -- before 546 keeps working and no row is changed by this migration
  IF EXISTS (SELECT 1 FROM public.crm_connections c
              WHERE c.organization_id = p_organization_id AND c.provider <> p_provider
                AND c.status <> 'disconnected' AND public.crm_provider_is_crm(c.provider))
     AND NOT EXISTS (SELECT 1 FROM public.crm_connections c
                      WHERE c.organization_id = p_organization_id AND c.provider = p_provider
                        AND c.status <> 'disconnected') THEN
    RAISE EXCEPTION 'crm_connect: the workspace is connected to another CRM'
      USING ERRCODE = '55000', DETAIL = 'other_crm_connected';
  END IF;
  PERFORM pg_advisory_xact_lock(hashtext('crm_connect:' || p_organization_id || ':' || p_provider));

  SELECT * INTO v FROM public.crm_connections c
   WHERE c.organization_id = p_organization_id AND c.provider = p_provider AND c.status <> 'disconnected';
  IF v.id IS NOT NULL AND v.remote_account_id IS DISTINCT FROM v_account THEN
    RAISE EXCEPTION 'crm_connect: the workspace is connected to another account'
      USING ERRCODE = '55000', DETAIL = 'other_account_connected';
  END IF;
  IF v.id IS NULL THEN
    -- D37: the same remote account connected before: its row (and its links) come back
    SELECT * INTO v FROM public.crm_connections c
     WHERE c.organization_id = p_organization_id AND c.provider = p_provider AND c.status = 'disconnected'
       AND c.remote_account_id = v_account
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
    VALUES (p_organization_id, p_provider, 'active', p_auth_type, v_account, v_settings,
            NULLIF(btrim(p_actor_user_id), ''))
    RETURNING * INTO v;
  END IF;
  RETURN v;
END;
$$;

-- 3. An app-level delivery ----------------------------------------------------------------------------------------------
-- Answers {stored, parts, unknown, full, failed}: parts = accounts stored, unknown = events of no open connection (or with
-- no account), full = events of a connection at its limit, failed = events whose store failed (a warning; never raised).
CREATE OR REPLACE FUNCTION public.crm_receive_app_webhook(
  p_provider text,
  p_events   jsonb,
  p_headers  jsonb
) RETURNS jsonb
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = public, pg_temp
AS $$
DECLARE
  v_key text;
  v_part record;
  v_conn record;
  v_unread integer;
  v_answer jsonb;
  v_found boolean;
  v_stored integer := 0;
  v_parts integer := 0;
  v_unknown integer := 0;
  v_full integer := 0;
  v_failed integer := 0;
BEGIN
  SELECT p.app_webhook_account_key INTO v_key FROM public.crm_providers p WHERE p.provider = p_provider;
  IF v_key IS NULL THEN
    RAISE EXCEPTION 'crm_receive_app_webhook: the provider takes no app-level webhooks' USING ERRCODE = '22023';
  END IF;
  IF p_events IS NULL OR jsonb_typeof(p_events) <> 'array' OR jsonb_array_length(p_events) > 1000 THEN
    RAISE EXCEPTION 'crm_receive_app_webhook: events must be an array of at most 1000' USING ERRCODE = '22023';
  END IF;
  FOR v_part IN
    SELECT NULLIF(btrim(CASE WHEN jsonb_typeof(e) = 'object' THEN e->>v_key END), '') AS account,
           jsonb_agg(e ORDER BY n) AS events, count(*)::integer AS size
      FROM jsonb_array_elements(p_events) WITH ORDINALITY AS x(e, n)
     GROUP BY 1
  LOOP
    IF v_part.account IS NULL THEN
      v_unknown := v_unknown + v_part.size;
      CONTINUE;
    END IF;
    v_found := false;
    FOR v_conn IN
      SELECT c.id, c.organization_id FROM public.crm_connections c
       WHERE c.provider = p_provider AND c.remote_account_id = v_part.account AND c.status <> 'disconnected'
       ORDER BY c.created_at
    LOOP
      v_found := true;
      SELECT count(*) INTO v_unread FROM (
        (SELECT 1 FROM public.crm_webhook_events e
          WHERE e.connection_id = v_conn.id AND e.processed_at IS NULL AND e.object IS NULL
          LIMIT public.crm_webhook_unread_limit())
        UNION ALL
        (SELECT 1 FROM public.crm_webhook_events e
          WHERE e.organization_id = v_conn.organization_id AND e.connection_id = v_conn.id
            AND e.received_at > now() - interval '24 hours' AND e.error_code = 'raw_too_large'
          LIMIT public.crm_webhook_unread_limit())) u;
      IF v_unread >= public.crm_webhook_unread_limit() THEN
        v_full := v_full + v_part.size;
        CONTINUE;
      END IF;
      BEGIN
        v_answer := public.crm_store_webhook_events(v_conn.organization_id, v_conn.id,
                      jsonb_build_array(jsonb_build_object('raw', v_part.events::text, 'headers', p_headers)));
        v_stored := v_stored + COALESCE((v_answer->>'stored')::integer, 0);
        v_parts := v_parts + 1;
      EXCEPTION WHEN OTHERS THEN
        RAISE WARNING 'crm_receive_app_webhook: connection % not stored: %', v_conn.id, SQLSTATE;
        v_failed := v_failed + v_part.size;
      END;
    END LOOP;
    IF NOT v_found THEN
      v_unknown := v_unknown + v_part.size;
    END IF;
  END LOOP;
  RETURN jsonb_build_object('stored', v_stored, 'parts', v_parts, 'unknown', v_unknown, 'full', v_full,
                            'failed', v_failed);
END;
$$;

-- 4. Closing: 510's body, the closing job also for a provider that undoes its install --------------------------------------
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
            OR NULLIF(v.settings->>'webhook_url', '') IS NOT NULL
            OR EXISTS (SELECT 1 FROM public.crm_providers p WHERE p.provider = v.provider AND p.uninstall_at_close);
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

REVOKE ALL ON FUNCTION public.crm_receive_app_webhook(text, jsonb, jsonb) FROM PUBLIC, anon, authenticated;
REVOKE ALL ON FUNCTION public.crm_close_connection(text, uuid, text) FROM PUBLIC, anon, authenticated;
GRANT EXECUTE ON FUNCTION public.crm_receive_app_webhook(text, jsonb, jsonb) TO service_role;
GRANT EXECUTE ON FUNCTION public.crm_close_connection(text, uuid, text) TO service_role;
