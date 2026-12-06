-- Reverses 462. Refused while a company holds two open deals in one workspace: close or merge them first (the old
-- index allows one open deal per company). Modal (M-3, M-4) and the app (W-3, W-6) must stop calling
-- crm_route_deal, crm_open_deals_for_contact, crm_contact_play and create_crm_deal's p_pipeline_id first, and 463 must
-- be rolled back before this.
-- The functions go back to their bodies of 457 (projection), 371 (activity), 360 (readiness) and 460
-- (create_crm_deal), copied byte for byte below.
SET LOCAL lock_timeout = '10s';

DO $$
DECLARE
  v_count INTEGER;
BEGIN
  SELECT COUNT(*) INTO v_count
  FROM (
    SELECT organization_id, company_id
    FROM public.deals
    WHERE closed_at IS NULL
    GROUP BY organization_id, company_id
    HAVING COUNT(*) > 1
  ) duplicates;
  IF v_count > 0 THEN
    RAISE EXCEPTION 'Rollback of 462 refused: % companies hold more than one open deal', v_count
      USING ERRCODE = '23505';
  END IF;
END $$;

CREATE UNIQUE INDEX IF NOT EXISTS idx_deals_one_open_per_company
  ON public.deals (organization_id, company_id)
  WHERE closed_at IS NULL;

-- project_contact_to_crm_deal as in next-release/457_crm-reply-no-closes-own-deal.sql.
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


-- record_crm_deal_activity_for_contact as in release_1.3.0/371_restore-deal-activity-rpc-guards.sql.
CREATE OR REPLACE FUNCTION public.record_crm_deal_activity_for_contact(
  p_organization_id TEXT, p_contact_id UUID, p_activity_type TEXT, p_title TEXT,
  p_source_event_key TEXT, p_metadata JSONB DEFAULT '{}'::JSONB,
  p_occurred_at TIMESTAMPTZ DEFAULT NOW(), p_actor TEXT DEFAULT 'system',
  p_actor_user_id TEXT DEFAULT NULL
)
RETURNS UUID LANGUAGE plpgsql SECURITY DEFINER SET search_path = public, pg_temp AS $$
DECLARE v_deal_id UUID; v_activity_id UUID;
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
  SELECT d.id INTO v_deal_id FROM public.deals d
  JOIN public.company_contacts cc ON cc.company_id=d.company_id AND cc.organization_id=d.organization_id
  WHERE d.organization_id=p_organization_id AND d.closed_at IS NULL AND cc.contact_id=p_contact_id
  ORDER BY (d.primary_contact_id=p_contact_id) DESC, d.stage_updated_at DESC, d.id LIMIT 1;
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

-- crm_deal_reconciliation_readiness as in release_1.3.0/360_crm-deals-reconciliation-rollout-gate.sql.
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
  )
  SELECT
    (SELECT COUNT(*) FROM active_contact_rows),
    (SELECT COUNT(*) FROM expected_companies),
    (
      SELECT COUNT(*)
      FROM expected_companies expected
      LEFT JOIN public.deals d
        ON d.organization_id = p_organization_id
       AND d.company_id = expected.company_id
       AND d.closed_at IS NULL
      WHERE d.id IS NULL
    ),
    (
      SELECT COUNT(*)
      FROM expected_companies expected
      JOIN public.deals d
        ON d.organization_id = p_organization_id
       AND d.company_id = expected.company_id
       AND d.closed_at IS NULL
      WHERE public.crm_deal_stage_level(d.stage) < expected.expected_stage_level
    ),
    (
      SELECT COUNT(*)
      FROM active_contact_rows ranked
      JOIN public.deals d
        ON d.organization_id = p_organization_id
       AND d.company_id = ranked.company_id
       AND d.closed_at IS NULL
      WHERE ranked.contact_rank = 1
        AND d.primary_contact_id IS DISTINCT FROM ranked.contact_id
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

  SELECT COUNT(*)
  INTO v_duplicate_open_deals
  FROM (
    SELECT d.company_id
    FROM public.deals d
    WHERE d.organization_id = p_organization_id
      AND d.closed_at IS NULL
    GROUP BY d.company_id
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

-- create_crm_deal as in next-release/460_crm-deals-pipeline-columns.sql.
DROP FUNCTION IF EXISTS public.create_crm_deal(TEXT, UUID, UUID, UUID, TEXT, TEXT, TEXT, NUMERIC, TEXT, TEXT, UUID);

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
  p_actor_user_id TEXT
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
    closed_at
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
    CASE WHEN p_stage IN ('WON', 'LOST') THEN NOW() ELSE NULL END
  )
  RETURNING * INTO v_deal;

  RETURN v_deal;
END;
$$;

DROP FUNCTION IF EXISTS public.crm_route_deal(TEXT, UUID, UUID);
DROP FUNCTION IF EXISTS public.crm_open_deals_for_contact(TEXT, UUID, UUID);
DROP FUNCTION IF EXISTS public.crm_contact_play(TEXT, UUID, UUID);

REVOKE ALL ON FUNCTION public.project_contact_to_crm_deal(UUID) FROM PUBLIC, anon, authenticated;
REVOKE ALL ON FUNCTION public.record_crm_deal_activity_for_contact(TEXT, UUID, TEXT, TEXT, TEXT, JSONB, TIMESTAMPTZ, TEXT, TEXT)
  FROM PUBLIC, anon, authenticated;
REVOKE ALL ON FUNCTION public.crm_deal_reconciliation_readiness(TEXT) FROM PUBLIC, anon, authenticated;
REVOKE ALL ON FUNCTION public.create_crm_deal(TEXT, UUID, UUID, UUID, TEXT, TEXT, TEXT, NUMERIC, TEXT, TEXT)
  FROM PUBLIC, anon, authenticated;
GRANT EXECUTE ON FUNCTION public.project_contact_to_crm_deal(UUID) TO service_role;
GRANT EXECUTE ON FUNCTION public.record_crm_deal_activity_for_contact(TEXT, UUID, TEXT, TEXT, TEXT, JSONB, TIMESTAMPTZ, TEXT, TEXT)
  TO service_role;
GRANT EXECUTE ON FUNCTION public.crm_deal_reconciliation_readiness(TEXT) TO service_role;
GRANT EXECUTE ON FUNCTION public.create_crm_deal(TEXT, UUID, UUID, UUID, TEXT, TEXT, TEXT, NUMERIC, TEXT, TEXT)
  TO service_role;
