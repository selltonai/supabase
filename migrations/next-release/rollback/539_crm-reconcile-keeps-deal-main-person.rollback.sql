-- ============================================================
-- Rollback: 539_crm-reconcile-keeps-deal-main-person
-- Puts back 350's reconcile_crm_deals (the company's contact furthest along becomes each open deal's main person).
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

  -- Reconciliation order must not decide the account's primary person. Choose
  -- the highest-stage active contact after all forward projections finish.
  WITH ranked_contacts AS (
    SELECT
      d.id AS deal_id,
      c.id AS contact_id,
      ROW_NUMBER() OVER (
        PARTITION BY d.id
        ORDER BY public.crm_deal_stage_level(
          public.map_contact_stage_to_deal_stage(c.pipeline_stage)
        ) DESC,
          GREATEST(c.stage_updated_at, c.last_incoming_email_at) DESC NULLS LAST,
          c.id
      ) AS contact_rank
    FROM public.deals d
    JOIN public.company_contacts cc
      ON cc.organization_id = d.organization_id
     AND cc.company_id = d.company_id
    JOIN public.contacts c
      ON c.id = cc.contact_id
     AND c.organization_id = cc.organization_id
    WHERE (p_organization_id IS NULL OR d.organization_id = p_organization_id)
      AND d.closed_at IS NULL
      AND public.map_contact_stage_to_deal_stage(c.pipeline_stage) IN (
        'LEAD', 'MEETING_REQUESTED', 'MEETING_BOOKED',
        'PRESENTATION', 'NEGOTIATION', 'AGREEMENT'
      )
  )
  UPDATE public.deals d
  SET primary_contact_id = ranked_contacts.contact_id
  FROM ranked_contacts
  WHERE ranked_contacts.deal_id = d.id
    AND ranked_contacts.contact_rank = 1
    AND d.primary_contact_id IS DISTINCT FROM ranked_contacts.contact_id;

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
