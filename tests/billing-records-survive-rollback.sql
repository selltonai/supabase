\set ON_ERROR_STOP on
-- 554's rollback: with an orphan billing row (its workspace deleted under 554) the key comes back NOT VALID; without
-- one it is validated; a workspace delete cascades again. Runs after rollback/554 in its own database.
DO $$
DECLARE t TEXT; valid BOOLEAN;
BEGIN
  FOREACH t IN ARRAY ARRAY['billing_invoices', 'billing_cycle_charges', 'billing_credits', 'billing_allowance_deductions', 'billing_customers'] LOOP
    SELECT convalidated INTO valid FROM pg_constraint WHERE conname = t || '_organization_id_fkey' AND confdeltype = 'c';
    IF valid IS NULL THEN RAISE EXCEPTION 'failed: % has no cascading key after the rollback', t; END IF;
    IF valid <> (t <> 'billing_invoices') THEN RAISE EXCEPTION 'failed: % key valid=% (the orphan invoice keeps it NOT VALID)', t, valid; END IF;
    IF EXISTS (SELECT 1 FROM pg_trigger WHERE tgname = 'trg_' || t || '_workspace_exists') THEN RAISE EXCEPTION 'failed: % trigger left', t; END IF;
  END LOOP;
  IF to_regprocedure('public.billing_record_workspace_exists()') IS NOT NULL THEN RAISE EXCEPTION 'failed: the function is left'; END IF;
  IF (SELECT count(*) FROM public.billing_invoices WHERE organization_id = 'org_r554_gone') <> 1 THEN RAISE EXCEPTION 'failed: the rollback lost the orphan'; END IF;
  INSERT INTO public.organization (id, name) VALUES ('org_r554_new', 'R');
  INSERT INTO public.billing_customers (organization_id) VALUES ('org_r554_new');
  DELETE FROM public.organization WHERE id = 'org_r554_new';
  IF EXISTS (SELECT 1 FROM public.billing_customers WHERE organization_id = 'org_r554_new') THEN RAISE EXCEPTION 'failed: no cascade after the rollback'; END IF;
END;
$$;
\echo '554 rollback: passed'
