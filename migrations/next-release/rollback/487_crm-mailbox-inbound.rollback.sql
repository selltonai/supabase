-- Reverses 487: the two pg_cron jobs are unscheduled, the seven functions dropped and the not_before column removed.
-- Rows written while 487 was live stay (own_email and reply rows in crm_mailbox_messages, owner_email activities,
-- handled events). Waiting webhook_process jobs with source crm_mailbox stay in crm_jobs; the Modal handler ends them
-- done when its functions are gone. Roll back the Modal matching job (services/crm_mailbox/) first, or it fails with
-- "function does not exist". The app's mail webhook route keeps storing events through 484's crm_mailbox_store_event.
SET LOCAL lock_timeout = '10s';

DO $$
BEGIN
  IF TO_REGNAMESPACE('cron') IS NULL THEN
    RETURN;
  END IF;
  IF EXISTS (SELECT 1 FROM cron.job WHERE jobname = 'sellton-crm-mailbox-events') THEN
    PERFORM cron.unschedule('sellton-crm-mailbox-events');
  END IF;
  IF EXISTS (SELECT 1 FROM cron.job WHERE jobname = 'sellton-crm-mailbox-outbox') THEN
    PERFORM cron.unschedule('sellton-crm-mailbox-outbox');
  END IF;
END $$;

DROP FUNCTION IF EXISTS public.crm_mailbox_queue_event_jobs();
DROP FUNCTION IF EXISTS public.crm_mailbox_record_reply(UUID, UUID, UUID, TEXT, TEXT, TEXT, TEXT, TEXT, TEXT, TIMESTAMPTZ);
DROP FUNCTION IF EXISTS public.crm_mailbox_log_own_email(UUID, UUID, UUID, TEXT, TEXT, TEXT, TEXT, TEXT, TEXT, TEXT, TIMESTAMPTZ);
DROP FUNCTION IF EXISTS public.crm_mailbox_find_deal_person(UUID, TEXT);
DROP FUNCTION IF EXISTS public.crm_mailbox_fill_sent(UUID, TEXT, TEXT, TEXT, TEXT);
DROP FUNCTION IF EXISTS public.crm_mailbox_finish_event(BIGINT, TIMESTAMPTZ, TEXT, TEXT, TIMESTAMPTZ);
DROP FUNCTION IF EXISTS public.crm_mailbox_claim_events(UUID, INTEGER, INTEGER);

ALTER TABLE public.crm_mailbox_events DROP COLUMN IF EXISTS not_before;

NOTIFY pgrst, 'reload schema';
