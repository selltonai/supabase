-- ============================================================
-- Migration: 536_crm-reply-no-keeps-deal-people-and-auto-owner
-- Date:      2026-12-06
-- Purpose:   CRM deal owner, cut 3 QA fixes in project_contact_to_crm_deal (526's body; every change marked "536").
--            F1 (plan F2; QA Q21, S1): a final no from a deal's person no longer takes a replacement main person from the
--               company's other contacts. The next main person comes only from deal_people of that deal (no left_at, no
--               final no, not Do Not Contact), in role order decision_maker, champion, influencer, user, other, blocker.
--               The deal closes as Lost only when no such person is left. Before: a contact not on the deal became the
--               main person and joined it, and a deal whose people had no contact stage closed at once.
--            F3 (cut 1 rule, QA S6): an automatic deal never lands without an owner. After the older chain (the person's
--               assignee, the company's owner, the one play of the company), the owner is the person's play owner
--               (campaigns.user_id), else the member who made the change (app.crm_actor_user_id), else the workspace's
--               first admin: crm_auto_deal_owner. Only members, as before.
--            Everything else in the function is 526's.
-- Projects:  selltonai-database/supabase (owner); selltonai-modal (rotation, F2, relies on the deal staying open);
--            selltonai (the board shows the owner).
-- Contract:  Same signature. One new helper, service role only.
-- Depends:   459 (deal_people), 462 (crm_contact_play), 526 (project_contact_to_crm_deal), 533 (deal_people.left_at).
-- Rollback:  rollback/536_crm-reply-no-keeps-deal-people-and-auto-owner.rollback.sql (526's body)
-- ============================================================

SET LOCAL lock_timeout = '10s';

-- F3: the owner of an automatic deal when the older chain gives none. In order: the owner of the person's play
-- (crm_contact_play, campaigns.user_id), the member who made the change, the workspace's first admin or owner (by the
-- membership row's created_at when the table has one, else by user id). Members only; NULL only for a workspace with
-- no admin.
CREATE OR REPLACE FUNCTION public.crm_auto_deal_owner(p_organization_id text, p_contact_id uuid, p_actor_user_id text)
RETURNS text
LANGUAGE sql
STABLE
SECURITY DEFINER
SET search_path = public, pg_temp
AS $$
  SELECT COALESCE(
    (SELECT public.crm_member_or_null(p_organization_id, cp.user_id)
       FROM public.crm_contact_play(p_organization_id, p_contact_id, NULL) pl
       JOIN public.campaigns cp ON cp.id = pl.campaign_id AND cp.organization_id = p_organization_id
      LIMIT 1),
    public.crm_member_or_null(p_organization_id, p_actor_user_id),
    (SELECT uo.user_id FROM public.user_organizations uo
      WHERE uo.organization_id = p_organization_id
        AND lower(btrim(uo.role)) IN ('org:admin', 'org:owner', 'admin', 'owner')
      ORDER BY (to_jsonb(uo)->>'created_at') NULLS LAST, uo.user_id
      LIMIT 1))
$$;
REVOKE ALL ON FUNCTION public.crm_auto_deal_owner(text, uuid, text) FROM PUBLIC, anon, authenticated;
GRANT EXECUTE ON FUNCTION public.crm_auto_deal_owner(text, uuid, text) TO service_role;
COMMENT ON FUNCTION public.crm_auto_deal_owner(text, uuid, text) IS
  '536 (cut 1 rule, QA S6): owner of an automatic deal: the person''s play owner, else the actor, else the first admin.';

CREATE OR REPLACE FUNCTION public.project_contact_to_crm_deal(p_contact_id UUID)
RETURNS UUID
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = public, pg_temp
AS $$
DECLARE
  v_contact public.contacts;
  v_company_id UUID;
  v_company_name TEXT;
  v_company_owner_id TEXT;
  v_deal_stage TEXT;
  v_deal public.deals;
  v_source_campaign_id UUID;
  v_campaign_owner_id TEXT;
  v_default_amount NUMERIC(14, 2);
  v_default_currency TEXT := 'USD';
  v_deal_found BOOLEAN := FALSE;
  v_other_active_contact_exists BOOLEAN;
  v_replacement_contact_id UUID;
  -- 457
  v_is_deal_person BOOLEAN;
  v_in_deal_play BOOLEAN;
  v_person_name TEXT;
  v_reason_id UUID;
  v_reason_code TEXT;
  -- 462
  v_play_pipeline_id UUID;
  v_target_pipeline_id UUID;
  v_open_deals INTEGER := 0;
  v_source_pipeline_id UUID;
  -- 474 (D33): a deal linked to Pipedrive or HubSpot is never changed by this automation.
  v_synced BOOLEAN;
  v_new_owner TEXT;
  -- 536 (cut 1 rule, QA S6): who made the change, read before this function sets its own actor
  v_change_actor TEXT := NULLIF(current_setting('app.crm_actor_user_id', TRUE), '');
  v_fallback_owner TEXT;
BEGIN
  SELECT *
  INTO v_contact
  FROM public.contacts
  WHERE id = p_contact_id;

  IF NOT FOUND OR v_contact.pipeline_stage IS NULL THEN
    RETURN NULL;
  END IF;

  v_deal_stage := public.map_contact_stage_to_deal_stage(v_contact.pipeline_stage);

  -- CLOSED_WON deliberately maps to NULL: won is a manual-only deal decision.
  IF v_deal_stage IS NULL THEN
    RETURN NULL;
  END IF;

  SELECT cc.company_id, c.name, c.assigned_to_user_id
  INTO v_company_id, v_company_name, v_company_owner_id
  FROM public.company_contacts cc
  JOIN public.companies c
    ON c.id = cc.company_id
   AND c.organization_id = cc.organization_id
  WHERE cc.contact_id = v_contact.id
    AND cc.organization_id = v_contact.organization_id
  ORDER BY cc.created_at DESC NULLS LAST, cc.id DESC
  LIMIT 1;

  IF v_company_id IS NULL THEN
    RETURN NULL;
  END IF;

  -- Attribution is only accepted when there is exactly one campaign candidate.
  -- This avoids silently calling an arbitrary latest campaign the source.
  SELECT MAX(candidate.campaign_id::TEXT)::UUID, MAX(candidate.user_id)
  INTO v_source_campaign_id, v_campaign_owner_id
  FROM (
    SELECT DISTINCT cp.id AS campaign_id, cp.user_id
    FROM public.campaign_companies cc
    JOIN public.campaigns cp
      ON cp.id = cc.campaign_id
     AND cp.organization_id = cc.organization_id
    WHERE cc.company_id = v_company_id
      AND cc.organization_id = v_contact.organization_id
  ) candidate
  HAVING COUNT(*) = 1;

  SELECT os.default_deal_amount, COALESCE(os.default_deal_currency, 'USD')
  INTO v_default_amount, v_default_currency
  FROM public.organization_settings os
  WHERE os.organization_id = v_contact.organization_id;

  -- Assignment columns are soft references in several legacy producers. Only
  -- organization members may become deal owners.
  IF v_contact.assigned_to_user_id IS NOT NULL AND NOT EXISTS (
    SELECT 1
    FROM public.user_organizations uo
    WHERE uo.organization_id = v_contact.organization_id
      AND uo.user_id = v_contact.assigned_to_user_id
  ) THEN
    v_contact.assigned_to_user_id := NULL;
  END IF;

  IF v_company_owner_id IS NOT NULL AND NOT EXISTS (
    SELECT 1
    FROM public.user_organizations uo
    WHERE uo.organization_id = v_contact.organization_id
      AND uo.user_id = v_company_owner_id
  ) THEN
    v_company_owner_id := NULL;
  END IF;

  IF v_campaign_owner_id IS NOT NULL AND NOT EXISTS (
    SELECT 1
    FROM public.user_organizations uo
    WHERE uo.organization_id = v_contact.organization_id
      AND uo.user_id = v_campaign_owner_id
  ) THEN
    v_campaign_owner_id := NULL;
  END IF;

  -- 462: the person's play and its pipeline (plan 4.3 step 2).
  SELECT cp.pipeline_id INTO v_play_pipeline_id
  FROM public.crm_contact_play(v_contact.organization_id, v_contact.id, NULL) cp;

  -- 536 (cut 1 rule: a deal never lands without an owner; QA S6): when the older chain (the person's assignee, the
  -- company's owner, the one play of the company) gives no member, the owner is the person's play owner, else the member
  -- who made the change, else the workspace's first admin (crm_auto_deal_owner).
  v_fallback_owner := public.crm_auto_deal_owner(v_contact.organization_id, v_contact.id, v_change_actor);

  SELECT COUNT(*) INTO v_open_deals
  FROM public.deals d
  WHERE d.organization_id = v_contact.organization_id
    AND d.company_id = v_company_id
    AND d.closed_at IS NULL;

  -- 462: the company's open deal this person's change goes to, in plan 4.3 order.
  SELECT *
  INTO v_deal
  FROM public.deals d
  WHERE d.organization_id = v_contact.organization_id
    AND d.company_id = v_company_id
    AND d.closed_at IS NULL
  ORDER BY public.crm_deal_has_contact(d.id, v_contact.id) DESC,
           (d.pipeline_id = v_play_pipeline_id) DESC NULLS LAST,
           d.last_activity_at DESC NULLS LAST,
           d.stage_updated_at DESC NULLS LAST,
           d.id
  LIMIT 1
  FOR UPDATE;

  v_deal_found := FOUND;

  IF v_deal_stage = 'LOST' THEN
    IF NOT v_deal_found THEN
      RETURN NULL;
    END IF;

    -- 457 (C1): only a no from the deal's own people or the deal's own play acts on the deal.
    v_is_deal_person := public.crm_deal_has_contact(v_deal.id, v_contact.id);
    v_in_deal_play := v_deal.source_campaign_id IS NOT NULL AND (
      EXISTS (
        SELECT 1 FROM public.tasks t
        WHERE t.organization_id = v_contact.organization_id
          AND t.contact_id = v_contact.id
          AND t.campaign_id = v_deal.source_campaign_id
      )
      OR EXISTS (
        SELECT 1 FROM public.campaign_contacts j
        WHERE j.organization_id = v_contact.organization_id
          AND j.contact_id = v_contact.id
          AND j.campaign_id = v_deal.source_campaign_id
      )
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
                           'contact_stage', v_contact.pipeline_stage),
        FALSE
      );
      RETURN v_deal.id;
    END IF;

    -- 536 (plan F2, QA Q21 and S1): after a no, the deal's next main person comes only from the deal's own people:
    -- deal_people of this deal, without left_at, who have not said a final no (their stage maps to LOST) and are not on
    -- Do Not Contact, in role order decision_maker, champion, influencer, user, other, blocker. A company contact who is
    -- not on the deal is never taken (before: any live contact of the company, who then joined the deal). The deal
    -- closes as Lost below only when no such person is left (before: a deal whose people were added by hand, with no
    -- contact stage, closed at once). Within one role: the most advanced stage, then the newest activity (462's order).
    SELECT other_contact.id
    INTO v_replacement_contact_id
    FROM public.deal_people dp
    JOIN public.contacts other_contact
      ON other_contact.id = dp.contact_id
     AND other_contact.organization_id = dp.organization_id
    WHERE dp.deal_id = v_deal.id
      AND dp.organization_id = v_contact.organization_id
      AND dp.left_at IS NULL
      AND other_contact.id <> v_contact.id
      AND public.map_contact_stage_to_deal_stage(other_contact.pipeline_stage) IS DISTINCT FROM 'LOST'
      AND NOT COALESCE(other_contact.do_not_contact, FALSE)
    ORDER BY array_position(ARRAY['decision_maker', 'champion', 'influencer', 'user', 'other', 'blocker'], dp.role),
      public.crm_deal_stage_level(public.map_contact_stage_to_deal_stage(other_contact.pipeline_stage)) DESC NULLS LAST,
      GREATEST(other_contact.stage_updated_at, other_contact.last_incoming_email_at) DESC NULLS LAST,
      other_contact.id
    LIMIT 1;

    v_other_active_contact_exists := v_replacement_contact_id IS NOT NULL;

    v_synced := public.crm_deal_is_synced(v_deal.organization_id, v_deal.id);

    IF v_other_active_contact_exists AND v_deal.primary_contact_id = v_contact.id AND v_synced THEN
      -- 474 (D33): the main person stays; the owner is told once.
      PERFORM public.crm_sync_guard_record(v_deal, 'main_contact', v_contact.id, public.crm_sync_guard_title(
        'main_contact', (SELECT COALESCE(NULLIF(BTRIM(c.name), ''),
                                         NULLIF(BTRIM(CONCAT_WS(' ', c.firstname, c.lastname)), ''))
                         FROM public.contacts c WHERE c.id = v_replacement_contact_id)));
    ELSIF v_other_active_contact_exists AND v_deal.primary_contact_id = v_contact.id THEN
      PERFORM set_config('app.crm_actor', 'system', TRUE);
      PERFORM set_config('app.crm_actor_user_id', '', TRUE);
      PERFORM set_config('app.crm_contact_id', v_contact.id::TEXT, TRUE);

      UPDATE public.deals
      SET primary_contact_id = v_replacement_contact_id
      WHERE id = v_deal.id
      RETURNING * INTO v_deal;
    END IF;

    -- 457 (C2): from Meeting booked on, automation never closes; the owner decides.
    IF public.crm_deal_stage_level(v_deal.stage) >= public.crm_deal_stage_level('MEETING_BOOKED') THEN
      INSERT INTO public.deal_activities (
        deal_id, organization_id, activity_type, actor, actor_user_id, contact_id, title, metadata, bumps_last_activity
      ) VALUES (
        v_deal.id, v_deal.organization_id, 'reply_no', 'system', NULL, v_contact.id,
        LEFT(v_person_name || ' said no: decide', 200),
        JSONB_BUILD_OBJECT('needs_decision', TRUE, 'contact_id', v_contact.id, 'deal_stage', v_deal.stage,
                           'contact_stage', v_contact.pipeline_stage, 'deal_person', v_is_deal_person),
        FALSE
      );
      RETURN v_deal.id;
    END IF;

    IF v_other_active_contact_exists THEN
      INSERT INTO public.deal_activities (
        deal_id, organization_id, activity_type, actor, actor_user_id, contact_id, title, metadata, bumps_last_activity
      ) VALUES (
        v_deal.id, v_deal.organization_id, 'reply_no', 'system', NULL, v_contact.id,
        LEFT(v_person_name || ' said no', 200),
        JSONB_BUILD_OBJECT('other_person_active', TRUE, 'contact_id', v_contact.id, 'deal_stage', v_deal.stage,
                           'contact_stage', v_contact.pipeline_stage),
        FALSE
      );
      RETURN v_deal.id;
    END IF;

    -- An unsubscribe (the person's stage CLOSED_LOST) closes with its own system code; any other no with
    -- reply_not_interested.
    v_reason_code := CASE
      WHEN UPPER(COALESCE(v_contact.pipeline_stage, '')) = 'CLOSED_LOST' THEN 'reply_unsubscribe'
      ELSE 'reply_not_interested'
    END;

    -- 474 (D33): a linked deal is not closed by a reply; the owner is told once and closes it in the CRM.
    IF v_synced THEN
      -- The no stays on the timeline as kept open (457's details answer kept_open).
      INSERT INTO public.deal_activities (
        deal_id, organization_id, activity_type, actor, actor_user_id, contact_id, title, metadata, bumps_last_activity
      ) VALUES (
        v_deal.id, v_deal.organization_id, 'reply_no', 'system', NULL, v_contact.id,
        LEFT(v_person_name || ' said no', 200),
        JSONB_BUILD_OBJECT('crm_synced', TRUE, 'contact_id', v_contact.id, 'deal_stage', v_deal.stage,
                           'contact_stage', v_contact.pipeline_stage),
        FALSE
      );
      PERFORM public.crm_sync_guard_record(v_deal, 'reply_close', v_contact.id,
        public.crm_sync_guard_title('reply_close', v_person_name));
      RETURN v_deal.id;
    END IF;

    PERFORM public.ensure_crm_close_reasons(v_deal.organization_id);
    SELECT r.id INTO v_reason_id
    FROM public.close_reasons r
    WHERE r.organization_id = v_deal.organization_id
      AND r.outcome = 'lost'
      AND r.code = v_reason_code;

    PERFORM set_config('app.crm_actor', 'system', TRUE);
    PERFORM set_config('app.crm_actor_user_id', '', TRUE);
    PERFORM set_config('app.crm_contact_id', v_contact.id::TEXT, TRUE);

    UPDATE public.deals
    SET stage = 'LOST',
        stage_contact_id = v_contact.id,
        closed_by = 'reply',
        close_reason_code = v_reason_code,
        close_reason_id = v_reason_id,
        close_contact_id = v_contact.id
    WHERE id = v_deal.id
    RETURNING * INTO v_deal;

    UPDATE public.deal_activities activity
    SET metadata = activity.metadata || JSONB_BUILD_OBJECT(
      'close_reason_code', v_reason_code, 'closed_by', 'reply', 'contact_id', v_contact.id
    )
    WHERE activity.id = (
      SELECT candidate.id
      FROM public.deal_activities candidate
      WHERE candidate.deal_id = v_deal.id
        AND candidate.activity_type = 'stage_change'
        AND candidate.metadata->>'to' = 'LOST'
      ORDER BY candidate.created_at DESC, candidate.id DESC
      LIMIT 1
    );

    RETURN v_deal.id;
  END IF;

  -- 462: a positive stage of a person in a play goes to the deal of the play's pipeline (plan 4.4). When the deal
  -- found is not the person's own and sits in another pipeline, the deal of the play's pipeline is used, or made.
  -- A play pipeline that is not active gives the default pipeline (core plan 4.8: no new deal enters it).
  IF v_play_pipeline_id IS NOT NULL
     AND NOT (v_deal_found AND public.crm_deal_has_contact(v_deal.id, v_contact.id)) THEN
    SELECT CASE WHEN p.state = 'active' THEN p.id END INTO v_target_pipeline_id
    FROM public.pipelines p
    WHERE p.id = v_play_pipeline_id AND p.organization_id = v_contact.organization_id;
    v_target_pipeline_id := COALESCE(
      v_target_pipeline_id, public.ensure_crm_default_pipeline(v_contact.organization_id)
    );

    IF NOT v_deal_found OR v_deal.pipeline_id IS DISTINCT FROM v_target_pipeline_id THEN
      SELECT *
      INTO v_deal
      FROM public.deals d
      WHERE d.organization_id = v_contact.organization_id
        AND d.company_id = v_company_id
        AND d.pipeline_id = v_target_pipeline_id
        AND d.closed_at IS NULL
      FOR UPDATE;
      v_deal_found := FOUND;
    END IF;
  END IF;

  IF NOT v_deal_found THEN
    v_target_pipeline_id := COALESCE(
      v_target_pipeline_id, public.ensure_crm_default_pipeline(v_contact.organization_id)
    );

    -- 350's one-play attribution, kept only when that play sends its deals to this pipeline.
    IF v_source_campaign_id IS NOT NULL THEN
      SELECT COALESCE(cp.deal_pipeline_id, public.ensure_crm_default_pipeline(v_contact.organization_id))
      INTO v_source_pipeline_id
      FROM public.campaigns cp
      WHERE cp.id = v_source_campaign_id;
      IF v_source_pipeline_id IS DISTINCT FROM v_target_pipeline_id THEN
        v_source_campaign_id := NULL;
        v_campaign_owner_id := NULL;
      END IF;
    END IF;

    PERFORM set_config('app.crm_actor', 'system', TRUE);
    PERFORM set_config('app.crm_actor_user_id', '', TRUE);
    PERFORM set_config('app.crm_contact_id', v_contact.id::TEXT, TRUE);

    INSERT INTO public.deals (
      organization_id,
      company_id,
      primary_contact_id,
      stage_contact_id,
      source_campaign_id,
      owner_user_id,
      name,
      stage,
      amount,
      currency,
      creation_source,
      last_activity_at,
      pipeline_id
    ) VALUES (
      v_contact.organization_id,
      v_company_id,
      v_contact.id,
      v_contact.id,
      v_source_campaign_id,
      COALESCE(v_contact.assigned_to_user_id, v_company_owner_id, v_campaign_owner_id, v_fallback_owner),   -- 536
      v_company_name,
      v_deal_stage,
      v_default_amount,
      COALESCE(v_default_currency, 'USD'),
      'automatic',
      COALESCE(GREATEST(v_contact.stage_updated_at, v_contact.last_incoming_email_at), NOW()),
      v_target_pipeline_id
    )
    ON CONFLICT (organization_id, company_id, pipeline_id) WHERE closed_at IS NULL
    DO NOTHING
    RETURNING * INTO v_deal;

    IF v_deal.id IS NULL THEN
      SELECT *
      INTO v_deal
      FROM public.deals d
      WHERE d.organization_id = v_contact.organization_id
        AND d.company_id = v_company_id
        AND d.pipeline_id = v_target_pipeline_id
        AND d.closed_at IS NULL
      FOR UPDATE;
    END IF;
  END IF;

  IF v_deal.id IS NULL THEN
    RAISE EXCEPTION 'Unable to create or lock an open deal for company %', v_company_id;
  END IF;

  -- 474 (D33): a linked deal keeps its stage and owner; the owner is told once per change.
  IF public.crm_deal_is_synced(v_deal.organization_id, v_deal.id) THEN
    IF public.crm_deal_stage_level(v_deal_stage) > public.crm_deal_stage_level(v_deal.stage) THEN
      PERFORM public.crm_sync_guard_record(v_deal, 'stage', v_contact.id,
        public.crm_sync_guard_title('stage', COALESCE(
          (SELECT s.name FROM public.pipeline_stages s
           WHERE s.id = public.crm_pipeline_stage_for_meaning(v_deal.pipeline_id, public.crm_stage_meaning(v_deal_stage))),
          INITCAP(REPLACE(LOWER(v_deal_stage), '_', ' ')))));
    END IF;
    v_new_owner := COALESCE(v_contact.assigned_to_user_id, v_company_owner_id, v_campaign_owner_id, v_fallback_owner);   -- 536
    IF v_deal.owner_user_id IS NULL AND v_new_owner IS NOT NULL THEN
      PERFORM public.crm_sync_guard_record(v_deal, 'owner', v_contact.id, public.crm_sync_guard_title('owner',
        public.crm_member_display_name(v_deal.organization_id, v_new_owner)));   -- 526
    END IF;
  ELSIF public.crm_deal_stage_level(v_deal_stage) > public.crm_deal_stage_level(v_deal.stage) THEN
    PERFORM set_config('app.crm_actor', 'system', TRUE);
    PERFORM set_config('app.crm_actor_user_id', '', TRUE);
    PERFORM set_config('app.crm_contact_id', v_contact.id::TEXT, TRUE);

    UPDATE public.deals
    SET stage = v_deal_stage,
        stage_contact_id = v_contact.id,
        owner_user_id = COALESCE(
          owner_user_id,
          v_contact.assigned_to_user_id,
          v_company_owner_id,
          v_campaign_owner_id,
          v_fallback_owner   -- 536
        ),
        source_campaign_id = COALESCE(source_campaign_id, v_source_campaign_id)
    WHERE id = v_deal.id
    RETURNING * INTO v_deal;
  ELSIF v_deal.owner_user_id IS NULL AND COALESCE(
    v_contact.assigned_to_user_id,
    v_company_owner_id,
    v_campaign_owner_id,
    v_fallback_owner   -- 536
  ) IS NOT NULL THEN
    PERFORM set_config('app.crm_actor', 'system', TRUE);
    PERFORM set_config('app.crm_actor_user_id', '', TRUE);
    PERFORM set_config('app.crm_contact_id', v_contact.id::TEXT, TRUE);

    UPDATE public.deals
    SET owner_user_id = COALESCE(
          v_contact.assigned_to_user_id,
          v_company_owner_id,
          v_campaign_owner_id,
          v_fallback_owner   -- 536
        ),
        source_campaign_id = COALESCE(source_campaign_id, v_source_campaign_id)
    WHERE id = v_deal.id
    RETURNING * INTO v_deal;
  END IF;

  RETURN v_deal.id;
END;
$$;

REVOKE ALL ON FUNCTION public.project_contact_to_crm_deal(uuid) FROM PUBLIC, anon, authenticated;
GRANT EXECUTE ON FUNCTION public.project_contact_to_crm_deal(uuid) TO service_role;
