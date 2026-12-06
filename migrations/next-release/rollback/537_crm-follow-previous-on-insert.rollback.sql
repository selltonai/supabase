-- ============================================================
-- Rollback: 537_crm-follow-previous-on-insert
-- Puts back 533's keep_deal_follow_previous (a new row starts with previous_contact_id NULL).
-- ============================================================

SET LOCAL lock_timeout = '10s';

CREATE OR REPLACE FUNCTION public.keep_deal_follow_previous()
RETURNS trigger
LANGUAGE plpgsql
SET search_path = public, pg_temp
AS $$
BEGIN
  IF TG_OP = 'INSERT' THEN
    NEW.previous_contact_id := NULL;
  ELSIF NEW.followed_contact_id IS DISTINCT FROM OLD.followed_contact_id THEN
    NEW.previous_contact_id := OLD.followed_contact_id;
  ELSE
    NEW.previous_contact_id := OLD.previous_contact_id;
  END IF;
  RETURN NEW;
END;
$$;
REVOKE ALL ON FUNCTION public.keep_deal_follow_previous() FROM PUBLIC, anon, authenticated;
