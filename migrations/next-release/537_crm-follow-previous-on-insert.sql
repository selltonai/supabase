-- ============================================================
-- Migration: 537_crm-follow-previous-on-insert
-- Date:      2026-12-06
-- Purpose:   CRM deal owner, cut 3 QA fix F2 (QA S3). keep_deal_follow_previous (533) forced previous_contact_id to NULL
--            on a row's first insert, so a deal's first rotation or a signal restart (Modal rotation.py writes the row
--            with its own previous) lost the earlier name, and "Followed now" could not say who went quiet or left.
--            On INSERT the writer's value is now kept; on UPDATE it is set as before (the old followed person when the
--            person changes, else kept). A cleared pin deletes the row, so the next row starts with what its writer gives.
-- Projects:  selltonai-database/supabase (owner); selltonai-modal (rotation writes previous); selltonai (Followed now).
-- Contract:  Same trigger and function name.
-- Depends:   533.
-- Rollback:  rollback/537_crm-follow-previous-on-insert.rollback.sql (533's body)
-- ============================================================

SET LOCAL lock_timeout = '10s';

CREATE OR REPLACE FUNCTION public.keep_deal_follow_previous()
RETURNS trigger
LANGUAGE plpgsql
SET search_path = public, pg_temp
AS $$
BEGIN
  IF TG_OP = 'INSERT' THEN
    RETURN NEW;   -- 537 (QA S3): the writer's previous_contact_id is kept on a new row
  ELSIF NEW.followed_contact_id IS DISTINCT FROM OLD.followed_contact_id THEN
    NEW.previous_contact_id := OLD.followed_contact_id;
  ELSE
    NEW.previous_contact_id := OLD.previous_contact_id;
  END IF;
  RETURN NEW;
END;
$$;
REVOKE ALL ON FUNCTION public.keep_deal_follow_previous() FROM PUBLIC, anon, authenticated;
