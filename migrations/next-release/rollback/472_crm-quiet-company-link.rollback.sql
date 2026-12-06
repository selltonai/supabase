-- Reverses 472: sync_crm_deal_from_company_contact goes back to its 350 body (every link projects). Roll back
-- LANE I's 482 first or its import links open deals again.
SET LOCAL lock_timeout = '10s';

-- sync_crm_deal_from_company_contact as in release_1.3.0/350_crm-deals-contact-projection.sql.
CREATE OR REPLACE FUNCTION public.sync_crm_deal_from_company_contact()
RETURNS TRIGGER
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = public, pg_temp
AS $$
DECLARE
  v_contact_stage TEXT;
BEGIN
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
