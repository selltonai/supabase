-- Reverses 510. What closing connections kept is cleared first: nothing would clear it later. Open sign-ins end.
SET LOCAL lock_timeout = '10s';

DO $$
BEGIN
  IF to_regnamespace('cron') IS NOT NULL THEN
    IF EXISTS (SELECT 1 FROM cron.job WHERE jobname = 'sellton-crm-closing') THEN
      PERFORM cron.unschedule('sellton-crm-closing');
    END IF;
  END IF;
END;
$$;

DO $$
DECLARE
  v_row record;
BEGIN
  IF EXISTS (SELECT 1 FROM information_schema.columns WHERE table_schema = 'public' AND table_name = 'crm_connections'
              AND column_name = 'closing_until') THEN
    FOR v_row IN EXECUTE 'SELECT c.id, c.organization_id FROM public.crm_connections c
                           WHERE c.closing_until IS NOT NULL AND c.status = ''disconnected''' LOOP
      PERFORM public.crm_clear_connection_secret(v_row.organization_id, v_row.id);
    END LOOP;
  END IF;
END;
$$;

DROP TRIGGER IF EXISTS trg_crm_end_closing ON public.crm_connections;
DROP FUNCTION IF EXISTS public.crm_end_closing();
DROP FUNCTION IF EXISTS public.crm_sweep_closing();
DROP FUNCTION IF EXISTS public.crm_close_connection(text, uuid, text);
DROP INDEX IF EXISTS public.idx_crm_connections_closing;
ALTER TABLE public.crm_connections DROP COLUMN IF EXISTS closing_until, DROP COLUMN IF EXISTS closing_job_id;
DROP FUNCTION IF EXISTS public.crm_set_user_pairs(text, uuid, jsonb, text);
DROP FUNCTION IF EXISTS public.crm_save_connection_maps(text, uuid, jsonb, jsonb, text);
DROP FUNCTION IF EXISTS public.crm_receive_webhook(text, uuid, text, jsonb);
DROP FUNCTION IF EXISTS public.crm_webhook_unread_limit();
DROP FUNCTION IF EXISTS public.crm_oauth_state_take(text);
DROP FUNCTION IF EXISTS public.crm_oauth_state_create(text, text, text, text, integer);
DROP TABLE IF EXISTS public.crm_oauth_states;

NOTIFY pgrst, 'reload schema';
