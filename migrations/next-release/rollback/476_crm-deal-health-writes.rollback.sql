-- Reverses 476: 349's body of bump_crm_deal_last_activity (last_activity_at only). The health values 476 wrote and
-- backfilled stay in 460's columns (nothing writes them again until 476 is re-applied; 468 keeps reading them).
SET LOCAL lock_timeout = '10s';

CREATE OR REPLACE FUNCTION public.bump_crm_deal_last_activity()
RETURNS TRIGGER
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = public, pg_temp
AS $$
BEGIN
  IF NEW.bumps_last_activity THEN
    UPDATE public.deals
    SET last_activity_at = GREATEST(last_activity_at, NEW.created_at)
    WHERE id = NEW.deal_id
      AND organization_id = NEW.organization_id;
  END IF;

  RETURN NEW;
END;
$$;

COMMENT ON FUNCTION public.bump_crm_deal_last_activity() IS NULL;
REVOKE ALL ON FUNCTION public.bump_crm_deal_last_activity() FROM PUBLIC, anon, authenticated;
