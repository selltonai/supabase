-- Reverses 484: the eight CRM mailbox functions and the six tables are dropped (sent and matched email records,
-- waiting outbox rows and unhandled webhook events go with them), and the activity type check goes back to its 473
-- list. The check is added NOT VALID, so crm_email_in, crm_email_out and owner_email rows written while 484 was live
-- stay as they are; new ones are refused. The Unipile mail accounts themselves are not touched by SQL: disconnect
-- them in Unipile if the feature is dropped for good. The app's /api/crm-mailbox/*, /api/webhooks/unipile/mail and
-- the CRM mailbox branch of tasks/review-email (I-10, I-11, selltonai) must be rolled back first or they fail with
-- "relation does not exist"; the outbox cron of 487 (if applied) must be rolled back before this.
SET LOCAL lock_timeout = '10s';

DROP FUNCTION IF EXISTS public.crm_mailbox_store_event(TEXT, TEXT, TEXT, JSONB);
DROP FUNCTION IF EXISTS public.crm_mailbox_finish_outbox(UUID, TIMESTAMPTZ, TEXT, TIMESTAMPTZ, TEXT, TEXT);
DROP FUNCTION IF EXISTS public.crm_mailbox_claim_outbox(INTEGER, INTEGER);
DROP FUNCTION IF EXISTS public.crm_mailbox_queue(TEXT, UUID, UUID, UUID, TEXT, TIMESTAMPTZ, TEXT);
DROP FUNCTION IF EXISTS public.crm_mailbox_release_send(TEXT, UUID, TEXT);
DROP FUNCTION IF EXISTS public.crm_mailbox_record_sent(TEXT, UUID, TEXT, TEXT, TEXT, TIMESTAMPTZ);
DROP FUNCTION IF EXISTS public.crm_mailbox_reserve_send(TEXT, UUID, UUID, UUID, UUID, TEXT, TEXT, TIMESTAMPTZ, INTEGER);
DROP FUNCTION IF EXISTS public.crm_mailbox_grace_until(TEXT);

DROP TABLE IF EXISTS public.crm_mailbox_events;
DROP TABLE IF EXISTS public.crm_mailbox_outbox;
DROP TABLE IF EXISTS public.crm_mailbox_messages;
DROP TABLE IF EXISTS public.crm_mailbox_owner_notices;
DROP TABLE IF EXISTS public.crm_mailbox_release;
DROP TABLE IF EXISTS public.crm_mailboxes;

ALTER TABLE public.deal_activities
  DROP CONSTRAINT IF EXISTS deal_activities_type_check_v10_prev;

ALTER TABLE public.deal_activities
  ADD CONSTRAINT deal_activities_type_check_v10_prev CHECK (
    activity_type IN (
      'deal_created', 'stage_change', 'amount_change', 'owner_change',
      'nurture_change', 'snooze_change', 'note', 'email_in', 'email_out',
      'linkedin_in', 'linkedin_out', 'task_created', 'task_completed',
      'sequence_stopped', 'linkedin_connected', 'decision', 'signal',
      'aged_close', 'call_connected', 'reply_no', 'pipeline_move', 'file_added',
      'lines_change', 'people_change', 'labels_change', 'expected_close_change'
    )
  ) NOT VALID;

ALTER TABLE public.deal_activities
  DROP CONSTRAINT IF EXISTS deal_activities_type_check;

ALTER TABLE public.deal_activities
  RENAME CONSTRAINT deal_activities_type_check_v10_prev TO deal_activities_type_check;
