-- Reverses 486: the six deal file functions, the limit trigger and the two tables are dropped (the files' text chunks
-- go with them), and the activity type check goes back to its 464 list. The check is added NOT VALID, so
-- 'file_added' rows written while 486 was live stay as they are; new ones are refused. The stored files themselves
-- (bucket organization-files, prefix deal-files/) are not deleted by SQL: list them with the storage API and remove
-- them by hand if the feature is dropped for good. Waiting deal_file_read jobs in crm_jobs stay; the Modal handler
-- ends them done when it finds no row. The app's /api/deals/[id]/files (I-14, selltonai) must be rolled back first or
-- it fails with "function does not exist".
SET LOCAL lock_timeout = '10s';

DROP FUNCTION IF EXISTS public.crm_deal_file_excerpts(TEXT, UUID, TEXT, INTEGER);
DROP FUNCTION IF EXISTS public.crm_finish_deal_file_read(TEXT, UUID, TEXT[], INTEGER, TEXT);
DROP FUNCTION IF EXISTS public.crm_remove_deal_file(TEXT, UUID, UUID);
DROP FUNCTION IF EXISTS public.crm_update_deal_file(TEXT, UUID, UUID, TEXT, DATE, BOOLEAN);
DROP FUNCTION IF EXISTS public.crm_add_deal_file(TEXT, UUID, TEXT, TEXT, BIGINT, TEXT, TEXT, DATE, TEXT);
DROP FUNCTION IF EXISTS public.crm_deal_files_open_deal(TEXT, UUID, BOOLEAN);

DROP TRIGGER IF EXISTS trg_crm_deal_file_limit ON public.deal_files;
DROP FUNCTION IF EXISTS public.check_crm_deal_file_limit();

DROP TABLE IF EXISTS public.deal_file_chunks;
DROP TABLE IF EXISTS public.deal_files;

ALTER TABLE public.deal_activities
  DROP CONSTRAINT IF EXISTS deal_activities_type_check_v8_prev;

ALTER TABLE public.deal_activities
  ADD CONSTRAINT deal_activities_type_check_v8_prev CHECK (
    activity_type IN (
      'deal_created', 'stage_change', 'amount_change', 'owner_change',
      'nurture_change', 'snooze_change', 'note', 'email_in', 'email_out',
      'linkedin_in', 'linkedin_out', 'task_created', 'task_completed',
      'sequence_stopped', 'linkedin_connected', 'decision', 'signal',
      'aged_close', 'call_connected', 'reply_no', 'pipeline_move'
    )
  ) NOT VALID;

ALTER TABLE public.deal_activities
  DROP CONSTRAINT IF EXISTS deal_activities_type_check;

ALTER TABLE public.deal_activities
  RENAME CONSTRAINT deal_activities_type_check_v8_prev TO deal_activities_type_check;
