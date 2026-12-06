-- ============================================================
-- Rollback: 534_crm-accounts-report-and-team-map
-- Drops the two read functions. Nothing stored.
-- ============================================================

DROP FUNCTION IF EXISTS public.crm_team_map(text, integer, integer, integer);
DROP FUNCTION IF EXISTS public.crm_accounts_report(text, text, boolean, text, uuid, text, integer, integer);
