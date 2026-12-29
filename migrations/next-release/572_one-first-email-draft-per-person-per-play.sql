-- ============================================================
-- Migration: 572_one-first-email-draft-per-person-per-play
-- Date:      2026-12-23
-- Purpose:   PLAN_300_TEST_FAULTS_2026_12_23.md decision 5. The 300-contact stage test sent two first emails to 5
--            people of one play: two triggers (the play's own company processing and the missing-drafts catch-up) each
--            asked for a first draft for the same person, and the app's create route refused a second draft only while
--            the first was pending or scheduled. The app route (tasks/review-email) now refuses it whatever the first
--            one's status (except cancelled or failed); this index is the last guard for two requests in the same
--            instant: at most one first email draft per person per play.
--
--            The index covers ONLY:
--              task_type = 'review_draft'
--              metadata->>'email_type' = 'initial'   (a manual email is 'new_email' and is never counted)
--              status not in ('cancelled', 'failed') (a declined draft is 'cancelled'; the person can be drafted again)
--              campaign_id and contact_id both set
--              created_at at or after the moment this file runs (the cut-off is written into the index as a constant)
--            Rows made before the cut-off are outside the index, so the migration never fails on history (stage holds
--            5 sent pairs from the test; production may hold more) and rewrites no row.
--
-- Projects:  selltonai (owner of the write: src/app/api/tasks/review-email/route.ts answers a unique violation 23505 as
--            today's 200 "skipped, existing task"). selltonai-modal writes through that route only. No other writer
--            inserts review_draft rows with email_type 'initial'.
-- Contract:  One partial unique index. No column, constraint, RLS, function, cron or request contract changes.
--            The app change can ship before or after this file: without the app change a duplicate insert answers 500
--            instead of being saved twice (the app answers 23505 as skipped once its PR is in).
-- Locks:     CREATE UNIQUE INDEX holds the table's SHARE lock (blocks task writes, not reads) while it builds. The
--            runner rejects CONCURRENTLY. lock_timeout makes the file fail and roll back instead of queueing task
--            writers behind a long transaction; re-run it (idempotent: IF NOT EXISTS).
-- Rollback:  rollback/572_one-first-email-draft-per-person-per-play.rollback.sql (drops the index; safe).
-- ============================================================
SET LOCAL lock_timeout = '10s';

DO $$
DECLARE
  v_cut timestamptz := now();  -- this transaction's start: every committed row before it is older
BEGIN
  IF to_regclass('public.idx_tasks_one_first_email_draft_per_play') IS NOT NULL THEN
    RETURN;  -- already built by an earlier run; its cut-off stays as it was
  END IF;
  EXECUTE format(
    $f$CREATE UNIQUE INDEX idx_tasks_one_first_email_draft_per_play
         ON public.tasks (campaign_id, contact_id)
         WHERE task_type = 'review_draft'::public.task_type
           AND (metadata ->> 'email_type') = 'initial'
           AND status NOT IN ('cancelled'::public.task_status, 'failed'::public.task_status)
           AND campaign_id IS NOT NULL
           AND contact_id IS NOT NULL
           AND created_at >= %L::timestamptz$f$,
    v_cut);
  EXECUTE format(
    'COMMENT ON INDEX public.idx_tasks_one_first_email_draft_per_play IS %L',
    'One first email draft (review_draft, email_type initial, not cancelled or failed) per person per play, for rows '
    || 'created at or after ' || v_cut::text || ' (572, PLAN_300_TEST_FAULTS_2026_12_23.md decision 5). '
    || 'The app answers a violation (23505) as skipped, existing task.');
END;
$$;

-- Verification after apply:
-- SELECT indexdef FROM pg_indexes WHERE indexname = 'idx_tasks_one_first_email_draft_per_play';
