-- Stage columns the CRM scale proof's hot queries read and the core fixture lacks (as the 466 and 470 suites add them
-- in their own transactions): deals.snoozed_until (466's due query), tasks.due_date and tasks.completed_at (468, 470).
-- A disposable database only; never run against a deployed database.
ALTER TABLE public.deals ADD COLUMN IF NOT EXISTS snoozed_until TIMESTAMPTZ;
ALTER TABLE public.tasks ADD COLUMN IF NOT EXISTS due_date TIMESTAMPTZ, ADD COLUMN IF NOT EXISTS completed_at TIMESTAMPTZ;

-- The indexes stage and production have on company_contacts (release_1.0.0 93, 205, 209) and the core fixture lacks.
-- Without them 349's validate_crm_deal_activity_scope scans company_contacts for every activity insert, and the
-- 1,000,000-activity seed runs for hours (profile 2026-12-02 at 20,000 deals: 186 of 232 seconds in that check).
CREATE INDEX IF NOT EXISTS idx_company_contacts_company_id ON public.company_contacts (company_id);
CREATE INDEX IF NOT EXISTS idx_company_contacts_contact_id ON public.company_contacts (contact_id);
