-- ============================================================
-- Migration: 531_lock-new-workspaces-always (stage: next-release/531)
-- Date:      2026-12-04
-- Ticket:    KAN-borce28 (Borce, 4 Dec 2026: "No switches, switch should be on!")
-- Purpose:   Every new sign-up is locked, with no setting to turn it off. 530 locked only while
--            billing_settings.lock_new_workspaces was 1; that setting goes. Only Clerk workspace ids are locked, as
--            before: rows that tests and jobs insert by hand keep working.
-- Projects:  selltonai-database/supabase (owner). The backoffice drops its switch in the same release.
-- Contract:  The trigger function is replaced; the setting row is deleted. Nothing else changes.
-- Depends:   530.
-- Rollback:  rollback/531_lock-new-workspaces-always.rollback.sql (puts the setting back, off).
-- ============================================================

SET LOCAL lock_timeout = '10s';

CREATE OR REPLACE FUNCTION public.lock_new_workspace()
RETURNS trigger
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = public
AS $$
BEGIN
  IF NEW.payment_lock IS NULL
     AND NEW.id ~ '^org_[0-9A-Za-z]{20,}$'
     AND NEW.activation_paid_at IS NULL THEN
    NEW.payment_lock := 'not_paid';
    NEW.payment_locked_at := now();
    NEW.payment_lock_by := 'system:signup';
  END IF;
  RETURN NEW;
END;
$$;

REVOKE ALL ON FUNCTION public.lock_new_workspace() FROM PUBLIC, anon, authenticated;
GRANT EXECUTE ON FUNCTION public.lock_new_workspace() TO service_role;

DELETE FROM public.billing_settings WHERE key = 'lock_new_workspaces';

COMMENT ON FUNCTION public.lock_new_workspace() IS
  '531: every new sign-up (a Clerk workspace id, not yet activated) is locked as not_paid. No setting.';
