\set ON_ERROR_STOP on

-- 554 (GAP-701 point 3): a workspace delete keeps its billing records, org_seats still go, and a new billing row must
-- name an existing workspace. On stage's schema (operations/schema-dumps/stage-schema.sql) with 554 applied. Run with
-- tests/run-billing-records-survive-contract.sh. Everything rolls back. A disposable database only.
BEGIN;
SET LOCAL TIME ZONE 'UTC';

CREATE FUNCTION pg_temp.is(ok BOOLEAN, what TEXT) RETURNS VOID LANGUAGE plpgsql AS $$
BEGIN IF NOT ok THEN RAISE EXCEPTION 'failed: %', what; END IF; END $$;

-- The same five tables, the trigger on each, no key to organization; org_seats keeps its cascade
DO $$
DECLARE t TEXT;
BEGIN
  FOREACH t IN ARRAY ARRAY['billing_invoices', 'billing_cycle_charges', 'billing_credits', 'billing_allowance_deductions', 'billing_customers'] LOOP
    PERFORM pg_temp.is(NOT EXISTS (SELECT 1 FROM pg_constraint WHERE conrelid = ('public.' || t)::regclass AND contype = 'f'
                                     AND confrelid = 'public.organization'::regclass), t || ' has no key to organization');
    PERFORM pg_temp.is(EXISTS (SELECT 1 FROM pg_trigger WHERE tgrelid = ('public.' || t)::regclass AND tgname = 'trg_' || t || '_workspace_exists'
                                 AND NOT tgisinternal), t || ' has its workspace trigger');
  END LOOP;
  PERFORM pg_temp.is(EXISTS (SELECT 1 FROM pg_constraint WHERE conname = 'org_seats_organization_id_fkey' AND confdeltype = 'c'), 'org_seats still cascades');
  PERFORM pg_temp.is(NOT has_function_privilege('authenticated', 'public.billing_record_workspace_exists()', 'EXECUTE')
                     AND NOT has_function_privilege('anon', 'public.billing_record_workspace_exists()', 'EXECUTE'), 'the trigger function is not the API roles''');
END;
$$;

-- A workspace with every kind of billing record, and a seat
INSERT INTO public.organization (id, name) VALUES ('org_b554_a', 'Billing A'), ('org_b554_b', 'Billing B');
DO $$
DECLARE inv UUID; cred UUID;
BEGIN
  INSERT INTO public.billing_customers (organization_id) VALUES ('org_b554_a');
  INSERT INTO public.billing_invoices (organization_id, period_start, period_end) VALUES ('org_b554_a', now() - interval '28 days', now()) RETURNING id INTO inv;
  INSERT INTO public.billing_cycle_charges (organization_id, cycle_start, charge_key, weeks, amount_usd, status, invoice_id)
  VALUES ('org_b554_a', date_trunc('week', now())::date, 'infrastructure', 4, 47, 'invoiced', inv);
  INSERT INTO public.billing_credits (organization_id, kind, amount_usd, remaining_usd, created_by) VALUES ('org_b554_a', 'manual', 10, 10, 'test') RETURNING id INTO cred;
  INSERT INTO public.billing_allowance_deductions (organization_id, allowance_id, deduction_key, covers, amount_usd, period_start, status, invoice_id)
  VALUES ('org_b554_a', cred, 'invoice:2026-12-14', 'invoice', 5, now(), 'applied', inv);
  INSERT INTO public.org_seats (organization_id, clerk_user_id, clerk_membership_id) VALUES ('org_b554_a', 'user_b554', 'mem_b554');
END;
$$;

