-- Reverses 521: 501's two write functions, 519's crm_undo_delete and 520's sources again. Roll back the app first, then Modal,
-- then this. Not recoverable: the marks (companies.brought_fields), the lookups of imports and syncs that wait, and the issue
-- lines of the two new kinds. What an import or a lookup filled stays. Afterwards an undo keeps a company its lookup filled.
SET LOCAL lock_timeout = '10s';

DROP TRIGGER IF EXISTS trg_crm_drop_import_lookups ON public.crm_imports;
DROP FUNCTION IF EXISTS public.crm_drop_import_lookups();
DROP FUNCTION IF EXISTS public.crm_import_company_page(text, uuid, text, uuid, integer);
DROP FUNCTION IF EXISTS public.crm_import_company_data(text, uuid);
DROP FUNCTION IF EXISTS public.crm_import_company_states(text, uuid);
DROP FUNCTION IF EXISTS public.crm_queue_company_lookups(text, uuid, text, boolean, bigint, integer);

CREATE OR REPLACE FUNCTION public.crm_insert_companies(
  p_organization_id text,
  p_rows            jsonb
) RETURNS TABLE (key text, id uuid, created boolean)
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = public, pg_temp
AS $$
DECLARE
  r       jsonb;
  v_id    uuid;
  v_name  text;
BEGIN
  IF p_organization_id IS NULL OR p_rows IS NULL OR jsonb_typeof(p_rows) <> 'array'
     OR jsonb_array_length(p_rows) > 1000 THEN
    RAISE EXCEPTION 'crm_insert_companies: workspace and an array of at most 1000 rows are required'
      USING ERRCODE = '22023';
  END IF;
  IF NOT EXISTS (SELECT 1 FROM public.organization o WHERE o.id = p_organization_id) THEN
    RAISE EXCEPTION 'crm_insert_companies: no such workspace' USING ERRCODE = 'P0002';
  END IF;

  FOR r IN SELECT value FROM jsonb_array_elements(p_rows) LOOP
    v_name := NULLIF(btrim(r->>'name'), '');
    IF v_name IS NULL THEN
      RAISE EXCEPTION 'crm_insert_companies: a company needs a name' USING ERRCODE = '22023';
    END IF;
    v_id := NULL;
    INSERT INTO public.companies (organization_id, name, website, linkedin_url, location, processing_status,
                                  blocked_by_icp, icp_score, assigned_to_user_id, updated_at)
    VALUES (p_organization_id, v_name, NULLIF(r->>'website', ''), NULLIF(r->>'linkedin_url', ''),
            NULLIF(r->>'location', ''), 'imported', false,
            jsonb_build_object('total_score', 100, 'tier', 'A', 'skipped', true, 'source', 'crm_import',
                               'calculated_at', now()),
            public.crm_member_or_null(p_organization_id, r->>'assigned_to_user_id'),
            now())
    ON CONFLICT (organization_id, name) DO NOTHING
    RETURNING companies.id INTO v_id;

    IF v_id IS NOT NULL THEN
      key := r->>'key'; id := v_id; created := true;
    ELSE
      key := r->>'key'; created := false;
      SELECT c.id INTO id FROM public.companies c WHERE c.organization_id = p_organization_id AND c.name = v_name;
    END IF;
    RETURN NEXT;
  END LOOP;
END;
$$;

CREATE OR REPLACE FUNCTION public.crm_update_companies(
  p_organization_id text,
  p_rows            jsonb
) RETURNS jsonb
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = public, pg_temp
AS $$
DECLARE
  v_count integer;
BEGIN
  IF p_rows IS NULL OR jsonb_typeof(p_rows) <> 'array' OR jsonb_array_length(p_rows) > 1000 THEN
    RAISE EXCEPTION 'crm_update_companies: rows must be an array of at most 1000' USING ERRCODE = '22023';
  END IF;

  UPDATE public.companies c
     SET website = CASE WHEN r.v ? 'website' THEN NULLIF(r.v->>'website', '') ELSE c.website END,
         linkedin_url = CASE WHEN r.v ? 'linkedin_url' THEN NULLIF(r.v->>'linkedin_url', '') ELSE c.linkedin_url END,
         location = CASE WHEN r.v ? 'location' THEN NULLIF(r.v->>'location', '') ELSE c.location END,
         -- D31: an owner only fills an empty one
         assigned_to_user_id = CASE WHEN c.assigned_to_user_id IS NULL
                                    THEN public.crm_member_or_null(p_organization_id, r.v->>'assigned_to_user_id')
                                    ELSE c.assigned_to_user_id END,
         updated_at = now()
    FROM jsonb_array_elements(p_rows) AS r(v)
   WHERE c.id = (r.v->>'id')::uuid
     AND c.organization_id = p_organization_id;
  GET DIAGNOSTICS v_count = ROW_COUNT;
  RETURN jsonb_build_object('updated', v_count);
END;
$$;

