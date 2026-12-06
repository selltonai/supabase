-- ============================================================
-- Migration: 532_free-workspaces-and-staff-domains (stage: next-release/532)
-- Date:      2026-12-04
-- Ticket:    KAN-borce28 (Borce, 4 Dec 2026)
-- Purpose:   1. A workspace created by someone with an email at a listed domain (sellton.ai,
--               internationalmarketingagency.com) opens as Free instead of locked. The list is a table the backoffice
--               edits.
--            2. Free = may work with no end date and is never billed: auto charge is off and stays off, also when a
--               card is added. Staff set it on any workspace, and end it (then a card bills it, else it locks).
-- Projects:  selltonai-database/supabase (owner). selltonai calls free_new_workspace_if_staff from the Clerk webhook;
--            backoffice calls set_workspace_free / end_workspace_free and edits free_signup_domains. selltonai-modal:
--            none (it reads auto_charge_enabled as today).
-- Contract:  Additive: one table, four functions, one trigger on billing_customers.
-- Depends:   530, 531.
-- Rollback:  rollback/532_free-workspaces-and-staff-domains.rollback.sql
-- ============================================================

SET LOCAL lock_timeout = '10s';

CREATE TABLE IF NOT EXISTS public.free_signup_domains (
  domain text PRIMARY KEY CHECK (char_length(domain) BETWEEN 3 AND 253 AND domain = lower(domain)
                                 AND domain LIKE '%.%' AND domain NOT LIKE '%@%'),
  added_by text NOT NULL,
  added_at timestamptz NOT NULL DEFAULT now()
);
ALTER TABLE public.free_signup_domains ENABLE ROW LEVEL SECURITY;
REVOKE ALL ON TABLE public.free_signup_domains FROM PUBLIC, anon, authenticated;
GRANT ALL ON TABLE public.free_signup_domains TO service_role;
INSERT INTO public.free_signup_domains (domain, added_by) VALUES
  ('sellton.ai', 'migration:532'), ('internationalmarketingagency.com', 'migration:532')
ON CONFLICT (domain) DO NOTHING;
COMMENT ON TABLE public.free_signup_domains IS
  '532: a workspace created by someone with an email at one of these domains opens as Free (Sellton''s own). Edited in the backoffice. Service role only.';

-- A running "Free:" override: may work, no end.
CREATE OR REPLACE FUNCTION public.workspace_is_free(p_org_id text)
RETURNS boolean
LANGUAGE sql
STABLE
SECURITY DEFINER
SET search_path = public
AS $$
  SELECT EXISTS (
    SELECT 1 FROM public.organization
     WHERE id = p_org_id AND work_access_mode = 'force_allow' AND starts_with(coalesce(work_access_reason, ''), 'Free: ')
       AND (work_access_until IS NULL OR work_access_until > now())
  );
$$;

-- Free is never billed: auto charge stays off, also when a card is added (which turns it on for everyone else).
CREATE OR REPLACE FUNCTION public.keep_free_workspace_unbilled()
RETURNS trigger
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = public
AS $$
BEGIN
  IF NEW.auto_charge_enabled IS DISTINCT FROM false AND public.workspace_is_free(NEW.organization_id) THEN
    NEW.auto_charge_enabled := false;
  END IF;
  RETURN NEW;
END;
$$;

DROP TRIGGER IF EXISTS billing_customers_keep_free_unbilled ON public.billing_customers;
CREATE TRIGGER billing_customers_keep_free_unbilled
  BEFORE INSERT OR UPDATE OF auto_charge_enabled ON public.billing_customers
  FOR EACH ROW EXECUTE FUNCTION public.keep_free_workspace_unbilled();

-- Staff make a workspace Free. Statuses: free | grant_running | archived | unknown_organization | invalid_request.
CREATE OR REPLACE FUNCTION public.set_workspace_free(p_org_id text, p_why text, p_actor text)
RETURNS jsonb
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = public
AS $$
DECLARE
  v_now timestamptz := now();
  v_actor text := left(coalesce(nullif(btrim(p_actor), ''), 'system'), 320);
BEGIN
  IF nullif(btrim(coalesce(p_why, '')), '') IS NULL THEN
    RETURN jsonb_build_object('status', 'invalid_request');
  END IF;
  PERFORM 1 FROM public.organization WHERE id = p_org_id FOR UPDATE;
  IF NOT FOUND THEN RETURN jsonb_build_object('status', 'unknown_organization'); END IF;
  IF public.workspace_is_archived(p_org_id) THEN RETURN jsonb_build_object('status', 'archived'); END IF;
  PERFORM public.close_past_workspace_grant(p_org_id, v_actor);
  IF EXISTS (SELECT 1 FROM public.workspace_allowances
              WHERE organization_id = p_org_id AND status = 'active' AND kind <> 'goodwill') THEN
    RETURN jsonb_build_object('status', 'grant_running');
  END IF;
  UPDATE public.organization
     SET work_access_mode = 'force_allow', work_access_reason = left('Free: ' || btrim(p_why), 500),
         work_access_until = NULL, work_access_updated_by = v_actor, work_access_updated_at = v_now
   WHERE id = p_org_id;
  INSERT INTO public.billing_customers (organization_id, auto_charge_enabled)
  VALUES (p_org_id, false)
  ON CONFLICT (organization_id) DO UPDATE SET auto_charge_enabled = false, updated_at = v_now;
  RETURN jsonb_build_object('status', 'free');
