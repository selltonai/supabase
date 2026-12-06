-- ============================================================
-- Migration: 538_crm-readiness-main-person-from-deal-people
-- Date:      2026-12-06
-- Purpose:   CRM deal owner, cut 3 QA (rerun after #181, S5): crm_deal_reconciliation_readiness (462's body; one change
--            marked "538") counted a correct deal as a primary contact mismatch, so crm_automation_enabled could not be
--            turned on. Under plan F2 and supabase #181 (536) the main person comes from the deal's own people, chosen by
--            rotation (deal_follow_state, else the main rule), not as the company's contact furthest along. A mismatch is
--            now an open deal whose main person is missing, not in its deal_people, has left_at, or is not live (a final
--            no or Do Not Contact). Another person on the deal who outranks the main person by stage is no mismatch.
--            The missing-deal count is unchanged: project_contact_to_crm_deal (536) still opens a new deal for a
--            contact in a play stage at a company with no open deal (reconcile_crm_deals runs it), so readiness agrees.
-- Projects:  selltonai-database/supabase (owner); selltonai (the CRM switch calls the guard that reads readiness).
-- Contract:  Same signature, grants and return shape.
-- Depends:   360, 462, 533 (deal_people.left_at), 536.
-- Rollback:  rollback/538_crm-readiness-main-person-from-deal-people.rollback.sql (462's body)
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
    -- 538 (plan F2, supabase #181): the main person is the one rotation chose from the deal's own people
    -- (deal_follow_state, else the main rule), not the company's contact furthest along. A mismatch is an open deal, at a
    -- company that has a contact in a play stage (as before), whose main person is missing, is not in that deal's
    -- deal_people, has left_at there, or is not live (a final no, the stage mapping to LOST, or Do Not Contact). Another
    -- person on the deal who outranks the main person by stage is no mismatch (QA Q23).
    (
      SELECT COUNT(*)
      FROM public.deals d
      LEFT JOIN public.deal_people dp
        ON dp.deal_id = d.id AND dp.contact_id = d.primary_contact_id
      LEFT JOIN public.contacts main_contact
        ON main_contact.id = d.primary_contact_id AND main_contact.organization_id = d.organization_id
      WHERE d.organization_id = p_organization_id
        AND d.closed_at IS NULL
        AND d.company_id IN (SELECT expected.company_id FROM expected_companies expected)
        AND (d.primary_contact_id IS NULL
             OR dp.contact_id IS NULL
             OR dp.left_at IS NOT NULL
             OR main_contact.id IS NULL
             OR public.map_contact_stage_to_deal_stage(main_contact.pipeline_stage) IS NOT DISTINCT FROM 'LOST'
             OR COALESCE(main_contact.do_not_contact, FALSE))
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
