-- Rollback of 514_crm-schedule-cron: nothing is queued any more; 511's functions and times stay.
DO $do$
BEGIN
  IF to_regnamespace('cron') IS NOT NULL THEN
    PERFORM cron.unschedule(j.jobid) FROM cron.job j WHERE j.jobname = 'sellton-crm-sync-schedule';
  END IF;
END;
$do$;
