-- Stage columns the CRM scale proof's hot queries read and the core fixture lacks (as the 466 and 470 suites add them
-- in their own transactions): deals.snoozed_until (466's due query), tasks.due_date and tasks.completed_at (468, 470).
-- A disposable database only; never run against a deployed database.
ALTER TABLE public.deals ADD COLUMN IF NOT EXISTS snoozed_until TIMESTAMPTZ;
ALTER TABLE public.tasks ADD COLUMN IF NOT EXISTS due_date TIMESTAMPTZ, ADD COLUMN IF NOT EXISTS completed_at TIMESTAMPTZ;
