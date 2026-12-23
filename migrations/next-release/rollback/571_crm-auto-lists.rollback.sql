-- Rollback of 571_crm-auto-lists: the CRM lists go (their member rows with them, ON DELETE CASCADE); no company, person or
-- other list is touched. The switch list_everything leaves crm_switch_default (557's list); a stored entry of it in
-- crm_connections.settings stays and is read by nothing.
SET LOCAL lock_timeout = '10s';

DROP TRIGGER IF EXISTS trg_crm_all_list_follow_connection ON public.crm_connections;
DROP TRIGGER IF EXISTS trg_crm_all_list_deleted ON public.crm_lists;
DROP TRIGGER IF EXISTS trg_crm_drop_import_list ON public.crm_imports;
DROP TRIGGER IF EXISTS trg_crm_list_members_crm_only ON public.crm_list_members;

DELETE FROM public.crm_list_members WHERE source = 'crm';
DELETE FROM public.crm_lists WHERE source = 'crm';

DROP FUNCTION IF EXISTS public.crm_list_copy(text, uuid, text, text);
DROP FUNCTION IF EXISTS public.crm_all_list_deleted();
DROP FUNCTION IF EXISTS public.crm_drop_import_list();
DROP FUNCTION IF EXISTS public.crm_import_list_make(text, uuid);
DROP FUNCTION IF EXISTS public.crm_all_list_refresh(text, uuid);
DROP FUNCTION IF EXISTS public.crm_auto_list_apply(text, uuid, uuid[], uuid[], uuid[], uuid[]);
DROP FUNCTION IF EXISTS public.crm_list_members_crm_only();
DROP FUNCTION IF EXISTS public.crm_all_list_follow_connection();

-- crm_list_delete_batch and crm_list_delete_preview as 400 made them (571 added one early return for a CRM list).
CREATE OR REPLACE FUNCTION public.crm_list_delete_batch(
  p_organization_id text,
  p_list_id uuid,
  p_limit integer
)
RETURNS jsonb
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = public, pg_temp
AS $$
DECLARE
  v_companies uuid[] := '{}';
  v_contacts uuid[] := '{}';
  v_deleted_companies integer := 0;
  v_deleted_contacts integer := 0;
  v_journeys integer := 0;
  v_actions integer := 0;
  v_drafts integer := 0;
  v_tasks integer := 0;
BEGIN
  IF NULLIF(btrim(p_organization_id), '') IS NULL OR p_list_id IS NULL THEN
    RAISE EXCEPTION 'Organization and list are required' USING ERRCODE = '22023';
  END IF;
  IF p_limit IS NULL OR p_limit < 1 OR p_limit > 1000 THEN
    RAISE EXCEPTION 'Batch limit must be between 1 and 1000' USING ERRCODE = '22023';
  END IF;

  IF NOT EXISTS (
    SELECT 1 FROM public.crm_lists WHERE id = p_list_id AND organization_id = p_organization_id
  ) THEN
    RETURN jsonb_build_object('list_found', false, 'deleted_companies', 0, 'deleted_contacts', 0);
  END IF;

  -- The list's companies: owned by it, or extracted from one of its rows.
  SELECT coalesce(array_agg(s.id), '{}')
  INTO v_companies
  FROM (
    SELECT u.id
    FROM (
      SELECT c.id
      FROM public.companies c
      WHERE c.organization_id = p_organization_id
        AND c.crm_list_id = p_list_id::text
      UNION
      SELECT r.extracted_company_id
      FROM public.crm_raw_records r
      WHERE r.list_id = p_list_id
        AND r.organization_id = p_organization_id
        AND r.extracted_company_id IS NOT NULL
    ) u
    JOIN public.companies c2 ON c2.id = u.id AND c2.organization_id = p_organization_id
    ORDER BY u.id
    LIMIT p_limit
  ) s;

  IF cardinality(v_companies) > 0 THEN
    -- People at these companies or extracted with them, who belong to no company outside this batch.
    SELECT coalesce(array_agg(DISTINCT p.contact_id), '{}')
    INTO v_contacts
    FROM (
      SELECT cc.contact_id
      FROM public.company_contacts cc
      WHERE cc.organization_id = p_organization_id
        AND cc.company_id = ANY (v_companies)
      UNION
      SELECT r.extracted_person_id
      FROM public.crm_raw_records r
      WHERE r.list_id = p_list_id
        AND r.organization_id = p_organization_id
        AND r.extracted_person_id IS NOT NULL
        AND r.extracted_company_id = ANY (v_companies)
    ) p
    WHERE NOT EXISTS (
      SELECT 1
      FROM public.company_contacts other
      WHERE other.contact_id = p.contact_id
        AND NOT (other.company_id = ANY (v_companies))
    );
  ELSE
    -- No company left: the list's people that belong to no company.
    SELECT coalesce(array_agg(s.contact_id), '{}')
    INTO v_contacts
    FROM (
      SELECT DISTINCT r.extracted_person_id AS contact_id
      FROM public.crm_raw_records r
      WHERE r.list_id = p_list_id
        AND r.organization_id = p_organization_id
        AND r.extracted_person_id IS NOT NULL
        AND NOT EXISTS (
          SELECT 1 FROM public.company_contacts cc WHERE cc.contact_id = r.extracted_person_id
        )
      ORDER BY 1
      LIMIT p_limit
    ) s;
  END IF;

  IF cardinality(v_companies) = 0 AND cardinality(v_contacts) = 0 THEN
    RETURN jsonb_build_object('list_found', true, 'deleted_companies', 0, 'deleted_contacts', 0);
  END IF;

  -- LinkedIn journeys and their open actions have no foreign key to contacts: end them here.
  IF cardinality(v_contacts) > 0 THEN
    UPDATE public.campaign_sequence_actions a
    SET status = 'cancelled',
        updated_at = now(),
        metadata = coalesce(a.metadata, '{}'::jsonb) || jsonb_build_object('cancel_reason', 'contact_deleted')
    FROM public.campaign_contacts j
    WHERE a.campaign_contact_id = j.id
      AND j.organization_id = p_organization_id
      AND j.contact_id = ANY (v_contacts)
      AND a.status IN ('pending', 'ready_for_review', 'approved');
    GET DIAGNOSTICS v_actions = ROW_COUNT;

    UPDATE public.campaign_contacts j
    SET journey_state = 'cancelled',
        next_action_at = NULL,
        updated_at = now(),
        state_metadata = coalesce(j.state_metadata, '{}'::jsonb)
          || jsonb_build_object('cancel_reason', 'contact_deleted', 'cancelled_at', now())
    WHERE j.organization_id = p_organization_id
      AND j.contact_id = ANY (v_contacts)
      AND j.journey_state NOT IN ('completed', 'cancelled', 'failed', 'declined');
    GET DIAGNOSTICS v_journeys = ROW_COUNT;

    UPDATE public.reply_drafts d
    SET status = 'rejected',
        updated_at = now()
    WHERE d.organization_id = p_organization_id
      AND d.status = 'draft'
      AND d.contact_id = ANY (v_contacts);
    GET DIAGNOSTICS v_drafts = ROW_COUNT;
  END IF;

  -- Open tasks would otherwise stay pending with company_id / contact_id set to NULL.
  -- Calls are left to their own trigger and to delete_crm_deal, which cancel them on deletion.
  UPDATE public.tasks t
  SET status = 'cancelled'::public.task_status,
      updated_at = now(),
      metadata = coalesce(t.metadata, '{}'::jsonb) || jsonb_build_object(
        'cancelled_reason', CASE WHEN t.company_id = ANY (v_companies) THEN 'company_deleted' ELSE 'contact_deleted' END,
        'cancelled_by', 'crm_list_delete',
        'crm_list_id', p_list_id,
        'cancelled_at', now()
      )
  WHERE t.organization_id = p_organization_id
    AND (t.company_id = ANY (v_companies) OR t.contact_id = ANY (v_contacts))
    AND t.task_type IS DISTINCT FROM 'call'::public.task_type
    AND t.status IN (
      'pending'::public.task_status,
      'in_progress'::public.task_status,
      'scheduled'::public.task_status,
      'in_review'::public.task_status
    );
  GET DIAGNOSTICS v_tasks = ROW_COUNT;

  IF cardinality(v_contacts) > 0 THEN
    DELETE FROM public.contacts
    WHERE organization_id = p_organization_id
      AND id = ANY (v_contacts);
    GET DIAGNOSTICS v_deleted_contacts = ROW_COUNT;
  END IF;

  IF cardinality(v_companies) > 0 THEN
    DELETE FROM public.companies
    WHERE organization_id = p_organization_id
      AND id = ANY (v_companies);
    GET DIAGNOSTICS v_deleted_companies = ROW_COUNT;
  END IF;

  RETURN jsonb_build_object(
    'list_found', true,
    'deleted_companies', v_deleted_companies,
    'deleted_contacts', v_deleted_contacts,
    'cancelled_journeys', v_journeys,
    'cancelled_actions', v_actions,
    'rejected_drafts', v_drafts,
    'cancelled_tasks', v_tasks
  );
END;
$$;

COMMENT ON FUNCTION public.crm_list_delete_batch(text, uuid, integer) IS
  'KAN-334: one transaction of a CRM list delete. Called by the Modal job delete_crm_list until it returns 0 deleted. Never deletes outside the list.';

CREATE OR REPLACE FUNCTION public.crm_list_delete_preview(
  p_organization_id text,
  p_list_id uuid
)
RETURNS jsonb
LANGUAGE plpgsql
STABLE
SECURITY DEFINER
SET search_path = public, pg_temp
AS $$
DECLARE
  v_result jsonb;
BEGIN
  IF NULLIF(btrim(p_organization_id), '') IS NULL OR p_list_id IS NULL THEN
    RAISE EXCEPTION 'Organization and list are required' USING ERRCODE = '22023';
  END IF;

  IF NOT EXISTS (
    SELECT 1 FROM public.crm_lists WHERE id = p_list_id AND organization_id = p_organization_id
  ) THEN
    RETURN jsonb_build_object('list_found', false);
  END IF;

  WITH list_companies AS (
    SELECT c.id
    FROM public.companies c
    WHERE c.organization_id = p_organization_id
      AND c.crm_list_id = p_list_id::text
    UNION
    SELECT r.extracted_company_id
    FROM public.crm_raw_records r
    JOIN public.companies c ON c.id = r.extracted_company_id AND c.organization_id = p_organization_id
    WHERE r.list_id = p_list_id
      AND r.organization_id = p_organization_id
  ),
  candidate_contacts AS (
    SELECT cc.contact_id
    FROM public.company_contacts cc
    JOIN list_companies lc ON lc.id = cc.company_id
    WHERE cc.organization_id = p_organization_id
    UNION
    SELECT r.extracted_person_id
    FROM public.crm_raw_records r
    WHERE r.list_id = p_list_id
      AND r.organization_id = p_organization_id
      AND r.extracted_person_id IS NOT NULL
  ),
  list_contacts AS (
    SELECT p.contact_id
    FROM candidate_contacts p
    WHERE NOT EXISTS (
      SELECT 1
      FROM public.company_contacts other
      WHERE other.contact_id = p.contact_id
        AND other.company_id NOT IN (SELECT id FROM list_companies)
    )
  )
  SELECT jsonb_build_object(
    'list_found', true,
    'companies', (SELECT count(*) FROM list_companies),
    'contacts', (SELECT count(*) FROM list_contacts),
    'companies_in_campaigns', (
      SELECT count(DISTINCT cc.company_id)
      FROM public.campaign_companies cc
      JOIN public.campaigns cp ON cp.id = cc.campaign_id
      WHERE cc.organization_id = p_organization_id
        AND cc.company_id IN (SELECT id FROM list_companies)
        AND cp.status::text IN ('draft', 'active', 'paused', 'discovery_completed')
    ),
    'companies_with_deals', (
      SELECT count(DISTINCT d.company_id)
      FROM public.deals d
      WHERE d.organization_id = p_organization_id
        AND d.company_id IN (SELECT id FROM list_companies)
    ),
    'contacts_in_sequences', (
      SELECT count(DISTINCT j.contact_id)
      FROM public.campaign_contacts j
      WHERE j.organization_id = p_organization_id
        AND j.contact_id IN (SELECT contact_id FROM list_contacts)
        AND j.journey_state NOT IN ('completed', 'cancelled', 'failed', 'declined')
    )
  )
  INTO v_result;

  RETURN v_result;
END;
$$;

COMMENT ON FUNCTION public.crm_list_delete_preview(text, uuid) IS
  'KAN-334: counts for the CRM list delete confirmation (companies, people, companies in live campaigns, companies with deals, people in sequences).';

CREATE OR REPLACE FUNCTION public.crm_switch_default(p_name text)
RETURNS boolean
LANGUAGE sql
IMMUTABLE
AS $$
  SELECT CASE p_name
    WHEN 'watch_companies'   THEN false
    WHEN 'push_signals'      THEN false
    WHEN 'push_touches'      THEN false
    WHEN 'push_tasks'        THEN true
    WHEN 'push_deal_changes' THEN true
    WHEN 'push_record_edits' THEN true
    WHEN 'push_fill_blanks'  THEN true
    WHEN 'push_person_notes' THEN true
    WHEN 'push_pipeline'     THEN true
    WHEN 'apply_names'       THEN true
  END
$$;

ALTER TABLE public.crm_list_members DROP CONSTRAINT IF EXISTS crm_list_members_source_check;
ALTER TABLE public.crm_list_members ADD CONSTRAINT crm_list_members_source_check
  CHECK (source = ANY (ARRAY['manual'::text, 'campaign_selection'::text, 'play'::text]));

DROP INDEX IF EXISTS public.idx_crm_lists_auto_kind;
DROP INDEX IF EXISTS public.idx_crm_lists_one_per_remote_list;
DROP INDEX IF EXISTS public.idx_crm_lists_one_all_per_connection;

ALTER TABLE public.crm_lists DROP CONSTRAINT IF EXISTS crm_lists_sync_error_check;
ALTER TABLE public.crm_lists DROP CONSTRAINT IF EXISTS crm_lists_remote_list_id_check;
ALTER TABLE public.crm_lists DROP CONSTRAINT IF EXISTS crm_lists_remote_kind_check;
ALTER TABLE public.crm_lists DROP CONSTRAINT IF EXISTS crm_lists_crm_kind_check;
ALTER TABLE public.crm_lists DROP CONSTRAINT IF EXISTS crm_lists_auto_kind_check;
ALTER TABLE public.crm_lists DROP CONSTRAINT IF EXISTS crm_lists_source_check;
ALTER TABLE public.crm_lists ADD CONSTRAINT crm_lists_source_check
  CHECK (source = ANY (ARRAY['csv_import'::text, 'manual'::text, 'campaign_output'::text]));

ALTER TABLE public.crm_lists
  DROP COLUMN IF EXISTS frozen_at,
  DROP COLUMN IF EXISTS sync_error,
  DROP COLUMN IF EXISTS synced_at,
  DROP COLUMN IF EXISTS auto_kind,
  DROP COLUMN IF EXISTS remote_kind,
  DROP COLUMN IF EXISTS remote_list_id,
  DROP COLUMN IF EXISTS connection_id;