END;
$$;

-- Staff end Free. With a card: billed from now (auto charge on). Without: locked, as lock_unpaid_workspace locks.
-- Statuses: paying | locked | not_free | unknown_organization.
CREATE OR REPLACE FUNCTION public.end_workspace_free(p_org_id text, p_actor text)
RETURNS jsonb
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = public
AS $$
DECLARE
  v_now timestamptz := now();
  v_org public.organization%ROWTYPE;
  v_actor text := left(coalesce(nullif(btrim(p_actor), ''), 'system'), 320);
  v_lock text;
BEGIN
  SELECT * INTO v_org FROM public.organization WHERE id = p_org_id FOR UPDATE;
  IF NOT FOUND THEN RETURN jsonb_build_object('status', 'unknown_organization'); END IF;
  IF NOT public.workspace_is_free(p_org_id) THEN RETURN jsonb_build_object('status', 'not_free'); END IF;
  UPDATE public.organization
     SET work_access_mode = 'auto', work_access_reason = NULL, work_access_until = NULL,
         work_access_updated_by = v_actor, work_access_updated_at = v_now
   WHERE id = p_org_id;
  IF public.workspace_card_on_file(p_org_id) THEN
    UPDATE public.billing_customers SET auto_charge_enabled = true, updated_at = v_now WHERE organization_id = p_org_id;
    UPDATE public.organization SET payment_lock = NULL, payment_locked_at = NULL, payment_lock_by = NULL WHERE id = p_org_id;
    RETURN jsonb_build_object('status', 'paying');
  END IF;
  UPDATE public.billing_customers SET auto_charge_enabled = true, updated_at = v_now WHERE organization_id = p_org_id;
  v_lock := CASE WHEN v_org.activation_paid_at IS NULL
                      AND NOT EXISTS (SELECT 1 FROM public.billing_customers
                                       WHERE organization_id = p_org_id AND billing_started_at IS NOT NULL)
                 THEN 'not_paid' ELSE 'card_required' END;
  UPDATE public.organization SET payment_lock = v_lock, payment_locked_at = v_now, payment_lock_by = v_actor
   WHERE id = p_org_id;
  RETURN jsonb_build_object('status', 'locked', 'payment_lock', v_lock);
END;
$$;

-- The Clerk webhook, when a workspace is created: its creator's email at a listed domain opens it as Free. Only a
-- workspace the sign-up lock just locked (not one staff locked, never one that works already).
-- Statuses: {freed: true|false, reason}.
CREATE OR REPLACE FUNCTION public.free_new_workspace_if_staff(p_org_id text, p_creator_email text)
RETURNS jsonb
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = public
AS $$
DECLARE
  v_email text := lower(btrim(coalesce(p_creator_email, '')));
  v_domain text := split_part(lower(btrim(coalesce(p_creator_email, ''))), '@', 2);
  v_org public.organization%ROWTYPE;
BEGIN
  IF position('@' IN v_email) = 0 OR NOT EXISTS (SELECT 1 FROM public.free_signup_domains WHERE domain = v_domain) THEN
    RETURN jsonb_build_object('freed', false, 'reason', 'not_a_listed_domain');
  END IF;
  SELECT * INTO v_org FROM public.organization WHERE id = p_org_id FOR UPDATE;
  IF NOT FOUND THEN RETURN jsonb_build_object('freed', false, 'reason', 'unknown_organization'); END IF;
  IF v_org.payment_lock IS DISTINCT FROM 'not_paid' OR v_org.payment_lock_by IS DISTINCT FROM 'system:signup'
     OR v_org.work_access_mode <> 'auto' THEN
    RETURN jsonb_build_object('freed', false, 'reason', 'not_a_new_locked_workspace');
  END IF;
  PERFORM public.set_workspace_free(p_org_id, 'created by ' || v_email, 'system:signup');
  RETURN jsonb_build_object('freed', true);
END;
$$;

DO $$
DECLARE f text;
BEGIN
  FOREACH f IN ARRAY ARRAY['public.workspace_is_free(text)', 'public.keep_free_workspace_unbilled()',
                           'public.set_workspace_free(text, text, text)', 'public.end_workspace_free(text, text)',
                           'public.free_new_workspace_if_staff(text, text)'] LOOP
    EXECUTE 'REVOKE ALL ON FUNCTION ' || f || ' FROM PUBLIC, anon, authenticated';
    EXECUTE 'GRANT EXECUTE ON FUNCTION ' || f || ' TO service_role';
  END LOOP;
END $$;
