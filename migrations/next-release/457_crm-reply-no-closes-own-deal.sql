-- ============================================================
-- Migration: 457_crm-reply-no-closes-own-deal
-- Date:      2026-12-01
-- Purpose:   CRM build DB-2 (PLAN_SELLTON_CRM_CORE_2026_11_30 C1, C2, C8; contract docs/CONTRACT_CRM.md 3.4).
--            A no only closes its own deal. Only the LOST branch of project_contact_to_crm_deal (350) changes:
--              - a no from a person outside the deal and outside the deal's play leaves the deal open and unchanged,
--                with one 'reply_no' timeline row {outside_deal};
--              - a no from a deal person (or from the deal's play) on a deal at Meeting booked or later leaves it open
--                with one 'reply_no' row {needs_decision}; Modal (M-1) makes the "said no: decide" task;
--              - at Lead or Meeting requested, 350's rule stays: another active person keeps it open (row
--                {other_person_active}), else it closes LOST with closed_by 'reply', close_reason_code
--                'reply_unsubscribe' when the person's stage is CLOSED_LOST (an unsubscribe; Borce 2026-12-01),
--                else 'reply_not_interested', and close_contact_id;
--              - CLOSED_WON still maps to nothing (C8).
--            Deal person = the deal's main or stage person, a person on one of our touches on the deal (email_out,
--            linkedin_out, note, call_connected, linkedin_connected, task_completed), or a person on a task of the deal.
--            The deal's play = the person has a task or a campaign_contacts row of deals.source_campaign_id.
--            New: activity type 'reply_no'; crm_deal_has_contact(deal, contact); crm_deal_reply_no_details(...) that
--            M-1 calls after the stage write to put the reply's first 500 characters on the close or the row.
-- Projects:  selltonai-database/supabase (owner); selltonai-modal M-1 (reply_handler_service.py) calls
--            crm_deal_reply_no_details and makes the decide task; selltonai shows the 'reply_no' row (W-2).
-- Contract:  project_contact_to_crm_deal keeps its signature, grants and return value (the deal id it acted on, NULL
--            when none). Every non-LOST branch is the 350 body unchanged. Additive type and two functions.
-- Depends:   350_crm-deals-contact-projection.sql, 452 (activity type list), 456_crm-close-reasons.sql.
-- Rollback:  rollback/457_crm-reply-no-closes-own-deal.rollback.sql
-- ============================================================

SET LOCAL lock_timeout = '10s';

ALTER TABLE public.deal_activities
  DROP CONSTRAINT IF EXISTS deal_activities_type_check_v6_next;

ALTER TABLE public.deal_activities
  ADD CONSTRAINT deal_activities_type_check_v6_next CHECK (
    activity_type IN (
      'deal_created', 'stage_change', 'amount_change', 'owner_change',
      'nurture_change', 'snooze_change', 'note', 'email_in', 'email_out',
      'linkedin_in', 'linkedin_out', 'task_created', 'task_completed',
      'sequence_stopped', 'linkedin_connected', 'decision', 'signal',
      'aged_close', 'call_connected', 'reply_no'
    )
  ) NOT VALID;

ALTER TABLE public.deal_activities
  VALIDATE CONSTRAINT deal_activities_type_check_v6_next;

ALTER TABLE public.deal_activities
  DROP CONSTRAINT IF EXISTS deal_activities_type_check;

ALTER TABLE public.deal_activities
  RENAME CONSTRAINT deal_activities_type_check_v6_next TO deal_activities_type_check;

CREATE INDEX IF NOT EXISTS idx_tasks_deal_contact
  ON public.tasks (deal_id, contact_id)
  WHERE deal_id IS NOT NULL;

-- A person of the deal (contract 3.4 item 1, phase 1 form; DB-4 adds deal_people).
CREATE OR REPLACE FUNCTION public.crm_deal_has_contact(p_deal_id UUID, p_contact_id UUID)
RETURNS BOOLEAN
LANGUAGE sql
STABLE
SECURITY DEFINER
SET search_path = public, pg_temp
AS $$
  SELECT EXISTS (
    SELECT 1 FROM public.deals d
    WHERE d.id = p_deal_id
      AND (d.primary_contact_id = p_contact_id OR d.stage_contact_id = p_contact_id)
  )
  OR EXISTS (
    SELECT 1 FROM public.deal_activities a
    WHERE a.deal_id = p_deal_id
      AND a.contact_id = p_contact_id
      AND a.activity_type IN ('email_out', 'linkedin_out', 'note', 'call_connected', 'linkedin_connected', 'task_completed')
  )
  OR EXISTS (
    SELECT 1 FROM public.tasks t
    WHERE t.deal_id = p_deal_id
      AND t.contact_id = p_contact_id
  );
$$;

