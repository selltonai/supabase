-- Reverses 501: drops the user pairs, field maps and budget tables, the new columns, the tombstone triggers and the
-- new functions; restores 482's crm_insert_companies, crm_update_companies and crm_update_contacts (no owner), and
-- the issue and job kind checks of 482 and 480 (rows of the new kinds are deleted first).
SET LOCAL lock_timeout = '10s';

DROP TRIGGER IF EXISTS trg_crm_tombstone_company_links ON public.companies;
DROP TRIGGER IF EXISTS trg_crm_tombstone_contact_links ON public.contacts;
DROP TRIGGER IF EXISTS trg_crm_tombstone_deal_links ON public.deals;
DROP FUNCTION IF EXISTS public.crm_tombstone_links();

DROP FUNCTION IF EXISTS public.crm_confirm_proposed_pairs(text, uuid, text);
DROP FUNCTION IF EXISTS public.crm_set_user_pair(text, uuid, text, text, text);
DROP FUNCTION IF EXISTS public.crm_apply_owner_pair(text, uuid, text, text);
DROP FUNCTION IF EXISTS public.crm_clear_owner_pair(text, uuid, text);
DROP FUNCTION IF EXISTS public.crm_set_field_maps(text, uuid, text, jsonb, text);
DROP FUNCTION IF EXISTS public.crm_connect(text, text, text, text, jsonb, text);
DROP FUNCTION IF EXISTS public.crm_set_connection_secret(text, uuid, text, timestamptz);
DROP FUNCTION IF EXISTS public.crm_set_connection_settings(text, uuid, jsonb);
DROP FUNCTION IF EXISTS public.crm_connection_admin_keys();
DROP FUNCTION IF EXISTS public.crm_set_connection_paused(text, uuid, boolean);
DROP FUNCTION IF EXISTS public.crm_disconnect(text, uuid, text);
DROP FUNCTION IF EXISTS public.crm_clear_connection_secret(text, uuid);
DROP FUNCTION IF EXISTS public.crm_set_remote_metadata(text, uuid, jsonb);
DROP FUNCTION IF EXISTS public.crm_sync_issue_counts(text, uuid);
DROP FUNCTION IF EXISTS public.crm_sync_issue_page(text, uuid, text, bigint, integer);
DROP FUNCTION IF EXISTS public.crm_budget_spend(text, uuid, date, integer, integer, integer, jsonb);
DROP FUNCTION IF EXISTS public.crm_connection_of(text, uuid);

DROP TABLE IF EXISTS public.crm_user_pairs;
DROP TABLE IF EXISTS public.crm_field_maps;
DROP TABLE IF EXISTS public.crm_api_budget;

DROP INDEX IF EXISTS public.idx_crm_external_ids_connection_owner;
ALTER TABLE public.crm_external_ids
  DROP COLUMN IF EXISTS remote_owner_id,
  DROP COLUMN IF EXISTS owner_frozen_at,
  DROP COLUMN IF EXISTS tombstoned_at,
  DROP COLUMN IF EXISTS archived_remote_at;
ALTER TABLE public.crm_connections
  DROP COLUMN IF EXISTS remote_metadata,
  DROP COLUMN IF EXISTS metadata_read_at;

DROP INDEX IF EXISTS public.idx_crm_sync_issues_open_kind;
DELETE FROM public.crm_sync_issues WHERE kind NOT IN (
  'skipped', 'duplicate_in_source', 'name_collision', 'rename_not_applied', 'email_change_not_applied',
  'company_not_found');
ALTER TABLE public.crm_sync_issues DROP CONSTRAINT IF EXISTS crm_sync_issues_kind_check;
ALTER TABLE public.crm_sync_issues ADD CONSTRAINT crm_sync_issues_kind_check CHECK (kind IN (
    'skipped', 'duplicate_in_source', 'name_collision', 'rename_not_applied', 'email_change_not_applied',
    'company_not_found'));
ALTER TABLE public.crm_sync_issues DROP COLUMN IF EXISTS resolved_at;

DELETE FROM public.crm_jobs WHERE kind = 'sync_metadata';
ALTER TABLE public.crm_jobs DROP CONSTRAINT IF EXISTS crm_jobs_kind_check;
ALTER TABLE public.crm_jobs ADD CONSTRAINT crm_jobs_kind_check CHECK (kind IN (
    'sync_run', 'sync_push', 'webhook_process', 'csv_import', 'csv_export', 'deal_file_read', 'mailbox_send', 'purge',
    'followup_pass', 'deal_record_summary', 'lessons', 'account_care'));

-- 482's three resolver functions, unchanged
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
                                  blocked_by_icp, icp_score, updated_at)
    VALUES (p_organization_id, v_name, NULLIF(r->>'website', ''), NULLIF(r->>'linkedin_url', ''),
            NULLIF(r->>'location', ''), 'imported', false,
            jsonb_build_object('total_score', 100, 'tier', 'A', 'skipped', true, 'source', 'crm_import',
                               'calculated_at', now()),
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
         updated_at = now()
    FROM jsonb_array_elements(p_rows) AS r(v)
   WHERE c.id = (r.v->>'id')::uuid
     AND c.organization_id = p_organization_id;
  GET DIAGNOSTICS v_count = ROW_COUNT;
  RETURN jsonb_build_object('updated', v_count);
END;
$$;

CREATE OR REPLACE FUNCTION public.crm_update_contacts(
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
    RAISE EXCEPTION 'crm_update_contacts: rows must be an array of at most 1000' USING ERRCODE = '22023';
  END IF;

  UPDATE public.contacts ct
     -- name is never written (a 'name' key is ignored); first and last name only fill an empty field
     SET firstname = CASE WHEN NULLIF(btrim(ct.firstname), '') IS NULL
                          THEN COALESCE(NULLIF(btrim(r.v->>'firstname'), ''), ct.firstname) ELSE ct.firstname END,
         lastname = CASE WHEN NULLIF(btrim(ct.lastname), '') IS NULL
                         THEN COALESCE(NULLIF(btrim(r.v->>'lastname'), ''), ct.lastname) ELSE ct.lastname END,
         email = CASE WHEN r.v ? 'email' AND NULLIF(btrim(r.v->>'email'), '') IS NOT NULL
                      THEN lower(btrim(r.v->>'email')) ELSE ct.email END,
         linkedin_url = CASE WHEN r.v ? 'linkedin_url' THEN NULLIF(r.v->>'linkedin_url', '') ELSE ct.linkedin_url END,
         phone = CASE WHEN r.v ? 'phone' THEN NULLIF(r.v->>'phone', '') ELSE ct.phone END,
         headline = CASE WHEN r.v ? 'headline' THEN NULLIF(r.v->>'headline', '') ELSE ct.headline END,
         do_not_contact = ct.do_not_contact OR COALESCE((r.v->>'do_not_contact')::boolean, false),
         updated_at = now()
    FROM jsonb_array_elements(p_rows) AS r(v)
   WHERE ct.id = (r.v->>'id')::uuid
     AND ct.organization_id = p_organization_id;
  GET DIAGNOSTICS v_count = ROW_COUNT;
  RETURN jsonb_build_object('updated', v_count);
END;
$$;

DROP FUNCTION IF EXISTS public.crm_member_or_null(text, text);
