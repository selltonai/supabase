-- ============================================================
-- Migration: 462_crm-open-deal-per-pipeline-routing
-- Date:      2026-12-01
-- Purpose:   CRM build DB-6, first half (PLAN_SELLTON_CRM_CORE_2026_11_30 4.2, 4.3, C11; A to Z plan 10.4 DB-6;
--            contract docs/CONTRACT_CRM.md 5.7). A company may hold one open deal per pipeline.
--              1. crm_contact_play(org, contact, campaign): the play a person is in and the pipeline its deals go to.
--              2. crm_open_deals_for_contact(org, contact): the person's open deals, in routing order, with 'person'
--                 (a deal person) or 'company' (a deal of one of the person's companies).
--              3. crm_route_deal(org, contact, campaign): plan 4.3: the deal whose people include the person, else
--                 the deal of the play's pipeline, else the deal with the latest activity.
--              4. Every database reader of "the company's open deal" moves to the routing:
--                 project_contact_to_crm_deal (457 body; the deal it acts on is routed; a positive stage of a person
--                 in a play opens the deal in that play's pipeline when the company has none there; a pipeline that
--                 is not active gives the default pipeline; at Lead or Meeting requested another active person keeps
--                 the deal open only when that person is a person of this deal, once the company has two open deals),
--                 record_crm_deal_activity_for_contact (371 body; the deal is routed, metadata.campaign_id is the
--                 play), crm_deal_reconciliation_readiness (360 body; duplicates counted per company and pipeline,
--                 the stage and main person compared with the company's best open deal), create_crm_deal (460 body
--                 plus p_pipeline_id default null: a deal made by hand in a chosen pipeline).
--              5. The old index idx_deals_one_open_per_company is dropped; 460's
--                 idx_deals_one_open_per_company_pipeline is the rule from here on.
-- Projects:  selltonai-database/supabase (owner); selltonai-modal (M-3, M-4) and selltonai (W-3, W-6) read the new
--            functions; the reply handler keeps writing contacts.pipeline_stage as today.
-- Contract:  project_contact_to_crm_deal, record_crm_deal_activity_for_contact and
--            crm_deal_reconciliation_readiness keep their signatures, grants and return shapes. create_crm_deal gains
--            a last argument p_pipeline_id UUID DEFAULT NULL (old callers by name are unchanged). In a workspace whose
--            companies hold one open deal each, every function answers as before.
-- Depends:   350, 360, 371, 457, 459, 460, 461 (pipeline_id NOT NULL), 464 (check_crm_deal_pipeline_open).
-- Rollback:  rollback/462_crm-open-deal-per-pipeline-routing.rollback.sql (refused while a company has two open deals)
-- ============================================================

SET LOCAL lock_timeout = '10s';

-- 1. The play a person is in -------------------------------------------------------------------------------------
-- campaign_id: the given play when it is in the workspace; else the play of the person's newest task with a play;
-- else the one play of the person's play journeys; else 350's rule (the company's one play). pipeline_id: the play's
-- deal_pipeline_id, or the workspace's default pipeline for a play made before phase 2. NULL when nothing is known
-- or the person's plays send to more than one pipeline and no task says which is newest.
CREATE OR REPLACE FUNCTION public.crm_contact_play(
  p_organization_id TEXT,
  p_contact_id UUID,
  p_campaign_id UUID DEFAULT NULL
)
RETURNS TABLE (campaign_id UUID, pipeline_id UUID)
LANGUAGE plpgsql
STABLE
SECURITY DEFINER
SET search_path = public, pg_temp
AS $$
DECLARE
  v_default UUID;
  v_campaign UUID;
  v_pipelines UUID[];
BEGIN
  IF p_organization_id IS NULL OR p_contact_id IS NULL THEN
    RETURN;
  END IF;
  IF NOT EXISTS (
    SELECT 1 FROM public.contacts c WHERE c.id = p_contact_id AND c.organization_id = p_organization_id
  ) THEN
    RETURN;
  END IF;

  SELECT p.id INTO v_default
  FROM public.pipelines p
  WHERE p.organization_id = p_organization_id AND p.is_default;

  IF p_campaign_id IS NOT NULL THEN
    RETURN QUERY
      SELECT cp.id, COALESCE(cp.deal_pipeline_id, v_default)
      FROM public.campaigns cp
      WHERE cp.id = p_campaign_id AND cp.organization_id = p_organization_id;
    IF FOUND THEN
      RETURN;
    END IF;
  END IF;

  -- The person's plays: from tasks (with a time) and play journeys (without one).
  WITH candidates AS (
    SELECT t.campaign_id AS cid, MAX(t.created_at) AS seen_at
    FROM public.tasks t
    WHERE t.organization_id = p_organization_id
      AND t.contact_id = p_contact_id
      AND t.campaign_id IS NOT NULL
    GROUP BY t.campaign_id
    UNION ALL
    SELECT j.campaign_id, NULL::TIMESTAMPTZ
    FROM public.campaign_contacts j
    WHERE j.organization_id = p_organization_id
      AND j.contact_id = p_contact_id
  ),
  plays AS (
    SELECT c.cid, MAX(c.seen_at) AS seen_at, COALESCE(cp.deal_pipeline_id, v_default) AS pid
    FROM candidates c
    JOIN public.campaigns cp ON cp.id = c.cid AND cp.organization_id = p_organization_id
    GROUP BY c.cid, cp.deal_pipeline_id
  )
  SELECT
    (SELECT pl.cid FROM plays pl ORDER BY pl.seen_at DESC NULLS LAST, pl.cid LIMIT 1),
    ARRAY(SELECT DISTINCT pl.pid FROM plays pl WHERE pl.pid IS NOT NULL)
  INTO v_campaign, v_pipelines;

  IF v_campaign IS NOT NULL THEN
    IF COALESCE(CARDINALITY(v_pipelines), 0) <= 1 THEN
      -- One pipeline for all of the person's plays (or no pipeline known yet).
      RETURN QUERY SELECT v_campaign, v_pipelines[1];
      RETURN;
    END IF;
    -- Several pipelines: the newest task decides; without a task the play is not known.
    IF EXISTS (
      SELECT 1 FROM public.tasks t
      WHERE t.organization_id = p_organization_id AND t.contact_id = p_contact_id AND t.campaign_id = v_campaign
    ) THEN
      RETURN QUERY
        SELECT cp.id, COALESCE(cp.deal_pipeline_id, v_default)
        FROM public.campaigns cp WHERE cp.id = v_campaign;
    END IF;
    RETURN;
  END IF;

  -- No play of the person: 350's rule, the company's one play (newest company link).
  RETURN QUERY
    SELECT cp.id, COALESCE(cp.deal_pipeline_id, v_default)
    FROM public.campaigns cp
    WHERE cp.organization_id = p_organization_id
      AND cp.id = (
        SELECT MAX(candidate.campaign_id::TEXT)::UUID
        FROM (
          SELECT DISTINCT cc.campaign_id
          FROM public.campaign_companies cc
          WHERE cc.organization_id = p_organization_id
            AND cc.company_id = (
              SELECT link.company_id
              FROM public.company_contacts link
              WHERE link.contact_id = p_contact_id AND link.organization_id = p_organization_id
              ORDER BY link.created_at DESC NULLS LAST, link.id DESC
              LIMIT 1
            )
        ) candidate
        HAVING COUNT(*) = 1
      );
END;
$$;

COMMENT ON FUNCTION public.crm_contact_play(TEXT, UUID, UUID) IS
  '462 (DB-6): the play a person is in and the pipeline its deals go to (plan 4.3 step 2). The given play; else the play of the newest task; else the one play of the journeys; else the company''s one play. NULL pipeline when the person''s plays send to several pipelines and no task says which is newest.';

-- 2. The person's open deals, in routing order -------------------------------------------------------------------
CREATE OR REPLACE FUNCTION public.crm_open_deals_for_contact(
  p_organization_id TEXT,
  p_contact_id UUID,
  p_campaign_id UUID DEFAULT NULL
)
RETURNS TABLE (
  deal_id UUID,
  pipeline_id UUID,
  stage TEXT,
  owner_user_id TEXT,
  via TEXT,
  company_id UUID,
  last_activity_at TIMESTAMPTZ
)
LANGUAGE sql
STABLE
SECURITY DEFINER
SET search_path = public, pg_temp
AS $$
  WITH person AS (
    SELECT c.id FROM public.contacts c WHERE c.id = p_contact_id AND c.organization_id = p_organization_id
  ),
  play AS (
    SELECT cp.pipeline_id FROM public.crm_contact_play(p_organization_id, p_contact_id, p_campaign_id) cp
  ),
  deal_ids AS (
    SELECT d.id
    FROM public.deals d
    JOIN public.company_contacts link
      ON link.company_id = d.company_id AND link.organization_id = d.organization_id
    WHERE d.organization_id = p_organization_id
      AND d.closed_at IS NULL
      AND link.contact_id = p_contact_id
    UNION
    SELECT dp.deal_id
    FROM public.deal_people dp
    JOIN public.deals d ON d.id = dp.deal_id AND d.closed_at IS NULL
    WHERE dp.organization_id = p_organization_id
      AND dp.contact_id = p_contact_id
  ),
  ranked AS (
    SELECT d.id, d.pipeline_id, d.stage, d.owner_user_id, d.company_id, d.last_activity_at, d.stage_updated_at,
           public.crm_deal_has_contact(d.id, p_contact_id) AS is_person,
           (d.pipeline_id = (SELECT pl.pipeline_id FROM play pl)) AS in_play
    FROM public.deals d
    JOIN deal_ids ids ON ids.id = d.id
    WHERE d.organization_id = p_organization_id
      AND EXISTS (SELECT 1 FROM person)
  )
  SELECT r.id, r.pipeline_id, r.stage, r.owner_user_id,
         CASE WHEN r.is_person THEN 'person' ELSE 'company' END,
         r.company_id, r.last_activity_at
  FROM ranked r
  ORDER BY r.is_person DESC, r.in_play DESC NULLS LAST, r.last_activity_at DESC NULLS LAST,
           r.stage_updated_at DESC NULLS LAST, r.id;
$$;

COMMENT ON FUNCTION public.crm_open_deals_for_contact(TEXT, UUID, UUID) IS
  '462 (DB-6): the open deals of a person (deal_people, or a deal of one of the person''s companies) in the routing order of plan 4.3; via = person (crm_deal_has_contact) or company. The first row is crm_route_deal''s answer.';

-- 3. Routing (plan 4.3) --------------------------------------------------------------------------------------------
CREATE OR REPLACE FUNCTION public.crm_route_deal(
  p_organization_id TEXT,
  p_contact_id UUID,
  p_campaign_id UUID DEFAULT NULL
)
RETURNS UUID
LANGUAGE sql
STABLE
SECURITY DEFINER
SET search_path = public, pg_temp
AS $$
  SELECT o.deal_id
  FROM public.crm_open_deals_for_contact(p_organization_id, p_contact_id, p_campaign_id) o
  LIMIT 1;
$$;

COMMENT ON FUNCTION public.crm_route_deal(TEXT, UUID, UUID) IS
  '462 (DB-6, plan 4.3): the open deal a reply, a meeting or an activity of a person goes to: the deal whose people include the person, else the deal of the play''s pipeline, else the latest activity. NULL when the person has no open deal.';

-- 4a. The projection (457 body; the deal it acts on is routed) ------------------------------------------------------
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
  '350, LOST branch changed by 457, routing by 462: the company''s open deal is chosen in plan 4.3 order (deal person, play pipeline, latest activity); a positive stage of a person in a play uses or opens the deal of the play''s pipeline (the default pipeline when the play''s is not active); with two open deals only a person of the deal keeps it open on a no at Lead or Meeting requested.';

-- 4b. Activity of a person on their deal (371 body; the deal is routed) ---------------------------------------------
CREATE OR REPLACE FUNCTION public.record_crm_deal_activity_for_contact(
  p_organization_id TEXT, p_contact_id UUID, p_activity_type TEXT, p_title TEXT,
  p_source_event_key TEXT, p_metadata JSONB DEFAULT '{}'::JSONB,
  p_occurred_at TIMESTAMPTZ DEFAULT NOW(), p_actor TEXT DEFAULT 'system',
  p_actor_user_id TEXT DEFAULT NULL
)
RETURNS UUID LANGUAGE plpgsql SECURITY DEFINER SET search_path = public, pg_temp AS $$
DECLARE v_deal_id UUID; v_activity_id UUID; v_campaign_id UUID;
BEGIN
  IF p_activity_type NOT IN ('email_in','email_out','linkedin_in','linkedin_out',
    'sequence_stopped','linkedin_connected','decision','signal') THEN
    RAISE EXCEPTION 'Unsupported projected activity type: %', p_activity_type USING ERRCODE = '22023';
  END IF;
  IF p_actor NOT IN ('system','user') THEN
    RAISE EXCEPTION 'Unsupported activity actor: %', p_actor USING ERRCODE = '22023';
  END IF;
  IF NULLIF(BTRIM(p_source_event_key), '') IS NULL THEN
    RAISE EXCEPTION 'A stable source event key is required' USING ERRCODE = '22023';
  END IF;
  -- 462: the play of the activity, when the caller names it, steers the routing (plan 4.3 step 2).
  IF COALESCE(p_metadata->>'campaign_id', '') ~* '^[0-9a-f]{8}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{12}$' THEN
    v_campaign_id := (p_metadata->>'campaign_id')::UUID;
  END IF;
  v_deal_id := public.crm_route_deal(p_organization_id, p_contact_id, v_campaign_id);
  IF v_deal_id IS NULL THEN RETURN NULL; END IF;
  INSERT INTO public.deal_activities
    (deal_id,organization_id,activity_type,actor,actor_user_id,contact_id,title,metadata,bumps_last_activity,source_event_key,created_at)
  VALUES (v_deal_id,p_organization_id,p_activity_type,p_actor,
    CASE WHEN p_actor='user' THEN p_actor_user_id ELSE NULL END,p_contact_id,
    COALESCE(NULLIF(BTRIM(p_title),''),'Deal activity'),COALESCE(p_metadata,'{}'::JSONB),
    p_activity_type NOT IN ('sequence_stopped','decision','signal'),BTRIM(p_source_event_key),COALESCE(p_occurred_at,NOW()))
  ON CONFLICT (organization_id,source_event_key) WHERE source_event_key IS NOT NULL DO NOTHING
  RETURNING id INTO v_activity_id;
  IF v_activity_id IS NULL THEN
    SELECT id INTO v_activity_id FROM public.deal_activities
    WHERE organization_id=p_organization_id AND source_event_key=BTRIM(p_source_event_key);
    IF NOT EXISTS (SELECT 1 FROM public.deal_activities da
      WHERE da.id=v_activity_id AND da.deal_id=v_deal_id
      AND da.contact_id=p_contact_id AND da.activity_type=p_activity_type) THEN
      RAISE EXCEPTION 'Source event key already belongs to a different CRM activity envelope' USING ERRCODE = '23505';
    END IF;
  END IF;
  RETURN v_activity_id;
END; $$;

-- 4c. Rollout readiness (360 body; one open deal per company and pipeline) -----------------------------------------
CREATE OR REPLACE FUNCTION public.crm_deal_reconciliation_readiness(p_organization_id TEXT)
RETURNS JSONB
LANGUAGE plpgsql
STABLE
SECURITY DEFINER
SET search_path = public, pg_temp
AS $$
DECLARE
  v_settings_present BOOLEAN;
  v_eligible_contacts INTEGER := 0;
  v_eligible_companies INTEGER := 0;
  v_existing_open_deals INTEGER := 0;
  v_missing_deals INTEGER := 0;
  v_lagging_stages INTEGER := 0;
  v_primary_contact_mismatches INTEGER := 0;
  v_duplicate_open_deals INTEGER := 0;
  v_unresolved_failures INTEGER := 0;
  v_ready BOOLEAN;
BEGIN
  IF NULLIF(BTRIM(p_organization_id), '') IS NULL THEN
    RAISE EXCEPTION 'organization_id is required'
      USING ERRCODE = '22023';
  END IF;

  IF NOT EXISTS (
    SELECT 1
    FROM public.organization o
    WHERE o.id = p_organization_id
  ) THEN
    RAISE EXCEPTION 'Organization not found'
      USING ERRCODE = 'P0002';
  END IF;

  SELECT EXISTS (
    SELECT 1
    FROM public.organization_settings os
    WHERE os.organization_id = p_organization_id
  )
  INTO v_settings_present;

  WITH active_contact_rows AS (
    SELECT
      c.id AS contact_id,
      cc.company_id,
      public.map_contact_stage_to_deal_stage(c.pipeline_stage) AS expected_stage,
      public.crm_deal_stage_level(
        public.map_contact_stage_to_deal_stage(c.pipeline_stage)
      ) AS expected_stage_level,
      ROW_NUMBER() OVER (
        PARTITION BY cc.company_id
        ORDER BY public.crm_deal_stage_level(
          public.map_contact_stage_to_deal_stage(c.pipeline_stage)
        ) DESC,
          GREATEST(c.stage_updated_at, c.last_incoming_email_at) DESC NULLS LAST,
          c.id
      ) AS contact_rank
    FROM public.contacts c
    JOIN public.company_contacts cc
      ON cc.contact_id = c.id
     AND cc.organization_id = c.organization_id
    WHERE c.organization_id = p_organization_id
      AND public.map_contact_stage_to_deal_stage(c.pipeline_stage) IN (
        'LEAD',
        'MEETING_REQUESTED',
        'MEETING_BOOKED',
        'PRESENTATION',
        'NEGOTIATION',
        'AGREEMENT'
      )
  ),
  expected_companies AS (
    SELECT company_id, MAX(expected_stage_level) AS expected_stage_level
    FROM active_contact_rows
    GROUP BY company_id
  ),
  -- 462: a company may hold one open deal per pipeline; its best open deal is compared.
  company_open AS (
    SELECT d.company_id,
           MAX(public.crm_deal_stage_level(d.stage)) AS best_level,
           ARRAY_AGG(d.primary_contact_id) AS primary_contacts
    FROM public.deals d
    WHERE d.organization_id = p_organization_id
      AND d.closed_at IS NULL
    GROUP BY d.company_id
  )
  SELECT
    (SELECT COUNT(*) FROM active_contact_rows),
    (SELECT COUNT(*) FROM expected_companies),
    (
      SELECT COUNT(*)
      FROM expected_companies expected
      LEFT JOIN company_open o ON o.company_id = expected.company_id
      WHERE o.company_id IS NULL
    ),
    (
      SELECT COUNT(*)
      FROM expected_companies expected
      JOIN company_open o ON o.company_id = expected.company_id
      WHERE o.best_level < expected.expected_stage_level
    ),
    (
      SELECT COUNT(*)
      FROM active_contact_rows ranked
      JOIN company_open o ON o.company_id = ranked.company_id
      WHERE ranked.contact_rank = 1
        AND NOT (ranked.contact_id = ANY (ARRAY_REMOVE(o.primary_contacts, NULL)))
    )
  INTO
    v_eligible_contacts,
    v_eligible_companies,
    v_missing_deals,
    v_lagging_stages,
    v_primary_contact_mismatches;

  SELECT COUNT(*)
  INTO v_existing_open_deals
  FROM public.deals d
  WHERE d.organization_id = p_organization_id
    AND d.closed_at IS NULL;

  -- 462: duplicates are two open deals of one company in one pipeline.
  SELECT COUNT(*)
  INTO v_duplicate_open_deals
  FROM (
    SELECT d.company_id, d.pipeline_id
    FROM public.deals d
    WHERE d.organization_id = p_organization_id
      AND d.closed_at IS NULL
    GROUP BY d.company_id, d.pipeline_id
    HAVING COUNT(*) > 1
  ) duplicates;

  SELECT COUNT(*)
  INTO v_unresolved_failures
  FROM public.crm_deal_projection_failures failure
  WHERE failure.organization_id = p_organization_id
    AND failure.resolved_at IS NULL;

  v_ready := (
    v_missing_deals = 0
    AND v_lagging_stages = 0
    AND v_primary_contact_mismatches = 0
    AND v_duplicate_open_deals = 0
    AND v_unresolved_failures = 0
  );

  RETURN JSONB_BUILD_OBJECT(
    'organization_id', p_organization_id,
    'ready_for_flag_enablement', v_ready,
    'organization_settings_present', v_settings_present,
    'eligible_contact_count', v_eligible_contacts,
    'eligible_company_count', v_eligible_companies,
    'existing_open_deal_count', v_existing_open_deals,
    'missing_deal_count', v_missing_deals,
    'lagging_stage_count', v_lagging_stages,
    'primary_contact_mismatch_count', v_primary_contact_mismatches,
    'duplicate_open_deal_count', v_duplicate_open_deals,
    'unresolved_projection_failure_count', v_unresolved_failures
  );
END;
$$;

-- 4d. A deal made by hand in a chosen pipeline (460 body plus p_pipeline_id) -----------------------------------------
-- The old ten-argument form is dropped so a call by name finds one function.
DROP FUNCTION IF EXISTS public.create_crm_deal(TEXT, UUID, UUID, UUID, TEXT, TEXT, TEXT, NUMERIC, TEXT, TEXT);

CREATE OR REPLACE FUNCTION public.create_crm_deal(
  p_organization_id TEXT,
  p_company_id UUID,
  p_primary_contact_id UUID,
  p_source_campaign_id UUID,
  p_owner_user_id TEXT,
  p_name TEXT,
  p_stage TEXT,
  p_amount NUMERIC,
  p_currency TEXT,
  p_actor_user_id TEXT,
  p_pipeline_id UUID DEFAULT NULL
)
RETURNS public.deals
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = public, pg_temp
AS $$
DECLARE
  v_company_name TEXT;
  v_deal public.deals;
BEGIN
  SELECT c.name
  INTO v_company_name
  FROM public.companies c
  WHERE c.id = p_company_id
    AND c.organization_id = p_organization_id;

  IF NOT FOUND THEN
    RAISE EXCEPTION 'Company does not belong to the organization'
      USING ERRCODE = '23514';
  END IF;

  IF p_primary_contact_id IS NOT NULL AND NOT EXISTS (
    SELECT 1
    FROM public.company_contacts cc
    WHERE cc.organization_id = p_organization_id
      AND cc.company_id = p_company_id
      AND cc.contact_id = p_primary_contact_id
  ) THEN
    RAISE EXCEPTION 'Primary contact is not linked to the company'
      USING ERRCODE = '23514';
  END IF;

  IF p_source_campaign_id IS NOT NULL AND NOT EXISTS (
    SELECT 1
    FROM public.campaign_companies cc
    JOIN public.campaigns c ON c.id = cc.campaign_id
    WHERE cc.organization_id = p_organization_id
      AND cc.company_id = p_company_id
      AND cc.campaign_id = p_source_campaign_id
      AND c.organization_id = p_organization_id
  ) THEN
    RAISE EXCEPTION 'Source campaign is not linked to the company'
      USING ERRCODE = '23514';
  END IF;

  IF p_owner_user_id IS NOT NULL AND NOT EXISTS (
    SELECT 1
    FROM public.user_organizations uo
    WHERE uo.organization_id = p_organization_id
      AND uo.user_id = p_owner_user_id
  ) THEN
    RAISE EXCEPTION 'Deal owner is not an organization member'
      USING ERRCODE = '23514';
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

  IF p_stage NOT IN (
    'LEAD', 'MEETING_REQUESTED', 'MEETING_BOOKED', 'PRESENTATION',
    'NEGOTIATION', 'AGREEMENT', 'WON', 'LOST'
  ) THEN
    RAISE EXCEPTION 'Unsupported deal stage' USING ERRCODE = '22023';
  END IF;

  -- 460: any three-letter code (contract 5.3).
  IF COALESCE(p_currency, '') !~ '^[A-Z]{3}$' THEN
    RAISE EXCEPTION 'Unsupported deal currency' USING ERRCODE = '22023';
  END IF;

  IF p_amount IS NOT NULL AND p_amount < 0 THEN
    RAISE EXCEPTION 'Deal amount cannot be negative' USING ERRCODE = '22023';
  END IF;

  -- 462: a chosen pipeline must be the workspace's (460's trigger refuses it too; this answers not found first).
  IF p_pipeline_id IS NOT NULL AND NOT EXISTS (
    SELECT 1 FROM public.pipelines p WHERE p.id = p_pipeline_id AND p.organization_id = p_organization_id
  ) THEN
    RAISE EXCEPTION 'Pipeline not found' USING ERRCODE = 'P0002', DETAIL = 'pipeline_not_found';
  END IF;

  -- 462: a second open deal of the company in the same pipeline is refused with the deal named.
  IF p_stage NOT IN ('WON', 'LOST') AND EXISTS (
    SELECT 1 FROM public.deals d
    WHERE d.organization_id = p_organization_id
      AND d.company_id = p_company_id
      AND d.closed_at IS NULL
      AND d.pipeline_id = COALESCE(p_pipeline_id, public.ensure_crm_default_pipeline(p_organization_id))
  ) THEN
    RAISE EXCEPTION 'The company already has an open deal in this pipeline'
      USING ERRCODE = '23505', DETAIL = 'open_deal_in_pipeline',
            HINT = (
              SELECT JSONB_BUILD_OBJECT('deal_id', d.id, 'pipeline_id', d.pipeline_id)::TEXT
              FROM public.deals d
              WHERE d.organization_id = p_organization_id
                AND d.company_id = p_company_id
                AND d.closed_at IS NULL
                AND d.pipeline_id = COALESCE(p_pipeline_id, public.ensure_crm_default_pipeline(p_organization_id))
              LIMIT 1
            );
  END IF;

  PERFORM SET_CONFIG('app.crm_actor', 'user', TRUE);
  PERFORM SET_CONFIG('app.crm_actor_user_id', COALESCE(p_actor_user_id, ''), TRUE);
  PERFORM SET_CONFIG('app.crm_contact_id', COALESCE(p_primary_contact_id::TEXT, ''), TRUE);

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
    closed_at,
    pipeline_id
  ) VALUES (
    p_organization_id,
    p_company_id,
    p_primary_contact_id,
    NULL,
    p_source_campaign_id,
    p_owner_user_id,
    COALESCE(NULLIF(BTRIM(p_name), ''), v_company_name),
    p_stage,
    p_amount,
    p_currency,
    'manual',
    CASE WHEN p_stage IN ('WON', 'LOST') THEN NOW() ELSE NULL END,
    p_pipeline_id
  )
  RETURNING * INTO v_deal;

  RETURN v_deal;
