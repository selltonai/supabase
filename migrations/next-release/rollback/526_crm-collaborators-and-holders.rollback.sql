-- Reverses 526: 504's project_contact_to_crm_deal; the cut 2 functions, the four activity types (their rows go) and the two
-- tables go. Roll back the app (W-2) and Modal (M-2) first. Not recoverable: collaborators, holders and the activity rows of
-- the four types. Tasks cancelled with cancel_reason holder_changed stay cancelled.
SET LOCAL lock_timeout = '10s';

-- 504's body, unchanged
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

    -- 462: once the company has two open deals, only a person of this deal keeps it open (350's rule otherwise).
    SELECT other_contact.id
    INTO v_replacement_contact_id
    FROM public.company_contacts cc
    JOIN public.contacts other_contact
      ON other_contact.id = cc.contact_id
     AND other_contact.organization_id = cc.organization_id
    WHERE cc.company_id = v_company_id
      AND cc.organization_id = v_contact.organization_id
      AND other_contact.id <> v_contact.id
      AND public.map_contact_stage_to_deal_stage(other_contact.pipeline_stage) IN (
        'LEAD',
        'MEETING_REQUESTED',
        'MEETING_BOOKED',
        'PRESENTATION',
        'NEGOTIATION',
        'AGREEMENT'
      )
      AND (v_open_deals <= 1 OR public.crm_deal_has_contact(v_deal.id, other_contact.id))
    ORDER BY public.crm_deal_stage_level(
      public.map_contact_stage_to_deal_stage(other_contact.pipeline_stage)
    ) DESC,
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
      COALESCE(v_contact.assigned_to_user_id, v_company_owner_id, v_campaign_owner_id),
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
    v_new_owner := COALESCE(v_contact.assigned_to_user_id, v_company_owner_id, v_campaign_owner_id);
    IF v_deal.owner_user_id IS NULL AND v_new_owner IS NOT NULL THEN
      PERFORM public.crm_sync_guard_record(v_deal, 'owner', v_contact.id, public.crm_sync_guard_title('owner',
        (SELECT NULLIF(BTRIM(u.email), '') FROM public."user" u WHERE u.id = v_new_owner)));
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
          v_campaign_owner_id
        ),
        source_campaign_id = COALESCE(source_campaign_id, v_source_campaign_id)
    WHERE id = v_deal.id
    RETURNING * INTO v_deal;
  ELSIF v_deal.owner_user_id IS NULL AND COALESCE(
    v_contact.assigned_to_user_id,
    v_company_owner_id,
    v_campaign_owner_id
  ) IS NOT NULL THEN
    PERFORM set_config('app.crm_actor', 'system', TRUE);
    PERFORM set_config('app.crm_actor_user_id', '', TRUE);
    PERFORM set_config('app.crm_contact_id', v_contact.id::TEXT, TRUE);

    UPDATE public.deals
    SET owner_user_id = COALESCE(
          v_contact.assigned_to_user_id,
          v_company_owner_id,
          v_campaign_owner_id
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

DROP FUNCTION IF EXISTS public.crm_deals_for_user(text, text);
DROP FUNCTION IF EXISTS public.crm_member_left(text, text);
DROP FUNCTION IF EXISTS public.crm_take_person_back(text, uuid, uuid, text);
DROP FUNCTION IF EXISTS public.crm_give_person(text, uuid, uuid, text, text, uuid);
DROP FUNCTION IF EXISTS public.crm_remove_collaborator(text, uuid, text, text);
DROP FUNCTION IF EXISTS public.crm_remove_collaborator_one(text, public.deals, text, text, boolean);
DROP FUNCTION IF EXISTS public.crm_add_collaborator(text, uuid, text, text);
DROP FUNCTION IF EXISTS public.crm_holder_activity(uuid, text, text, text, uuid, text, jsonb);
DROP FUNCTION IF EXISTS public.crm_cancel_for_holder_change(text, uuid, text, uuid[], uuid);
DROP FUNCTION IF EXISTS public.crm_holder_for_task(text, uuid);
DROP FUNCTION IF EXISTS public.crm_holder_of(text, uuid, uuid);
DROP FUNCTION IF EXISTS public.crm_person_open_deal(text, uuid, uuid);
DROP FUNCTION IF EXISTS public.crm_named_sender_of(text, uuid);
DROP FUNCTION IF EXISTS public.crm_member_display_name(text, text);

DELETE FROM public.deal_activities
 WHERE activity_type IN ('collaborator_added', 'collaborator_removed', 'person_given', 'person_taken_back');
DO $$
DECLARE
  v_types text[];
BEGIN
  SELECT array_agg(m.t ORDER BY m.n) INTO v_types
    FROM pg_constraint c, regexp_matches(pg_get_constraintdef(c.oid), '''([a-z_0-9]+)''', 'g') WITH ORDINALITY AS m(t, n)
   WHERE c.conrelid = 'public.deal_activities'::regclass AND c.conname = 'deal_activities_type_check'
     AND NOT m.t = ANY (ARRAY['collaborator_added', 'collaborator_removed', 'person_given', 'person_taken_back']);
  ALTER TABLE public.deal_activities DROP CONSTRAINT IF EXISTS deal_activities_type_check_back;
  EXECUTE format('ALTER TABLE public.deal_activities ADD CONSTRAINT deal_activities_type_check_back CHECK (activity_type IN (%s)) NOT VALID',
                 (SELECT string_agg(quote_literal(t), ', ' ORDER BY n) FROM unnest(v_types) WITH ORDINALITY AS u(t, n)));
  ALTER TABLE public.deal_activities VALIDATE CONSTRAINT deal_activities_type_check_back;
  ALTER TABLE public.deal_activities DROP CONSTRAINT deal_activities_type_check;
  ALTER TABLE public.deal_activities RENAME CONSTRAINT deal_activities_type_check_back TO deal_activities_type_check;
END;
$$;

DROP TABLE IF EXISTS public.person_holders;
DROP TABLE IF EXISTS public.deal_collaborators;
