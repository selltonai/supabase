-- Reverses 554: the five billing tables cascade from organization again, and the triggers go.
-- Rows whose workspace was deleted while 554 held (orphans) cannot satisfy the key: it comes back NOT VALID (new rows
-- are checked, and a workspace delete cascades to its rows again), and is validated only where a table has no orphan.
-- Find them first:
--   SELECT 'billing_invoices', count(*) FROM public.billing_invoices b
--    WHERE NOT EXISTS (SELECT 1 FROM public.organization o WHERE o.id = b.organization_id);   -- and the other four
-- Do not delete orphans to make the key valid: they are the tax records 554 kept.
SET LOCAL lock_timeout = '10s';

DROP TRIGGER IF EXISTS trg_billing_invoices_workspace_exists ON public.billing_invoices;
COMMENT ON COLUMN public.billing_invoices.organization_id IS NULL;
DO $$
BEGIN
  IF NOT EXISTS (SELECT 1 FROM pg_constraint WHERE conname = 'billing_invoices_organization_id_fkey' AND conrelid = 'public.billing_invoices'::regclass) THEN
    ALTER TABLE public.billing_invoices ADD CONSTRAINT billing_invoices_organization_id_fkey
      FOREIGN KEY (organization_id) REFERENCES public.organization(id) ON DELETE CASCADE NOT VALID;
  END IF;
  IF NOT EXISTS (SELECT 1 FROM public.billing_invoices b WHERE NOT EXISTS (SELECT 1 FROM public.organization o WHERE o.id = b.organization_id)) THEN
    ALTER TABLE public.billing_invoices VALIDATE CONSTRAINT billing_invoices_organization_id_fkey;
  END IF;
END;
$$;

DROP TRIGGER IF EXISTS trg_billing_cycle_charges_workspace_exists ON public.billing_cycle_charges;
COMMENT ON COLUMN public.billing_cycle_charges.organization_id IS NULL;
DO $$
BEGIN
  IF NOT EXISTS (SELECT 1 FROM pg_constraint WHERE conname = 'billing_cycle_charges_organization_id_fkey' AND conrelid = 'public.billing_cycle_charges'::regclass) THEN
    ALTER TABLE public.billing_cycle_charges ADD CONSTRAINT billing_cycle_charges_organization_id_fkey
      FOREIGN KEY (organization_id) REFERENCES public.organization(id) ON DELETE CASCADE NOT VALID;
  END IF;
  IF NOT EXISTS (SELECT 1 FROM public.billing_cycle_charges b WHERE NOT EXISTS (SELECT 1 FROM public.organization o WHERE o.id = b.organization_id)) THEN
    ALTER TABLE public.billing_cycle_charges VALIDATE CONSTRAINT billing_cycle_charges_organization_id_fkey;
  END IF;
END;
$$;

DROP TRIGGER IF EXISTS trg_billing_credits_workspace_exists ON public.billing_credits;
COMMENT ON COLUMN public.billing_credits.organization_id IS NULL;
DO $$
BEGIN
  IF NOT EXISTS (SELECT 1 FROM pg_constraint WHERE conname = 'billing_credits_organization_id_fkey' AND conrelid = 'public.billing_credits'::regclass) THEN
    ALTER TABLE public.billing_credits ADD CONSTRAINT billing_credits_organization_id_fkey
      FOREIGN KEY (organization_id) REFERENCES public.organization(id) ON DELETE CASCADE NOT VALID;
  END IF;
  IF NOT EXISTS (SELECT 1 FROM public.billing_credits b WHERE NOT EXISTS (SELECT 1 FROM public.organization o WHERE o.id = b.organization_id)) THEN
    ALTER TABLE public.billing_credits VALIDATE CONSTRAINT billing_credits_organization_id_fkey;
  END IF;
END;
$$;

DROP TRIGGER IF EXISTS trg_billing_allowance_deductions_workspace_exists ON public.billing_allowance_deductions;
COMMENT ON COLUMN public.billing_allowance_deductions.organization_id IS NULL;
DO $$
BEGIN
  IF NOT EXISTS (SELECT 1 FROM pg_constraint WHERE conname = 'billing_allowance_deductions_organization_id_fkey' AND conrelid = 'public.billing_allowance_deductions'::regclass) THEN
    ALTER TABLE public.billing_allowance_deductions ADD CONSTRAINT billing_allowance_deductions_organization_id_fkey
      FOREIGN KEY (organization_id) REFERENCES public.organization(id) ON DELETE CASCADE NOT VALID;
  END IF;
  IF NOT EXISTS (SELECT 1 FROM public.billing_allowance_deductions b WHERE NOT EXISTS (SELECT 1 FROM public.organization o WHERE o.id = b.organization_id)) THEN
    ALTER TABLE public.billing_allowance_deductions VALIDATE CONSTRAINT billing_allowance_deductions_organization_id_fkey;
  END IF;
END;
$$;

DROP TRIGGER IF EXISTS trg_billing_customers_workspace_exists ON public.billing_customers;
COMMENT ON COLUMN public.billing_customers.organization_id IS NULL;
DO $$
BEGIN
  IF NOT EXISTS (SELECT 1 FROM pg_constraint WHERE conname = 'billing_customers_organization_id_fkey' AND conrelid = 'public.billing_customers'::regclass) THEN
    ALTER TABLE public.billing_customers ADD CONSTRAINT billing_customers_organization_id_fkey
      FOREIGN KEY (organization_id) REFERENCES public.organization(id) ON DELETE CASCADE NOT VALID;
  END IF;
  IF NOT EXISTS (SELECT 1 FROM public.billing_customers b WHERE NOT EXISTS (SELECT 1 FROM public.organization o WHERE o.id = b.organization_id)) THEN
    ALTER TABLE public.billing_customers VALIDATE CONSTRAINT billing_customers_organization_id_fkey;
  END IF;
END;
$$;

DROP FUNCTION IF EXISTS public.billing_record_workspace_exists();
