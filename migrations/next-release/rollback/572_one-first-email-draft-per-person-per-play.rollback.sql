-- Rollback of 572_one-first-email-draft-per-person-per-play: drop the index. No data was changed by 572.
SET LOCAL lock_timeout = '10s';

DROP INDEX IF EXISTS public.idx_tasks_one_first_email_draft_per_play;
