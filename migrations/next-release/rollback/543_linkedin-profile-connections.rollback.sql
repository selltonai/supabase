-- ============================================================
-- Rollback: 543_linkedin-profile-connections
-- Reverses 543: the late-accept trigger and its function are dropped, then the per-profile connections table. Journeys
-- and steps the trigger already changed stay as they are (the message went out by hand). The app's People filter, the
-- connections sync and the accept event (selltonai, lane B) and Modal's late_accept_worker must be rolled back first:
-- the app reads and writes the table on a best-effort basis, so a missing table only logs a warning there.
-- ============================================================
SET LOCAL lock_timeout = '10s';

DROP TRIGGER IF EXISTS tasks_late_accept_done ON public.tasks;
DROP FUNCTION IF EXISTS public.late_accept_task_done();
DROP TABLE IF EXISTS public.linkedin_profile_connections;
