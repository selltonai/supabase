-- Reverses 480. Stop the Modal dispatcher first (CRM_SYNC_ENABLED=0 or lane M's cron removed); waiting jobs are lost.
-- Roll back 483, 482 and 481 before this one (483 references crm_jobs).
SET LOCAL lock_timeout = '10s';

DROP FUNCTION IF EXISTS public.crm_finish_job(text, uuid, text, timestamptz, jsonb, text, text, timestamptz, boolean);
DROP FUNCTION IF EXISTS public.crm_claim_jobs(timestamptz, integer, integer, text[]);
DROP FUNCTION IF EXISTS public.crm_enqueue_job(text, text, jsonb, text, timestamptz);
DROP TABLE IF EXISTS public.crm_jobs;