END;
$$;

COMMENT ON FUNCTION public.create_crm_deal(TEXT, UUID, UUID, UUID, TEXT, TEXT, TEXT, NUMERIC, TEXT, TEXT, UUID) IS
  '460 body; 462: p_pipeline_id (NULL = the default pipeline); a second open deal of the company in that pipeline is 23505 open_deal_in_pipeline with {deal_id, pipeline_id}; a pipeline not active is 23514 pipeline_not_active (464).';

-- 5. The rule is per pipeline from here on (460's index); the per-company index goes -------------------------------
DROP INDEX IF EXISTS public.idx_deals_one_open_per_company;

-- Grants (contract house rule 4) -------------------------------------------------------------------------------------
REVOKE ALL ON FUNCTION public.crm_contact_play(TEXT, UUID, UUID) FROM PUBLIC, anon, authenticated;
REVOKE ALL ON FUNCTION public.crm_open_deals_for_contact(TEXT, UUID, UUID) FROM PUBLIC, anon, authenticated;
REVOKE ALL ON FUNCTION public.crm_route_deal(TEXT, UUID, UUID) FROM PUBLIC, anon, authenticated;
REVOKE ALL ON FUNCTION public.project_contact_to_crm_deal(UUID) FROM PUBLIC, anon, authenticated;
REVOKE ALL ON FUNCTION public.record_crm_deal_activity_for_contact(TEXT, UUID, TEXT, TEXT, TEXT, JSONB, TIMESTAMPTZ, TEXT, TEXT)
  FROM PUBLIC, anon, authenticated;
REVOKE ALL ON FUNCTION public.crm_deal_reconciliation_readiness(TEXT) FROM PUBLIC, anon, authenticated;
REVOKE ALL ON FUNCTION public.create_crm_deal(TEXT, UUID, UUID, UUID, TEXT, TEXT, TEXT, NUMERIC, TEXT, TEXT, UUID)
  FROM PUBLIC, anon, authenticated;
GRANT EXECUTE ON FUNCTION public.crm_contact_play(TEXT, UUID, UUID) TO service_role;
GRANT EXECUTE ON FUNCTION public.crm_open_deals_for_contact(TEXT, UUID, UUID) TO service_role;
GRANT EXECUTE ON FUNCTION public.crm_route_deal(TEXT, UUID, UUID) TO service_role;
GRANT EXECUTE ON FUNCTION public.project_contact_to_crm_deal(UUID) TO service_role;
GRANT EXECUTE ON FUNCTION public.record_crm_deal_activity_for_contact(TEXT, UUID, TEXT, TEXT, TEXT, JSONB, TIMESTAMPTZ, TEXT, TEXT)
  TO service_role;
GRANT EXECUTE ON FUNCTION public.crm_deal_reconciliation_readiness(TEXT) TO service_role;
GRANT EXECUTE ON FUNCTION public.create_crm_deal(TEXT, UUID, UUID, UUID, TEXT, TEXT, TEXT, NUMERIC, TEXT, TEXT, UUID)
  TO service_role;
