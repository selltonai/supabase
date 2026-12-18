-- Rollback of 568 (replay of 343). Only on a database where 343 did not exist before; the table must be empty.
DROP TABLE IF EXISTS public.task_bulk_approval_jobs;
DROP FUNCTION IF EXISTS public.increment_task_bulk_approval_job(uuid, integer, integer, text);
DROP FUNCTION IF EXISTS public.fail_remaining_task_bulk_approval_job(uuid, text);
DROP FUNCTION IF EXISTS public.update_task_bulk_approval_jobs_updated_at();
