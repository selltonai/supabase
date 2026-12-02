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
