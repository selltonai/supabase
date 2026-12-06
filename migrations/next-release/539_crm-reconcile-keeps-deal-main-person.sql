-- ============================================================
-- Migration: 539_crm-reconcile-keeps-deal-main-person
-- Date:      2026-12-06
-- Purpose:   CRM deal owner, cut 3 QA (section "S5 after #182"): the last step of reconcile_crm_deals (350's body) set
--            each open deal's main person to the company's contact furthest along by stage. It moved Q23's main person
--            from Clara to Tom while nurture follows Clara, undoing 536 (#181) and 538 (#182). Now (plan F2) a deal keeps
--            its main person while they are live on the deal, and a replacement comes only from its own live
--            deal_people (the followed person first, then the role order). The step is marked "539"; the rest is 350's.
-- Projects:  selltonai-database/supabase (owner); reconcile_crm_deals_for_rollout (360) calls it before the CRM switch.
-- Contract:  Same signature, grants and return shape.
-- Depends:   350, 459 (deal_people), 533 (left_at, deal_follow_state), 536, 538.
-- Rollback:  rollback/539_crm-reconcile-keeps-deal-main-person.rollback.sql (350's body)
-- ============================================================

SET LOCAL lock_timeout = '10s';

CREATE OR REPLACE FUNCTION public.reconcile_crm_deals(p_organization_id TEXT DEFAULT NULL)
RETURNS JSONB
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = public, pg_temp
AS $$
DECLARE
  v_contact RECORD;
  v_projected INTEGER := 0;
  v_skipped INTEGER := 0;
  v_failed INTEGER := 0;
  v_previous_notification_setting TEXT := current_setting('app.crm_suppress_notifications', TRUE);
  v_floored INTEGER := 0;
BEGIN
  -- Reconciliation/backfill must never fan out historical deal notifications.
  PERFORM set_config('app.crm_suppress_notifications', 'true', TRUE);

  FOR v_contact IN
    SELECT c.id, c.organization_id, c.pipeline_stage
    FROM public.contacts c
    WHERE (p_organization_id IS NULL OR c.organization_id = p_organization_id)
      AND public.map_contact_stage_to_deal_stage(c.pipeline_stage) IN (
        'LEAD',
        'MEETING_REQUESTED',
        'MEETING_BOOKED',
        'PRESENTATION',
        'NEGOTIATION',
        'AGREEMENT'
      )
    ORDER BY c.organization_id, c.stage_updated_at NULLS FIRST, c.created_at, c.id
  LOOP
    BEGIN
      IF public.project_contact_to_crm_deal(v_contact.id) IS NULL THEN
        v_skipped := v_skipped + 1;
      ELSE
        v_projected := v_projected + 1;
      END IF;
    EXCEPTION WHEN OTHERS THEN
      v_failed := v_failed + 1;

      BEGIN
        INSERT INTO public.crm_deal_projection_failures (
          organization_id,
          contact_id,
          contact_stage,
          error_code,
          error_message
        ) VALUES (
          v_contact.organization_id,
          v_contact.id,
          v_contact.pipeline_stage,
          SQLSTATE,
          SQLERRM
        );
      EXCEPTION WHEN OTHERS THEN
        RAISE WARNING 'CRM deal reconciliation failure logging failed for contact %: %', v_contact.id, SQLERRM;
      END;
    END;
  END LOOP;

  -- Backfilled rows get a one-day runway before the 14-day nurture threshold.
  -- Recent real activity remains authoritative because GREATEST never rewinds it.
  UPDATE public.deals d
  SET last_activity_at = GREATEST(d.last_activity_at, NOW() - INTERVAL '13 days')
  WHERE (p_organization_id IS NULL OR d.organization_id = p_organization_id)
    AND d.closed_at IS NULL
    AND d.creation_source = 'automatic';
  GET DIAGNOSTICS v_floored = ROW_COUNT;

  -- 539 (plan F2, supabase #181 and #182): the main person is the one rotation chose from the deal's own people, not
  -- the company's contact furthest along. A deal keeps its main person while they are live on the deal: in its
  -- deal_people, no left_at, no final no (the stage maps to LOST), not on Do Not Contact (the test 538's readiness uses).
  -- Only a deal whose main person is not live gets a replacement, and only from its own live deal_people: the person
  -- deal_follow_state follows first, then the role order decision_maker, champion, influencer, user, other, blocker, then
  -- the most advanced stage and the newest activity. A contact who is not in deal_people is never chosen; a deal with no
  -- live person keeps its main person.
  WITH live_people AS (
    SELECT dp.deal_id, dp.contact_id, dp.role, c.pipeline_stage, c.stage_updated_at, c.last_incoming_email_at
    FROM public.deals d
    JOIN public.deal_people dp
      ON dp.deal_id = d.id
    JOIN public.contacts c
      ON c.id = dp.contact_id
     AND c.organization_id = d.organization_id
    WHERE (p_organization_id IS NULL OR d.organization_id = p_organization_id)
      AND d.closed_at IS NULL
      AND dp.left_at IS NULL
      AND public.map_contact_stage_to_deal_stage(c.pipeline_stage) IS DISTINCT FROM 'LOST'
      AND NOT COALESCE(c.do_not_contact, FALSE)
  ),
  needs_new AS (
    SELECT d.id AS deal_id
    FROM public.deals d
    WHERE (p_organization_id IS NULL OR d.organization_id = p_organization_id)
      AND d.closed_at IS NULL
      AND NOT EXISTS (
        SELECT 1 FROM live_people l WHERE l.deal_id = d.id AND l.contact_id = d.primary_contact_id
      )
  ),
  picked AS (
    SELECT DISTINCT ON (l.deal_id) l.deal_id, l.contact_id
    FROM live_people l
    JOIN needs_new n
      ON n.deal_id = l.deal_id
    LEFT JOIN public.deal_follow_state fs
      ON fs.deal_id = l.deal_id
    ORDER BY l.deal_id,
      (l.contact_id = fs.followed_contact_id) DESC NULLS LAST,
      ARRAY_POSITION(ARRAY['decision_maker', 'champion', 'influencer', 'user', 'other', 'blocker'], l.role),
      public.crm_deal_stage_level(public.map_contact_stage_to_deal_stage(l.pipeline_stage)) DESC NULLS LAST,
      GREATEST(l.stage_updated_at, l.last_incoming_email_at) DESC NULLS LAST,
      l.contact_id
  )
  UPDATE public.deals d
  SET primary_contact_id = picked.contact_id
  FROM picked
  WHERE picked.deal_id = d.id
    AND d.primary_contact_id IS DISTINCT FROM picked.contact_id;

  PERFORM set_config(
    'app.crm_suppress_notifications',
    COALESCE(v_previous_notification_setting, 'false'),
    TRUE
  );

  RETURN JSONB_BUILD_OBJECT(
    'projected', v_projected,
    'skipped', v_skipped,
    'failed', v_failed,
    'activity_clock_floored', v_floored
  );
END;
$$;

REVOKE ALL ON FUNCTION public.reconcile_crm_deals(TEXT) FROM PUBLIC, anon, authenticated;
GRANT EXECUTE ON FUNCTION public.reconcile_crm_deals(TEXT) TO service_role;