-- 1. The workspace delete: billing records stay, with their links to each other; the seat goes
DELETE FROM public.organization WHERE id = 'org_b554_a';
SELECT pg_temp.is((SELECT count(*) FROM public.billing_customers WHERE organization_id = 'org_b554_a') = 1, 'customer kept');
SELECT pg_temp.is((SELECT count(*) FROM public.billing_invoices WHERE organization_id = 'org_b554_a') = 1, 'invoice kept');
SELECT pg_temp.is((SELECT count(*) FROM public.billing_cycle_charges c JOIN public.billing_invoices i ON i.id = c.invoice_id WHERE c.organization_id = 'org_b554_a') = 1, 'charge kept, still on its invoice');
SELECT pg_temp.is((SELECT count(*) FROM public.billing_credits WHERE organization_id = 'org_b554_a') = 1, 'credit kept');
SELECT pg_temp.is((SELECT count(*) FROM public.billing_allowance_deductions d JOIN public.billing_invoices i ON i.id = d.invoice_id WHERE d.organization_id = 'org_b554_a') = 1, 'deduction kept, still on its invoice');
SELECT pg_temp.is((SELECT count(*) FROM public.org_seats WHERE organization_id = 'org_b554_a') = 0, 'seat deleted with the workspace');

-- 2. A kept record can still be updated (an invoice paid later), without naming a workspace again
UPDATE public.billing_invoices SET period_end = period_end + interval '1 second' WHERE organization_id = 'org_b554_a';
UPDATE public.billing_cycle_charges SET status = 'waived' WHERE organization_id = 'org_b554_a';
SELECT pg_temp.is((SELECT status FROM public.billing_cycle_charges WHERE organization_id = 'org_b554_a') = 'waived', 'a kept charge updates');

-- 3. A new row, or a changed organization_id, must name an existing workspace: 23503, as the key answered
DO $$
DECLARE t TEXT; sql TEXT; n INT := 0;
BEGIN
  FOREACH t IN ARRAY ARRAY['customer', 'invoice', 'charge', 'credit', 'deduction', 'move an invoice', 'move a kept invoice'] LOOP
    sql := CASE t
      WHEN 'customer' THEN $q$INSERT INTO public.billing_customers (organization_id) VALUES ('org_b554_none')$q$
      WHEN 'invoice' THEN $q$INSERT INTO public.billing_invoices (organization_id, period_start, period_end) VALUES ('org_b554_none', now(), now())$q$
      WHEN 'charge' THEN $q$INSERT INTO public.billing_cycle_charges (organization_id, cycle_start, charge_key, weeks, amount_usd) VALUES ('org_b554_none', date_trunc('week', now())::date, 'infrastructure', 4, 1)$q$
      WHEN 'credit' THEN $q$INSERT INTO public.billing_credits (organization_id, kind, amount_usd, remaining_usd, created_by) VALUES ('org_b554_none', 'manual', 1, 1, 't')$q$
      WHEN 'deduction' THEN $q$INSERT INTO public.billing_allowance_deductions (organization_id, allowance_id, deduction_key, covers, amount_usd, period_start) VALUES ('org_b554_none', gen_random_uuid(), 'usage:2026-12-14', 'usage', 1, now())$q$
      WHEN 'move an invoice' THEN $q$UPDATE public.billing_invoices SET organization_id = 'org_b554_none' WHERE organization_id = 'org_b554_a'$q$
      ELSE $q$UPDATE public.billing_invoices SET organization_id = 'org_b554_gone' WHERE organization_id = 'org_b554_a'$q$ END;
    BEGIN
      EXECUTE sql;
      RAISE EXCEPTION 'failed: % with no workspace was written', t;
    EXCEPTION WHEN foreign_key_violation THEN n := n + 1;
    END;
  END LOOP;
  PERFORM pg_temp.is(n = 7, 'every write naming no workspace refused');
END;
$$;

-- 4. Writes for a workspace that exists work as before, and moving a kept row to a live workspace is allowed
INSERT INTO public.billing_invoices (organization_id, period_start, period_end) VALUES ('org_b554_b', now(), now());
INSERT INTO public.billing_customers (organization_id) VALUES ('org_b554_b');
UPDATE public.billing_credits SET organization_id = 'org_b554_b' WHERE organization_id = 'org_b554_a';
SELECT pg_temp.is((SELECT count(*) FROM public.billing_credits WHERE organization_id = 'org_b554_b') = 1, 'a row moves to a live workspace');

-- 5. The row lock the key took (FOR KEY SHARE) is checked with two sessions in the runner.

ROLLBACK;
\echo '554 billing records survive a workspace delete: passed'
