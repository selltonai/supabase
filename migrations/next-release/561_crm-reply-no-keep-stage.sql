-- ============================================================
-- Migration: 561_crm-reply-no-keep-stage (stage: next-release/561; renumber at promotion if 561 is taken)
-- Date:      2026-12-17
-- Purpose:   Reply lane 4 (PLAN_REPLY_HANDLING_FIXES_2026_12_10.md decision 8 and section 4d C4). A "no" or an
--            unsubscribe by email from APPOINTMENT_SCHEDULED on now keeps the person's stage. The deal trigger only
--            reacts to a real stage change (350), so the reply_no row that the LOST branch of
--            project_contact_to_crm_deal (536) writes would never come, and with it the owner's "said no: decide" task.
--            crm_deal_reply_no_keep_stage writes that row without any stage change, then answers exactly as
--            crm_deal_reply_no_details (457) does, so Modal makes the same decide task.
--            The deal is chosen as 536 chooses it (the company's open deal: the person's own first, then the play's
--            pipeline, then the newest activity). A person neither on the deal nor in the deal's play gets the
--            "outside" row (no task), as 457. Otherwise one 'reply_no' row with needs_decision; nothing is closed,
--            no stage, owner or main person changes. A second call within 15 minutes writes no second row.
-- Projects:  selltonai-database/supabase (owner); selltonai-modal (crm_core/reply_no.after_reply_no_stage_kept calls it).
-- Contract:  Additive: one new function. No existing table, function or row changes. Safe to run twice.
-- Rollback:  rollback/561_crm-reply-no-keep-stage.rollback.sql
-- ============================================================
CREATE OR REPLACE FUNCTION public.crm_deal_reply_no_keep_stage(
  p_organization_id TEXT,
  p_contact_id UUID,
  p_reply_text TEXT,
  p_campaign_id UUID DEFAULT NULL
)
RETURNS JSONB
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = public, pg_temp
AS $$
DECLARE
  v_contact public.contacts;
  v_company_id UUID;
  v_play_pipeline_id UUID;
  v_deal public.deals;
  v_is_deal_person BOOLEAN;
  v_in_deal_play BOOLEAN;
  v_person_name TEXT;