CREATE OR REPLACE FUNCTION public.crm_undo_delete(p_import public.crm_imports, p_object text, p_ids uuid[])
RETURNS uuid[]
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = public, pg_temp
AS $$
DECLARE
  v_table text := CASE p_object WHEN 'deal' THEN 'deals' WHEN 'person' THEN 'contacts' ELSE 'companies' END;
  v_task text := CASE p_object WHEN 'deal' THEN 'deal_id' WHEN 'person' THEN 'contact_id' ELSE 'company_id' END;
  v_uses text := CASE p_object
    WHEN 'deal' THEN
      'AND NOT EXISTS (SELECT 1 FROM public.deal_activities n WHERE n.deal_id = r.id AND n.activity_type = ''note'' AND n.actor = ''user'')
       AND NOT EXISTS (SELECT 1 FROM public.crm_import_repeats p JOIN public.crm_imports i ON i.id = p.import_id
                        WHERE p.deal_id = r.id AND i.run_id IS DISTINCT FROM $5 AND i.status NOT IN (''undoing'', ''undone'')
                          -- 519: the same bytes again say nothing new of the deal
                          AND (i.file_sha256 IS NULL OR i.file_sha256 IS DISTINCT FROM $7))'
    WHEN 'person' THEN
      'AND NOT EXISTS (SELECT 1 FROM public.campaign_contacts cc WHERE cc.contact_id = r.id)
       AND NOT EXISTS (SELECT 1 FROM public.deal_people dp WHERE dp.contact_id = r.id)
       AND NOT EXISTS (SELECT 1 FROM public.deals d WHERE d.primary_contact_id = r.id)
       AND NOT EXISTS (SELECT 1 FROM public.contact_notes n WHERE n.contact_id = r.id)
       AND NOT EXISTS (SELECT 1 FROM public.contact_activities n WHERE n.contact_id = r.id AND n.activity_type = ''note''
                         AND COALESCE(n.user_id, ''system'') NOT IN ('''', ''system''))'
    ELSE
      'AND NOT EXISTS (SELECT 1 FROM public.deals d WHERE d.company_id = r.id)
       AND NOT EXISTS (SELECT 1 FROM public.company_contacts cc WHERE cc.company_id = r.id)
       AND NOT EXISTS (SELECT 1 FROM public.campaign_companies cc WHERE cc.company_id = r.id)
       AND NOT EXISTS (SELECT 1 FROM public.company_activities n WHERE n.company_id = r.id AND n.activity_type = ''note_added''
                         AND COALESCE(n.created_by_user_id, ''system'') NOT IN ('''', ''system''))' END;
  v_gone uuid[];
BEGIN
  IF COALESCE(CARDINALITY(p_ids), 0) = 0 THEN
    RETURN '{}';
  END IF;
  EXECUTE FORMAT('
    WITH mine AS (
      SELECT e.sellton_id, MIN(public.crm_import_part_end($1, $2, e.created_at)) AS since FROM public.crm_external_ids e
       WHERE e.organization_id = $3 AND e.object = $4 AND e.created_run_id = $5 AND e.sellton_id = ANY ($6) GROUP BY e.sellton_id
    ), gone AS (
      DELETE FROM public.%I r USING mine
       WHERE r.id = mine.sellton_id AND r.id = ANY ($6) AND r.organization_id = $3 AND r.updated_at <= mine.since
         AND NOT EXISTS (
           SELECT 1 FROM public.crm_external_ids x
            WHERE x.organization_id = $3 AND x.object = $4 AND x.sellton_id = r.id AND x.tombstoned_at IS NULL
              AND x.created_run_id IS DISTINCT FROM $5
              -- a second row of this file for the same record has its own link, without a mark
              AND NOT EXISTS (SELECT 1 FROM public.crm_sync_records s WHERE s.connection_id = x.connection_id AND s.object = x.object
                                AND s.remote_id = x.remote_id AND s.run_id = $5))
         AND NOT EXISTS (SELECT 1 FROM public.tasks t WHERE t.%I = r.id
                           AND t.status::text IN (''pending'', ''in_progress'', ''scheduled'', ''in_review''))
         %s
      RETURNING r.id)
    SELECT ARRAY_AGG(id) FROM gone', v_table, v_task, v_uses)
    INTO v_gone USING p_import.restarts, p_import.finished_at, p_import.organization_id, p_object, p_import.run_id, p_ids,
          p_import.file_sha256;
  RETURN COALESCE(v_gone, '{}');
END;
$$;

DROP FUNCTION IF EXISTS public.crm_company_is_empty(public.companies);
DROP FUNCTION IF EXISTS public.crm_company_has_address(public.companies);
DROP FUNCTION IF EXISTS public.crm_may_bring(jsonb, text, text);
DROP FUNCTION IF EXISTS public.crm_company_details(jsonb);

DELETE FROM public.company_work_queue WHERE source IN ('crm_import', 'crm_sync');
ALTER TABLE public.company_work_queue DROP CONSTRAINT IF EXISTS company_work_queue_source_check;
ALTER TABLE public.company_work_queue ADD CONSTRAINT company_work_queue_source_check
  CHECK (source IN ('added_by_hand', 'list_upload'));
ALTER TABLE public.company_work_queue DROP COLUMN IF EXISTS company_before, DROP COLUMN IF EXISTS company_after;

DELETE FROM public.crm_sync_issues WHERE kind IN ('value_kept', 'value_not_read');
ALTER TABLE public.crm_sync_issues DROP CONSTRAINT IF EXISTS crm_sync_issues_kind_check;
ALTER TABLE public.crm_sync_issues ADD CONSTRAINT crm_sync_issues_kind_check CHECK (kind IN (
  'skipped', 'duplicate_in_source', 'name_collision', 'rename_not_applied', 'email_change_not_applied',
  'company_not_found', 'owner_not_paired', 'owner_differs', 'member_removed', 'push_failed', 'remote_deleted',
  'merged', 'reconcile_stopped', 'conflict', 'not_admin', 'value_unmapped', 'field_missing'));

ALTER TABLE public.companies DROP COLUMN IF EXISTS brought_fields;
