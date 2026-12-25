-- ============================================================
-- Rollback: 538_crm-readiness-main-person-from-deal-people
-- Puts back 462's crm_deal_reconciliation_readiness (a mismatch is a company whose furthest contact is no main person).
-- ============================================================

SET LOCAL lock_timeout = '10s';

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

REVOKE ALL ON FUNCTION public.crm_deal_reconciliation_readiness(TEXT) FROM PUBLIC, anon, authenticated;
GRANT EXECUTE ON FUNCTION public.crm_deal_reconciliation_readiness(TEXT) TO service_role;
