-- ============================================================
-- Migration: 554_billing-records-survive-workspace-delete (stage: next-release/554)
-- Date:      2026-12-14
-- Status:    Lane D1 (GAP-701 point 3; W2's ASK of 2026-12-07 18:04, Borce's answer: billing records stay, for tax).
-- Purpose:   Deleting a workspace (`organization`) no longer deletes its billing records. Five tables lose their
--            ON DELETE CASCADE key to organization and keep the column:
--              billing_invoices, billing_cycle_charges, billing_credits, billing_allowance_deductions,
--              billing_customers (the invoice's addressee and the Stripe customer).
--            org_seats keeps cascading: seats are not a tax record.
--            In place of each key, a trigger checks that a new row (or a changed organization_id) names an existing
--            workspace, with the foreign key's error code (23503) and its row lock (FOR KEY SHARE), so a write that
--            failed before still fails. Rows whose workspace is gone can still be updated (an invoice paid later);
--            only a changed organization_id is checked.
--            The keys between these tables (cycle charges and allowance deductions to invoices, usage to invoices,
--            referrals to credits) are ON DELETE SET NULL and stay; the rows they join all stay now.
-- Projects:  selltonai (GAP-701's route: after this lands, `BILLING_RECORDS_SURVIVE_ORG_DELETE` flips on the same
--            line, W2). selltonai-modal and the backoffice read and write these tables by organization_id and never
--            join them to organization through the key (checked 2026-12-14: no PostgREST embed in any repo).
--            Whatever else deletes an organization (the backoffice, a cleanup) now leaves these rows too.
-- Privacy:   billing_customers keeps the billing contact after a delete, as the tax record needs. Nothing else of
--            the workspace is kept by this migration.
-- Contract:  no shape changes; grants and RLS of the five tables unchanged.
-- Rollback:  rollback/554_billing-records-survive-workspace-delete.rollback.sql.
-- ============================================================
SET LOCAL lock_timeout = '10s';

CREATE OR REPLACE FUNCTION public.billing_record_workspace_exists()
RETURNS trigger
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = public, pg_temp
AS $$
BEGIN
  IF TG_OP = 'UPDATE' AND NEW.organization_id IS NOT DISTINCT FROM OLD.organization_id THEN
    RETURN NEW;
  END IF;
  -- as the key did: the workspace must exist, and stays until this row's transaction ends
  PERFORM 1 FROM public.organization o WHERE o.id = NEW.organization_id FOR KEY SHARE;
  IF NOT FOUND THEN
    RAISE EXCEPTION 'insert or update on table "%" violates the billing record''s workspace check', TG_TABLE_NAME
      USING ERRCODE = '23503',
            DETAIL = format('Key (organization_id)=(%s) is not present in table "organization".', NEW.organization_id);
  END IF;
  RETURN NEW;
END;
$$;
REVOKE ALL ON FUNCTION public.billing_record_workspace_exists() FROM PUBLIC, anon, authenticated;
COMMENT ON FUNCTION public.billing_record_workspace_exists() IS
  '554 (GAP-701): a billing record names an existing workspace when written; it stays after the workspace is deleted.';

ALTER TABLE public.billing_invoices DROP CONSTRAINT IF EXISTS billing_invoices_organization_id_fkey;
DROP TRIGGER IF EXISTS trg_billing_invoices_workspace_exists ON public.billing_invoices;
CREATE TRIGGER trg_billing_invoices_workspace_exists
  BEFORE INSERT OR UPDATE OF organization_id ON public.billing_invoices
  FOR EACH ROW EXECUTE FUNCTION public.billing_record_workspace_exists();
COMMENT ON COLUMN public.billing_invoices.organization_id IS
  'The workspace. No foreign key since 554: the row stays after the workspace is deleted (tax record, GAP-701); a new row must name an existing workspace (trg_billing_invoices_workspace_exists).';

ALTER TABLE public.billing_cycle_charges DROP CONSTRAINT IF EXISTS billing_cycle_charges_organization_id_fkey;
DROP TRIGGER IF EXISTS trg_billing_cycle_charges_workspace_exists ON public.billing_cycle_charges;
CREATE TRIGGER trg_billing_cycle_charges_workspace_exists
  BEFORE INSERT OR UPDATE OF organization_id ON public.billing_cycle_charges
  FOR EACH ROW EXECUTE FUNCTION public.billing_record_workspace_exists();
COMMENT ON COLUMN public.billing_cycle_charges.organization_id IS
  'The workspace. No foreign key since 554: the row stays after the workspace is deleted (tax record, GAP-701); a new row must name an existing workspace (trg_billing_cycle_charges_workspace_exists).';

ALTER TABLE public.billing_credits DROP CONSTRAINT IF EXISTS billing_credits_organization_id_fkey;
DROP TRIGGER IF EXISTS trg_billing_credits_workspace_exists ON public.billing_credits;
CREATE TRIGGER trg_billing_credits_workspace_exists
  BEFORE INSERT OR UPDATE OF organization_id ON public.billing_credits
  FOR EACH ROW EXECUTE FUNCTION public.billing_record_workspace_exists();
COMMENT ON COLUMN public.billing_credits.organization_id IS
  'The workspace. No foreign key since 554: the row stays after the workspace is deleted (tax record, GAP-701); a new row must name an existing workspace (trg_billing_credits_workspace_exists).';

ALTER TABLE public.billing_allowance_deductions DROP CONSTRAINT IF EXISTS billing_allowance_deductions_organization_id_fkey;
DROP TRIGGER IF EXISTS trg_billing_allowance_deductions_workspace_exists ON public.billing_allowance_deductions;
CREATE TRIGGER trg_billing_allowance_deductions_workspace_exists
  BEFORE INSERT OR UPDATE OF organization_id ON public.billing_allowance_deductions
  FOR EACH ROW EXECUTE FUNCTION public.billing_record_workspace_exists();
COMMENT ON COLUMN public.billing_allowance_deductions.organization_id IS
  'The workspace. No foreign key since 554: the row stays after the workspace is deleted (tax record, GAP-701); a new row must name an existing workspace (trg_billing_allowance_deductions_workspace_exists).';

ALTER TABLE public.billing_customers DROP CONSTRAINT IF EXISTS billing_customers_organization_id_fkey;
DROP TRIGGER IF EXISTS trg_billing_customers_workspace_exists ON public.billing_customers;
CREATE TRIGGER trg_billing_customers_workspace_exists
  BEFORE INSERT OR UPDATE OF organization_id ON public.billing_customers
  FOR EACH ROW EXECUTE FUNCTION public.billing_record_workspace_exists();
COMMENT ON COLUMN public.billing_customers.organization_id IS
  'The workspace. No foreign key since 554: the row stays after the workspace is deleted (tax record, GAP-701); a new row must name an existing workspace (trg_billing_customers_workspace_exists).';
