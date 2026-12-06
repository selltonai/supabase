-- ============================================================
-- Migration: 535_crm-deal-note-by-person
-- Date:      2026-12-06
-- Purpose:   CRM deal owner, cut 3, lane DB-3, item 4 (CONTRACT_CRM_OWNER_CUT3_2026_12_06.md section 2; plan E5).
--            add_crm_deal_note gets p_contact_id UUID DEFAULT NULL. Before (415), every deal note was copied onto the deal's
--            main person as a contact note, so a note about a colleague landed on the wrong person (and needed a main
--            person at all). Now:
--              - no contact: the note stays on the deal only (the deal_activities row, contact_id NULL); nothing is copied
--                onto the main person, and a deal with no main person takes a note too;
--              - a contact: the person must be on the deal (a deal_people row, or the main person); the note is copied
--                onto that person (contact_notes, note_type deal) and the activity carries contact_id.
--            The activity row keeps metadata.content (Modal crm_connect store.py push_notes reads it) and bumps nothing
--            (415's F7).
-- Projects:  selltonai-database/supabase (owner); selltonai (W-3: a note can name one person; POST /api/deals/[id]/
--            activities passes p_contact_id); selltonai-modal (M-3 reads the deal notes with their person).
-- Contract:  The 4-argument signature is dropped; a call with named arguments and no p_contact_id resolves to the new one.
-- Depends:   367, 415, 459 (deal_people).
-- Rollback:  rollback/535_crm-deal-note-by-person.rollback.sql (415's body and 367's grants and comment)
-- ============================================================

SET LOCAL lock_timeout = '10s';

DROP FUNCTION IF EXISTS public.add_crm_deal_note(UUID, TEXT, TEXT, TEXT);

CREATE OR REPLACE FUNCTION public.add_crm_deal_note(
  p_deal_id UUID,
  p_organization_id TEXT,
  p_actor_user_id TEXT,
  p_content TEXT,
  p_contact_id UUID DEFAULT NULL
)
RETURNS public.deal_activities
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = public, pg_temp
AS $$
DECLARE
  v_primary_contact_id UUID;
  v_contact_note_id UUID;
  v_activity public.deal_activities;
BEGIN
  IF NULLIF(BTRIM(p_content), '') IS NULL OR LENGTH(BTRIM(p_content)) > 5000 THEN
    RAISE EXCEPTION 'Deal note must contain between 1 and 5000 characters'
      USING ERRCODE = '22023';
  END IF;

  SELECT d.primary_contact_id
  INTO v_primary_contact_id
  FROM public.deals d
  WHERE d.id = p_deal_id
    AND d.organization_id = p_organization_id
  FOR UPDATE;

  IF NOT FOUND THEN
    RAISE EXCEPTION 'Deal not found' USING ERRCODE = 'P0002';
  END IF;

  IF p_actor_user_id IS NOT NULL AND NOT EXISTS (
    SELECT 1
    FROM public.user_organizations uo
    WHERE uo.organization_id = p_organization_id
      AND uo.user_id = p_actor_user_id
  ) THEN
    RAISE EXCEPTION 'Deal actor is not an organization member'
      USING ERRCODE = '23514';
  END IF;

  -- E5: the named person must be on the deal (a person who left may still be written about)
  IF p_contact_id IS NOT NULL AND NOT (
       p_contact_id = v_primary_contact_id
       OR EXISTS (SELECT 1 FROM public.deal_people dp WHERE dp.deal_id = p_deal_id AND dp.contact_id = p_contact_id)) THEN
    RAISE EXCEPTION 'The note''s person is not on the deal'
      USING ERRCODE = '22023', DETAIL = 'contact_not_on_deal';
  END IF;

  -- E5: copied onto the named person only; with no person nothing is copied onto the main person
  IF p_contact_id IS NOT NULL THEN
    INSERT INTO public.contact_notes (
      contact_id, organization_id, user_id, content, note_type, is_pinned
    ) VALUES (
      p_contact_id, p_organization_id, p_actor_user_id,
      BTRIM(p_content), 'deal', FALSE
    )
    RETURNING id INTO v_contact_note_id;
  END IF;

  INSERT INTO public.deal_activities (
    deal_id, organization_id, activity_type, actor, actor_user_id, contact_id,
    title, metadata, bumps_last_activity
  ) VALUES (
    p_deal_id, p_organization_id, 'note', 'user', p_actor_user_id,
    p_contact_id, 'Note added',
    JSONB_STRIP_NULLS(JSONB_BUILD_OBJECT('content', BTRIM(p_content), 'contact_note_id', v_contact_note_id,
                                         'contact_id', p_contact_id)),
    FALSE
  )
  RETURNING * INTO v_activity;

  RETURN v_activity;
END;
$$;

REVOKE ALL ON FUNCTION public.add_crm_deal_note(UUID, TEXT, TEXT, TEXT, UUID)
  FROM PUBLIC, anon, authenticated;
GRANT EXECUTE ON FUNCTION public.add_crm_deal_note(UUID, TEXT, TEXT, TEXT, UUID)
  TO service_role;
COMMENT ON FUNCTION public.add_crm_deal_note(UUID, TEXT, TEXT, TEXT, UUID) IS
  '535 (E5): a deal note on the deal''s timeline; copied onto p_contact_id (a person on the deal) only when given, never onto the main person by default.';
