-- ============================================================
-- Migration: 514_crm-schedule-cron
-- Date:      2026-12-03
-- Purpose:   Starts the schedule of 511: crm_schedule_due every minute (pg_cron). Merged and applied only when selltonai-modal#733
--            is deployed: a worker without it fails a sync_run job that names no objects, and a failed poll backs off and shows an
--            error on the connection.
-- Projects:  selltonai-database/supabase (owner). Contract: docs/CONTRACT_CRM.md 9.18. Depends: 511.
-- Rollback:  rollback/514_crm-schedule-cron.rollback.sql (what is queued by then still runs)
-- ============================================================

SET LOCAL lock_timeout = '10s';

DO $do$
BEGIN
  IF to_regprocedure('public.crm_schedule_due(timestamptz, integer, integer)') IS NULL THEN
    RAISE EXCEPTION '514: crm_schedule_due (511) is not there';
  END IF;
  IF to_regnamespace('cron') IS NULL THEN
    RAISE NOTICE '514: pg_cron is not installed here; the sync schedule is not created';
    RETURN;
  END IF;
  IF EXISTS (SELECT 1 FROM cron.job WHERE jobname = 'sellton-crm-sync-schedule') THEN
    PERFORM cron.unschedule('sellton-crm-sync-schedule');
  END IF;
  PERFORM cron.schedule('sellton-crm-sync-schedule', '* * * * *', $cron$SELECT public.crm_schedule_due();$cron$);
END;
$do$;
