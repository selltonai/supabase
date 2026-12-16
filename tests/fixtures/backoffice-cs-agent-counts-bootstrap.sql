-- Migration 555's contract bootstrap, run after 423's, 432's and 434's (tests/fixtures/backoffice-cs-agent-*-bootstrap.sql).
-- 422, 423, 427, 432 and 434 are then applied as they are. Disposable database only.

-- The two functions as 434 leaves them, filled in by the runner right after 434: what the rollback must restore.
CREATE SCHEMA IF NOT EXISTS contract_555;
CREATE TABLE contract_555.functions_434 (
  signature text PRIMARY KEY,
  definition text NOT NULL,
  comment text,
  acl text
);

-- The task columns 555 reads that 423's bootstrap does not create (159, 176, 214 on a real database).
ALTER TABLE public.tasks ADD COLUMN IF NOT EXISTS sent_at timestamptz;
ALTER TABLE public.tasks ADD COLUMN IF NOT EXISTS send_status text DEFAULT 'not_sent';
ALTER TABLE public.tasks ADD COLUMN IF NOT EXISTS conversation_summary jsonb DEFAULT '{}'::jsonb;
ALTER TYPE public.task_type ADD VALUE IF NOT EXISTS 'nurture_reminder';
