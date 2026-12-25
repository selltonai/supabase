-- ============================================================
-- Migration: 552_tasks-extended-for-the-engine (stage: next-release/552)
-- Renumbered: 537 to 552 on 2026-12-14 (stage took 533 to 547 for the CRM, LinkedIn and outreach work).
-- Date:      2026-12-04
-- Status:    Lane D (card D1-13) for Zoran's review. Not applied anywhere.
-- Purpose:   public.tasks + due, snooze, source row, priority, owner, proposed, prepared, for the engine's tasks (E-T1:
--            tasks with a source row, self-closing, priority from facts, GET /next) and the contract's Task shape
--            (CONTRACT_CONVERSATION_V1 section 8: due_at, owner, proposed, source {kind, id}, prepared {kind, id}).
--            Reused, not duplicated (they exist and the old product fills them):
--              due       -> due_date (timestamptz; indexed by idx_tasks_org_due_date)
--              priority  -> priority (low, normal, high, urgent) and priority_rank (1 to 4, set from priority by
--                           trigger_set_task_priority_rank); the engine writes `priority` from its facts
--              owner     -> assigned_to_user_id (246; NULL becomes created_by_user_id by its trigger)
--            New, six columns:
--              snoozed_until               hidden from Next until then; due_date stays (overdue is still overdue)
--              source_kind, source_id      the row that made the task and whose state closes it
--              proposed                    true: a proposal waiting for accept (a hygiene fix, a set's next step)
--              prepared_kind, prepared_id  what is ready to do it: draft, number, brief, thread (more may come; the door
--                                          renders an unknown kind as "open")
-- Why here:  the spec (9.5) extends the web's tasks rather than making a second task table, so the web, Modal and the
--            engine keep one list. The alternative, an engine_task_details side table keyed by task id, buys nothing:
--            the engine's task rows sit in tasks either way, and a join on every Next read costs more than six
--            nullable columns.
-- Projects:  sellton-new-engine (writes and reads the new columns, E-T1). selltonai (the web) and selltonai-modal
--            read and write tasks and never name the new columns; selltonai-gmail-api reads tasks. Backoffice: none.
-- Contract:  Strictly additive to a live old-product table:
--            - six nullable columns, no default: catalogue-only, no table rewrite, no backfill; every existing row
--              reads NULL; every old insert and update works as before and leaves them NULL;
--            - two CHECKs on the new columns only, NOT VALID: they hold for every new or changed row, and skip the
--              scan of existing rows (all NULL, so valid) that would run under the ALTER's lock;
--            - no existing column, constraint, trigger, index, grant or comment changes; no new trigger;
--            - no new index. The engine's reads use the existing ones: an owner's Next by
--              idx_tasks_org_status_priority_created / idx_tasks_assigned_to_user_id, a source's open tasks by
--              idx_tasks_org_status then the source filter (a workspace's open tasks are few). A plain CREATE INDEX
--              would hold the ALTER's ACCESS EXCLUSIVE lock for a full scan of tasks inside the runner's transaction,
--              blocking the web. If the source lookup needs its own index later, it is built by hand first with
--              CREATE INDEX CONCURRENTLY IF NOT EXISTS idx_tasks_org_source ON public.tasks
--                (organization_id, source_kind, source_id) WHERE source_kind IS NOT NULL;
--              and then a migration with the same statement without CONCURRENTLY does nothing.
--            The lock: one ALTER TABLE takes ACCESS EXCLUSIVE on tasks for the catalogue change only (milliseconds);
--            lock_timeout 10s makes it give up, not queue the web behind it, if a long transaction holds tasks.
--            Rows the engine writes are visible to the web's task lists and counts (they are tasks): E-T1 and W
--            decide what the old screens show (see the D1-13 report).
-- Depends:   public.tasks with assigned_to_user_id (246), priority and priority_rank (185), due_date.
-- Rollback:  rollback/552_tasks-extended-for-the-engine.rollback.sql
-- Re-apply:  idempotent (ADD COLUMN IF NOT EXISTS; each check added only when missing); a second run changes nothing.
-- ============================================================

SET LOCAL lock_timeout = '10s';

ALTER TABLE public.tasks
  ADD COLUMN IF NOT EXISTS snoozed_until timestamptz,
  ADD COLUMN IF NOT EXISTS source_kind text,
  ADD COLUMN IF NOT EXISTS source_id text,
  ADD COLUMN IF NOT EXISTS proposed boolean,
  ADD COLUMN IF NOT EXISTS prepared_kind text,
  ADD COLUMN IF NOT EXISTS prepared_id text;

-- A source and a prepared thing are each a pair: both or neither, the kind a short key, the id not empty.
DO $$
BEGIN
  IF NOT EXISTS (SELECT 1 FROM pg_constraint WHERE conrelid = 'public.tasks'::regclass AND conname = 'tasks_source_check') THEN
    ALTER TABLE public.tasks ADD CONSTRAINT tasks_source_check CHECK (
      (source_kind IS NULL AND source_id IS NULL)
      OR (source_kind IS NOT NULL AND source_id IS NOT NULL AND source_kind ~ '^[a-z][a-z0-9_]{0,39}$' AND source_id <> '')
    ) NOT VALID;
  END IF;
  IF NOT EXISTS (SELECT 1 FROM pg_constraint WHERE conrelid = 'public.tasks'::regclass AND conname = 'tasks_prepared_check') THEN
    ALTER TABLE public.tasks ADD CONSTRAINT tasks_prepared_check CHECK (
      (prepared_kind IS NULL AND prepared_id IS NULL)
      OR (prepared_kind IS NOT NULL AND prepared_id IS NOT NULL AND prepared_kind ~ '^[a-z][a-z0-9_]{0,39}$' AND prepared_id <> '')
    ) NOT VALID;
  END IF;
END $$;

COMMENT ON COLUMN public.tasks.snoozed_until IS
  'Engine (E-T1): the task is hidden from Next until this time; NULL is not snoozed. due_date is not moved. The CRM '
  'call snooze (376) still moves due_date and writes metadata.snoozed_at.';
COMMENT ON COLUMN public.tasks.source_kind IS
  'Engine (E-T1): the kind of row that made the task and closes it when satisfied (inbound_event, person_event, '
  'engine_action, deal, contact, signal, play, list, ...); a short key. NULL for the old product''s tasks.';
COMMENT ON COLUMN public.tasks.source_id IS
  'Engine (E-T1): the id of the source row (text: uuids and provider ids alike); set together with source_kind.';
COMMENT ON COLUMN public.tasks.proposed IS
  'Engine (E-T1): true while the task is a proposal waiting for accept (then false); NULL or false is a task.';
COMMENT ON COLUMN public.tasks.prepared_kind IS
  'Engine (E-T1): what is ready to do the task: draft, number, brief, thread (a kind the door does not know renders as '
  '"open"); set together with prepared_id.';
COMMENT ON COLUMN public.tasks.prepared_id IS
  'Engine (E-T1): the id of the prepared thing; set together with prepared_kind.';

-- Verify (read-only): the six columns, the two checks.
SELECT column_name, data_type FROM information_schema.columns
 WHERE table_schema = 'public' AND table_name = 'tasks'
   AND column_name IN ('snoozed_until', 'source_kind', 'source_id', 'proposed', 'prepared_kind', 'prepared_id');
SELECT conname, convalidated FROM pg_constraint
 WHERE conrelid = 'public.tasks'::regclass AND conname IN ('tasks_source_check', 'tasks_prepared_check');
