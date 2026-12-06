-- ============================================================
-- Migration: 472_crm-quiet-company-link
-- Date:      2026-12-01
-- Purpose:   CRM build, LANE DB review of supabase#119 finding 1 (main session default 2026-12-01: an import link
--            never opens a deal; plan C44, imports are quiet).
--            sync_crm_deal_from_company_contact (350, the AFTER INSERT trigger on company_contacts) returns at once
--            when the transaction set app.crm_link_quiet = 'on'. LANE I's crm_link_company_contacts (482) sets it with
--            set_config('app.crm_link_quiet', 'on', true) before its insert, so linking a person who already has a
--            pipeline stage to a company an import made projects nothing and opens no deal. Every other insert into
--            company_contacts (the list import, the app, Modal) behaves exactly as in 350.
-- Projects:  selltonai-database/supabase (owner); LANE I's 482 (supabase#119) sets the switch.
-- Contract:  The trigger function keeps its name, signature and trigger; the body is 350's plus the first IF.
--            No table, column or data change. The switch is transaction-local (set_config(..., true)).
-- Depends:   350_crm-deals-contact-projection.sql.
-- Rollback:  rollback/472_crm-quiet-company-link.rollback.sql
-- Merge:     after #116, #117, #118 and before #119 (482 relies on it).
-- ============================================================

SET LOCAL lock_timeout = '10s';

CREATE OR REPLACE FUNCTION public.sync_crm_deal_from_company_contact()
RETURNS TRIGGER
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = public, pg_temp
AS $$
DECLARE
  v_contact_stage TEXT;
BEGIN
  -- 472: a link written by an import (crm_link_company_contacts) is quiet: it never projects a deal.
  IF COALESCE(current_setting('app.crm_link_quiet', TRUE), '') = 'on' THEN
    RETURN NEW;
  END IF;

  SELECT c.pipeline_stage
  INTO v_contact_stage
  FROM public.contacts c
  WHERE c.id = NEW.contact_id
    AND c.organization_id = NEW.organization_id;

  IF v_contact_stage IS NULL THEN
    RETURN NEW;
  END IF;

  BEGIN
    PERFORM public.project_contact_to_crm_deal(NEW.contact_id);
  EXCEPTION WHEN OTHERS THEN
    BEGIN
      INSERT INTO public.crm_deal_projection_failures (
        organization_id,
        contact_id,
        contact_stage,
        error_code,
        error_message
      ) VALUES (
        NEW.organization_id,
        NEW.contact_id,
        v_contact_stage,
        SQLSTATE,
        SQLERRM
      );
    EXCEPTION WHEN OTHERS THEN
      RAISE WARNING 'CRM deal projection and failure logging failed for company contact %: %', NEW.id, SQLERRM;
    END;
  END;

  RETURN NEW;
END;
$$;

COMMENT ON FUNCTION public.sync_crm_deal_from_company_contact() IS
  '350, changed by 472: projects the linked person onto a deal, except when the transaction set app.crm_link_quiet = on (an import link, C44).';

REVOKE ALL ON FUNCTION public.sync_crm_deal_from_company_contact() FROM PUBLIC, anon, authenticated;
