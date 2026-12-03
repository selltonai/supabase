-- Rollback of 511_crm-schedule-timeline-fields. The rows of pulled notes and activities and the tasks of the type crm_task stay
-- as they are (the enum value cannot be taken back); the kept fields of the remote and the schedule are gone.
-- remote_read_at is 506's and stays.
SET LOCAL lock_timeout = '10s';
DO $do$
BEGIN
  IF to_regnamespace('cron') IS NOT NULL THEN
    PERFORM cron.unschedule(j.jobid) FROM cron.job j
     WHERE j.jobname IN ('sellton-crm-sync-schedule', 'sellton-crm-remote-fields-purge');
  END IF;
END;
$do$;
DROP TRIGGER IF EXISTS trg_crm_timeline_follow_connection ON public.crm_connections;
DROP TRIGGER IF EXISTS trg_crm_timeline_stamp_choice ON public.crm_connections;
DROP TRIGGER IF EXISTS trg_crm_timeline_follow_link_gone ON public.crm_external_ids;
DROP TRIGGER IF EXISTS trg_crm_timeline_follow_link ON public.crm_external_ids;
DROP FUNCTION IF EXISTS public.crm_timeline_follow_connection();
DROP FUNCTION IF EXISTS public.crm_timeline_stamp_choice();
DROP FUNCTION IF EXISTS public.crm_timeline_follow_link();
DROP TRIGGER IF EXISTS trg_crm_drop_remote_fields ON public.crm_external_ids;
DROP TRIGGER IF EXISTS trg_crm_cut_staged_fields ON public.crm_sync_records;
DROP FUNCTION IF EXISTS public.crm_drop_remote_fields();
DROP FUNCTION IF EXISTS public.crm_cut_staged_fields();
DROP FUNCTION IF EXISTS public.purge_crm_remote_fields(timestamptz, integer);
DROP FUNCTION IF EXISTS public.crm_leave_out_links(text, uuid, text, text[], boolean);
DROP FUNCTION IF EXISTS public.crm_note_records(text, uuid, text, jsonb);
DROP FUNCTION IF EXISTS public.crm_task_sweep(text, uuid, integer);
DROP FUNCTION IF EXISTS public.crm_sync_timeline(text, uuid, text, jsonb, jsonb);
DROP FUNCTION IF EXISTS public.crm_timeline_asked(text, uuid, text, integer);
DROP FUNCTION IF EXISTS public.crm_timeline_answered(text, uuid, text, text[], text[]);
DROP FUNCTION IF EXISTS public.crm_timeline_catch_up(uuid);
DROP FUNCTION IF EXISTS public.crm_timeline_take_off(uuid, text[], text, text[], boolean, boolean);
DROP FUNCTION IF EXISTS public.crm_timeline_choice(jsonb);
DROP FUNCTION IF EXISTS public.crm_task_words(text, text, timestamptz);
DROP FUNCTION IF EXISTS public.crm_timeline_lock(uuid);
DROP FUNCTION IF EXISTS public.crm_timeline_id(uuid, text, text, text);
DROP FUNCTION IF EXISTS public.crm_schedule_due(timestamptz, integer, integer);
DROP FUNCTION IF EXISTS public.crm_reconcile_page(text, uuid, uuid, text, text[]);
DROP FUNCTION IF EXISTS public.crm_poll_slot(uuid, timestamptz);
DROP FUNCTION IF EXISTS public.crm_reconcile_slot(uuid, timestamptz);
DROP INDEX IF EXISTS public.idx_crm_external_ids_remote_fields;
ALTER TABLE public.crm_external_ids DROP CONSTRAINT IF EXISTS crm_external_ids_remote_fields_check;
ALTER TABLE public.crm_connections DROP COLUMN IF EXISTS timeline_choice_at;
ALTER TABLE public.crm_external_ids DROP COLUMN IF EXISTS remote_fields, DROP COLUMN IF EXISTS private_remote_at;

-- 508's function
CREATE OR REPLACE FUNCTION public.crm_connection_admin_keys()
RETURNS text[]
LANGUAGE sql
IMMUTABLE
AS $$ SELECT ARRAY['mostly_private_ok', 'pull_filter_remote_id', 'pull_pipeline_remote_ids', 'pull_private_records', 'push_pipeline_id', 'watch_signals']::text[] $$;

DROP FUNCTION IF EXISTS public.crm_reconcile_end(text, uuid, uuid, text, numeric, integer, integer);
DROP TABLE IF EXISTS public.crm_timeline_due;
DROP TABLE IF EXISTS public.crm_timeline_names;
DROP TABLE IF EXISTS public.crm_timeline_items;
DROP TABLE IF EXISTS public.crm_reconcile_seen;
DROP TABLE IF EXISTS public.crm_sync_schedule;
DROP INDEX IF EXISTS public.idx_crm_sync_runs_first_import_done;
NOTIFY pgrst, 'reload schema';