COMMENT ON FUNCTION public.crm_deal_has_contact(UUID, UUID) IS
  '457: true when the person is one of the deal''s people: main or stage person, a person of one of our touches on the deal, or a person on a task of the deal. The person''s own inbound reply does not count.';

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

  SELECT *
  INTO v_deal
  FROM public.deals d
  WHERE d.organization_id = v_contact.organization_id
    AND d.company_id = v_company_id
    AND d.closed_at IS NULL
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
    ORDER BY public.crm_deal_stage_level(
      public.map_contact_stage_to_deal_stage(other_contact.pipeline_stage)
    ) DESC,
      GREATEST(other_contact.stage_updated_at, other_contact.last_incoming_email_at) DESC NULLS LAST,
      other_contact.id
    LIMIT 1;

    v_other_active_contact_exists := v_replacement_contact_id IS NOT NULL;

    IF v_other_active_contact_exists AND v_deal.primary_contact_id = v_contact.id THEN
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

  IF NOT v_deal_found THEN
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
      last_activity_at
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
      COALESCE(GREATEST(v_contact.stage_updated_at, v_contact.last_incoming_email_at), NOW())
    )
    ON CONFLICT (organization_id, company_id) WHERE closed_at IS NULL
    DO NOTHING
    RETURNING * INTO v_deal;

    IF v_deal.id IS NULL THEN
      SELECT *
      INTO v_deal
      FROM public.deals d
      WHERE d.organization_id = v_contact.organization_id
        AND d.company_id = v_company_id
        AND d.closed_at IS NULL
      FOR UPDATE;
    END IF;
  END IF;

  IF v_deal.id IS NULL THEN
    RAISE EXCEPTION 'Unable to create or lock an open deal for company %', v_company_id;
  END IF;

  IF public.crm_deal_stage_level(v_deal_stage) > public.crm_deal_stage_level(v_deal.stage) THEN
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

COMMENT ON FUNCTION public.project_contact_to_crm_deal(UUID) IS
  '350, LOST branch changed by 457: a no acts only for a deal person or the deal''s play; from Meeting booked on it never closes (a reply_no row needs_decision); a reply close writes closed_by reply and reason reply_unsubscribe (stage CLOSED_LOST) or reply_not_interested.';

-- M-1 calls this after it set the person's stage: the reply's words on the close or on the reply_no row.
CREATE OR REPLACE FUNCTION public.crm_deal_reply_no_details(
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
  v_excerpt TEXT := NULLIF(LEFT(BTRIM(COALESCE(p_reply_text, '')), 500), '');
  v_row public.deal_activities;
  v_deal public.deals;
  v_outcome TEXT;
BEGIN
  IF p_organization_id IS NULL OR p_contact_id IS NULL THEN
    RAISE EXCEPTION 'Workspace and person are required' USING ERRCODE = '22023';
  END IF;

  -- The newest reply_no row or reply close of this person in this workspace, within 15 minutes.
  SELECT a.*
  INTO v_row
  FROM public.deal_activities a
  WHERE a.organization_id = p_organization_id
    AND a.contact_id = p_contact_id
    AND a.created_at >= NOW() - INTERVAL '15 minutes'
    AND (
      a.activity_type = 'reply_no'
      OR (a.activity_type = 'stage_change' AND a.metadata->>'closed_by' = 'reply')
    )
  ORDER BY a.created_at DESC, a.id DESC
  LIMIT 1;

  IF NOT FOUND THEN
    RETURN JSONB_BUILD_OBJECT('deal_id', NULL, 'outcome', 'none', 'needs_decision', FALSE);
  END IF;

  v_outcome := CASE
    WHEN v_row.activity_type = 'stage_change' THEN 'closed'
    WHEN (v_row.metadata->>'needs_decision')::BOOLEAN IS TRUE THEN 'decide'
    WHEN (v_row.metadata->>'outside_deal')::BOOLEAN IS TRUE THEN 'outside'
    ELSE 'kept_open'
  END;

  UPDATE public.deal_activities
  SET metadata = metadata || JSONB_STRIP_NULLS(JSONB_BUILD_OBJECT('reply_excerpt', v_excerpt, 'campaign_id', p_campaign_id))
  WHERE id = v_row.id;

  IF v_outcome = 'closed' AND v_excerpt IS NOT NULL THEN
    UPDATE public.deals
    SET close_reason_text = v_excerpt
    WHERE id = v_row.deal_id
      AND organization_id = p_organization_id
      AND closed_by = 'reply'
      AND close_contact_id = p_contact_id;
  END IF;

  SELECT * INTO v_deal FROM public.deals WHERE id = v_row.deal_id AND organization_id = p_organization_id;

  RETURN JSONB_BUILD_OBJECT(
    'deal_id', v_row.deal_id,
    'outcome', v_outcome,
    'needs_decision', v_outcome = 'decide',
    'deal_stage', v_deal.stage,
    'owner_user_id', v_deal.owner_user_id
  );
END;
$$;

COMMENT ON FUNCTION public.crm_deal_reply_no_details(TEXT, UUID, TEXT, UUID) IS
  '457: after a reply set a person to a no, puts the reply''s first 500 characters on the reply close (close_reason_text) or the reply_no row, and tells Modal whether the owner must decide. Idempotent.';

REVOKE ALL ON FUNCTION public.crm_deal_has_contact(UUID, UUID) FROM PUBLIC, anon, authenticated;
REVOKE ALL ON FUNCTION public.project_contact_to_crm_deal(UUID) FROM PUBLIC, anon, authenticated;
REVOKE ALL ON FUNCTION public.crm_deal_reply_no_details(TEXT, UUID, TEXT, UUID) FROM PUBLIC, anon, authenticated;
GRANT EXECUTE ON FUNCTION public.crm_deal_has_contact(UUID, UUID) TO service_role;
GRANT EXECUTE ON FUNCTION public.project_contact_to_crm_deal(UUID) TO service_role;
GRANT EXECUTE ON FUNCTION public.crm_deal_reply_no_details(TEXT, UUID, TEXT, UUID) TO service_role;
