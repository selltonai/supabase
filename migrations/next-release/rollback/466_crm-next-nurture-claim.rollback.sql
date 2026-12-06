-- Reverses 466: drops the due query and the claim. deals.next_nurture_at and its index stay (460). Modal's dispatcher
-- and followup_pass (M-7) must stop calling them first.
SET LOCAL lock_timeout = '10s';

DROP FUNCTION IF EXISTS public.claim_crm_due_deals(TEXT, TIMESTAMPTZ, INTEGER);
DROP FUNCTION IF EXISTS public.crm_due_nurture_workspaces(TIMESTAMPTZ, INTEGER);