BEGIN
  IF p_organization_id IS NULL OR p_contact_id IS NULL THEN
    RAISE EXCEPTION 'Workspace and person are required' USING ERRCODE = '22023';
  END IF;

  SELECT * INTO v_contact
  FROM public.contacts
  WHERE id = p_contact_id AND organization_id = p_organization_id;
  IF NOT FOUND THEN
    RETURN JSONB_BUILD_OBJECT('deal_id', NULL, 'outcome', 'none', 'needs_decision', FALSE);
  END IF;

  SELECT cc.company_id INTO v_company_id
  FROM public.company_contacts cc
  WHERE cc.contact_id = v_contact.id AND cc.organization_id = v_contact.organization_id
  ORDER BY cc.created_at DESC NULLS LAST, cc.id DESC
  LIMIT 1;
  IF v_company_id IS NULL THEN
    RETURN JSONB_BUILD_OBJECT('deal_id', NULL, 'outcome', 'none', 'needs_decision', FALSE);
  END IF;

  SELECT cp.pipeline_id INTO v_play_pipeline_id
  FROM public.crm_contact_play(v_contact.organization_id, v_contact.id, NULL) cp;

  -- 536's order: the company's open deal this person's change goes to.
  SELECT * INTO v_deal
  FROM public.deals d
  WHERE d.organization_id = v_contact.organization_id
    AND d.company_id = v_company_id
    AND d.closed_at IS NULL
  ORDER BY public.crm_deal_has_contact(d.id, v_contact.id) DESC,
           (d.pipeline_id = v_play_pipeline_id) DESC NULLS LAST,
           d.last_activity_at DESC NULLS LAST,
           d.stage_updated_at DESC NULLS LAST,
           d.id
  LIMIT 1;
  IF NOT FOUND THEN
    RETURN JSONB_BUILD_OBJECT('deal_id', NULL, 'outcome', 'none', 'needs_decision', FALSE);
  END IF;

  -- One row per no: a second delivery within 15 minutes only refreshes the words (below).
  IF NOT EXISTS (
    SELECT 1 FROM public.deal_activities a
    WHERE a.organization_id = v_contact.organization_id
      AND a.deal_id = v_deal.id
      AND a.contact_id = v_contact.id
      AND a.activity_type = 'reply_no'
      AND a.created_at >= NOW() - INTERVAL '15 minutes'
  ) THEN
    v_is_deal_person := public.crm_deal_has_contact(v_deal.id, v_contact.id);
    v_in_deal_play := v_deal.source_campaign_id IS NOT NULL AND (
      EXISTS (SELECT 1 FROM public.tasks t
              WHERE t.organization_id = v_contact.organization_id AND t.contact_id = v_contact.id
                AND t.campaign_id = v_deal.source_campaign_id)
      OR EXISTS (SELECT 1 FROM public.campaign_contacts j
                 WHERE j.organization_id = v_contact.organization_id AND j.contact_id = v_contact.id
                   AND j.campaign_id = v_deal.source_campaign_id)
    );
    v_person_name := COALESCE(
      NULLIF(BTRIM(v_contact.name), ''),
      NULLIF(BTRIM(CONCAT_WS(' ', v_contact.firstname, v_contact.lastname)), ''),
      'A person'
    );

    IF NOT (v_is_deal_person OR v_in_deal_play) THEN
      INSERT INTO public.deal_activities (
        deal_id, organization_id, activity_type, actor, actor_user_id, contact_id, title, metadata, bumps_last_activity
      ) VALUES (
        v_deal.id, v_deal.organization_id, 'reply_no', 'system', NULL, v_contact.id,
        LEFT(v_person_name || ' said no', 200),
        JSONB_BUILD_OBJECT('outside_deal', TRUE, 'contact_id', v_contact.id, 'deal_stage', v_deal.stage,
                           'contact_stage', v_contact.pipeline_stage, 'stage_kept', TRUE),
        FALSE
      );
    ELSE
      INSERT INTO public.deal_activities (
        deal_id, organization_id, activity_type, actor, actor_user_id, contact_id, title, metadata, bumps_last_activity
      ) VALUES (
        v_deal.id, v_deal.organization_id, 'reply_no', 'system', NULL, v_contact.id,
        LEFT(v_person_name || ' said no: decide', 200),
        JSONB_BUILD_OBJECT('needs_decision', TRUE, 'contact_id', v_contact.id, 'deal_stage', v_deal.stage,
                           'contact_stage', v_contact.pipeline_stage, 'deal_person', v_is_deal_person,
                           'stage_kept', TRUE),
        FALSE
      );
    END IF;
  END IF;

  -- 457 reads the newest reply_no row of this person, puts the words on it and answers.
  RETURN public.crm_deal_reply_no_details(p_organization_id, p_contact_id, p_reply_text, p_campaign_id);
END;
$$;

COMMENT ON FUNCTION public.crm_deal_reply_no_keep_stage(TEXT, UUID, TEXT, UUID) IS
  '561 (reply lane 4, decision 8): a no from Meeting booked on that kept the person''s stage. Writes the reply_no row of 536''s LOST branch (decide, or outside the deal) without any stage change, then answers as crm_deal_reply_no_details. One row per 15 minutes.';

REVOKE ALL ON FUNCTION public.crm_deal_reply_no_keep_stage(TEXT, UUID, TEXT, UUID) FROM PUBLIC, anon, authenticated;
GRANT EXECUTE ON FUNCTION public.crm_deal_reply_no_keep_stage(TEXT, UUID, TEXT, UUID) TO service_role;
