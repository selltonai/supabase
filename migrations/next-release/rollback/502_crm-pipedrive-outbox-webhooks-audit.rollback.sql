-- Reverses 502: drops the outbox, webhook events and audit tables, the webhook columns and the new functions; puts
-- back 481's run modes (runs of the new modes are deleted first).
SET LOCAL lock_timeout = '10s';

DROP FUNCTION IF EXISTS public.purge_crm_sync(text, timestamptz, integer);
DROP FUNCTION IF EXISTS public.crm_record_links(text, text, uuid[]);
DROP FUNCTION IF EXISTS public.crm_reconcile_finish(text, uuid, uuid, text, numeric);
DROP FUNCTION IF EXISTS public.crm_sync_history(text, text, uuid, integer);
DROP FUNCTION IF EXISTS public.crm_audit_write(text, uuid, uuid, jsonb);
DROP FUNCTION IF EXISTS public.crm_finish_webhook_events(text, uuid, jsonb);
DROP FUNCTION IF EXISTS public.crm_claim_webhook_events(text, uuid, integer);
DROP FUNCTION IF EXISTS public.crm_store_webhook_events(text, uuid, jsonb);
DROP FUNCTION IF EXISTS public.crm_set_webhook_credentials(text, uuid, text, text, jsonb);
DROP FUNCTION IF EXISTS public.crm_webhook_connection(uuid, text, text);
DROP FUNCTION IF EXISTS public.crm_echo_check(text, uuid, text, jsonb);
DROP FUNCTION IF EXISTS public.crm_outbox_finish(text, uuid, jsonb);
DROP FUNCTION IF EXISTS public.crm_outbox_claim(text, uuid, integer);
DROP FUNCTION IF EXISTS public.crm_outbox_sweep(text, uuid, integer);
DROP FUNCTION IF EXISTS public.crm_outbox_add(text, uuid, jsonb);

DROP TABLE IF EXISTS public.crm_sync_audit;
DROP TABLE IF EXISTS public.crm_webhook_events;
DROP TABLE IF EXISTS public.crm_sync_outbox;

ALTER TABLE public.crm_connections
  DROP COLUMN IF EXISTS webhook_user,
  DROP COLUMN IF EXISTS webhook_secret_hash;

DELETE FROM public.crm_sync_runs WHERE mode IN ('push', 'webhook');
ALTER TABLE public.crm_sync_runs DROP CONSTRAINT IF EXISTS crm_sync_runs_mode_check;
ALTER TABLE public.crm_sync_runs ADD CONSTRAINT crm_sync_runs_mode_check
  CHECK (mode IN ('first_import', 'poll', 'reconcile'));

-- 501's owner pair functions as applied by 501 (502 replaced them).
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

  UPDATE public.companies c SET assigned_to_user_id = p_sellton_user_id, updated_at = now()
    FROM public.crm_external_ids x
   WHERE x.connection_id = p_connection_id AND x.organization_id = p_organization_id AND x.object = 'company'
     AND x.remote_owner_id = p_remote_user_id AND x.owner_frozen_at IS NULL AND x.tombstoned_at IS NULL
     AND c.id = x.sellton_id AND c.organization_id = p_organization_id AND c.assigned_to_user_id IS NULL;
  GET DIAGNOSTICS v_companies = ROW_COUNT;

  UPDATE public.contacts ct SET assigned_to_user_id = p_sellton_user_id, updated_at = now()
    FROM public.crm_external_ids x
   WHERE x.connection_id = p_connection_id AND x.organization_id = p_organization_id AND x.object = 'person'
     AND x.remote_owner_id = p_remote_user_id AND x.owner_frozen_at IS NULL AND x.tombstoned_at IS NULL
     AND ct.id = x.sellton_id AND ct.organization_id = p_organization_id AND ct.assigned_to_user_id IS NULL;
  GET DIAGNOSTICS v_contacts = ROW_COUNT;

  UPDATE public.deals d SET owner_user_id = p_sellton_user_id
    FROM public.crm_external_ids x
   WHERE x.connection_id = p_connection_id AND x.organization_id = p_organization_id AND x.object = 'deal'
     AND x.remote_owner_id = p_remote_user_id AND x.owner_frozen_at IS NULL AND x.tombstoned_at IS NULL
     AND d.id = x.sellton_id AND d.organization_id = p_organization_id AND d.owner_user_id IS NULL;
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

  UPDATE public.companies c SET assigned_to_user_id = NULL, updated_at = now()
    FROM public.crm_external_ids x
   WHERE x.connection_id = p_connection_id AND x.organization_id = p_organization_id AND x.object = 'company'
     AND c.id = x.sellton_id AND c.organization_id = p_organization_id AND c.assigned_to_user_id = p_sellton_user_id;
  GET DIAGNOSTICS v_companies = ROW_COUNT;

  UPDATE public.contacts ct SET assigned_to_user_id = NULL, updated_at = now()
    FROM public.crm_external_ids x
   WHERE x.connection_id = p_connection_id AND x.organization_id = p_organization_id AND x.object = 'person'
     AND ct.id = x.sellton_id AND ct.organization_id = p_organization_id AND ct.assigned_to_user_id = p_sellton_user_id;
  GET DIAGNOSTICS v_contacts = ROW_COUNT;

  UPDATE public.deals d SET owner_user_id = NULL
    FROM public.crm_external_ids x
   WHERE x.connection_id = p_connection_id AND x.organization_id = p_organization_id AND x.object = 'deal'
     AND d.id = x.sellton_id AND d.organization_id = p_organization_id AND d.owner_user_id = p_sellton_user_id;
  GET DIAGNOSTICS v_deals = ROW_COUNT;

  PERFORM set_config('app.crm_suppress_notifications', COALESCE(v_old_suppress, ''), true);
  RETURN jsonb_build_object('companies', v_companies, 'contacts', v_contacts, 'deals', v_deals);
END;
$$;
