-- ============================================================
-- Migration: 521_crm-import-company-data
-- Date:      2026-12-03
-- Purpose:   PLAN_CRM_IMPORT_DATA_OFFERS_REPORTS_2026_12_03.md, E1, E2, E6 to E13 (confirmed by Borce 2026-12-03).
--            1. companies.brought_fields: which of the fields of 2 an import or a connector set, with the md5 of its value.
--            2. crm_insert_companies and crm_update_companies (501's bodies) also write description, industries,
--               employee_count, size, founded_year and logo, and the marks. A field that holds a value is written over
--               only when it still holds exactly what an import or a connector set (E12).
--            3. company_work_queue (520) takes two more sources, crm_import and crm_sync, and keeps when a lookup of an
--               import or a sync touched its company, and what it filled. crm_queue_company_lookups queues the empty companies of one run (E2, E6).
--            4. crm_import_company_data and crm_import_company_page: the numbers and the companies of one import.
--            5. crm_undo_delete (519's body): a company that only its own lookup touched since is still untouched. An
--               undo takes the import's waiting lookups off the queue. crm_outbox_sweep (508's body): the same company is no
--               change of Sellton's. What AI Ark filled is never sent to a customer's CRM (Modal store.push_companies).
--            6. Two more issue kinds: value_kept, value_not_read.
-- Projects:  selltonai-database/supabase (owner); selltonai-modal (crm_connect, company_work, the play's AI Ark writes);
--            selltonai (the import's page).
-- Contract:  Additive. No signature changes, no value of any existing row changes. Vendor neutral. docs/CONTRACT_CRM.md 9.19.
-- Depends:   501, 506, 508, 518, 519, 520.
-- Rollback:  rollback/521_crm-import-company-data.rollback.sql
-- ============================================================

SET LOCAL lock_timeout = '10s';

-- 1. The marks ----------------------------------------------------------------------------------------------------------
-- The column itself is added at the end (section 7), so that companies is locked for the shortest time.

-- What a row of the two write functions says of the fields 521 adds; a value that is none is NULL. Cut again here: the
-- description is text from outside (E13), a logo only an https address.
CREATE OR REPLACE FUNCTION public.crm_company_details(
  p_row jsonb,
  OUT description text, OUT industries text[], OUT employee_count integer, OUT size text, OUT founded_year integer, OUT logo text
)
LANGUAGE sql
IMMUTABLE
AS $$
  SELECT NULLIF(btrim(left(p_row->>'description', 2000)), ''),
         CASE WHEN jsonb_typeof(p_row->'industries') = 'array' THEN
           (SELECT array_agg(left(btrim(i.name), 100) ORDER BY i.place)
              FROM jsonb_array_elements_text(p_row->'industries') WITH ORDINALITY AS i(name, place)
             WHERE NULLIF(btrim(i.name), '') IS NOT NULL AND i.place <= 20) END,
         CASE WHEN p_row->>'employee_count' ~ '^[0-9]{1,9}$' THEN (p_row->>'employee_count')::integer END,
         NULLIF(btrim(left(p_row->>'size', 50)), ''),
         CASE WHEN p_row->>'founded_year' ~ '^[0-9]{4}$' THEN (p_row->>'founded_year')::integer END,
         CASE WHEN p_row->>'logo' ~ '^https://[^[:space:]]+$' AND length(p_row->>'logo') <= 2000 THEN p_row->>'logo' END;
$$;

-- May an import or a connector write this field: it is blank, or it still holds what one of them set.
CREATE OR REPLACE FUNCTION public.crm_may_bring(p_marks jsonb, p_field text, p_held text)
RETURNS boolean
LANGUAGE sql
IMMUTABLE
AS $$ SELECT COALESCE(NULLIF(btrim(p_held), '') IS NULL OR p_marks->>p_field = md5(p_held), false) $$;

-- Empty (E2): no description, no industry, and no size and no number of employees.
CREATE OR REPLACE FUNCTION public.crm_company_is_empty(p_company public.companies)
RETURNS boolean
LANGUAGE sql
STABLE
AS $$
  SELECT NULLIF(btrim(p_company.description), '') IS NULL
     AND NULLIF(btrim(array_to_string(p_company.industries, '')), '') IS NULL
     AND NULLIF(btrim(p_company.size), '') IS NULL
     AND p_company.employee_count IS NULL
$$;

-- What a lookup may ask by (company_details_fetch.lookup_identifier): a LinkedIn company page, or a website that is not
-- LinkedIn's own. A name alone is never asked.
CREATE OR REPLACE FUNCTION public.crm_company_has_address(p_company public.companies)
RETURNS boolean
LANGUAGE sql
STABLE
AS $$
  SELECT COALESCE(p_company.linkedin_url ~* 'linkedin\.com/company/[^/?#[:space:]]', false)
      OR COALESCE(p_company.domain <> '' AND p_company.domain !~ '(^|\.)linkedin\.com$', false)
$$;

-- 2. The two write functions --------------------------------------------------------------------------------------------
-- 501's body, with the new fields and the marks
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
  d       record;
  v_none  record;   -- what a row that brings none of it says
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

  SELECT * INTO v_none FROM public.crm_company_details('{}'::jsonb);
  FOR r IN SELECT value FROM jsonb_array_elements(p_rows) LOOP
    v_name := NULLIF(btrim(r->>'name'), '');
    IF v_name IS NULL THEN
      RAISE EXCEPTION 'crm_insert_companies: a company needs a name' USING ERRCODE = '22023';
    END IF;
    v_id := NULL;
    IF r ?| ARRAY['description', 'industries', 'employee_count', 'size', 'founded_year', 'logo'] THEN
      SELECT * INTO d FROM public.crm_company_details(r);
    ELSE
      d := v_none;
    END IF;
    INSERT INTO public.companies (organization_id, name, website, linkedin_url, location, processing_status,
                                  blocked_by_icp, icp_score, assigned_to_user_id, updated_at,
                                  description, industries, employee_count, size, founded_year, logo, brought_fields)
    VALUES (p_organization_id, v_name, NULLIF(r->>'website', ''), NULLIF(r->>'linkedin_url', ''),
            NULLIF(r->>'location', ''), 'imported', false,
            jsonb_build_object('total_score', 100, 'tier', 'A', 'skipped', true, 'source', 'crm_import',
                               'calculated_at', now()),
            public.crm_member_or_null(p_organization_id, r->>'assigned_to_user_id'),
            now(), d.description, d.industries, d.employee_count, d.size, d.founded_year, d.logo,
            NULLIF(jsonb_strip_nulls(jsonb_build_object(
              'description', md5(d.description),
              'industries', md5(array_to_string(d.industries, chr(31))), 'employee_count', md5(d.employee_count::text),
              'size', md5(d.size), 'founded_year', md5(d.founded_year::text), 'logo', md5(d.logo))), '{}'::jsonb))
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

-- 501's body, with the new fields and their marks. Website, LinkedIn address, location and owner are written as before, unmarked.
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

  -- asked of the row as it is when it is written: a field a person types at this moment is not written over
  UPDATE public.companies c
     SET website = CASE WHEN r.v ? 'website' THEN NULLIF(r.v->>'website', '') ELSE c.website END,
         linkedin_url = CASE WHEN r.v ? 'linkedin_url' THEN NULLIF(r.v->>'linkedin_url', '') ELSE c.linkedin_url END,
         location = CASE WHEN r.v ? 'location' THEN NULLIF(r.v->>'location', '') ELSE c.location END,
         -- D31: an owner only fills an empty one
         assigned_to_user_id = CASE WHEN c.assigned_to_user_id IS NULL
                                    THEN public.crm_member_or_null(p_organization_id, r.v->>'assigned_to_user_id')
                                    ELSE c.assigned_to_user_id END,
         description = CASE WHEN r.description IS NOT NULL AND public.crm_may_bring(c.brought_fields, 'description', c.description)
                            THEN r.description ELSE c.description END,
         industries = CASE WHEN r.industries IS NOT NULL
                             AND public.crm_may_bring(c.brought_fields, 'industries', array_to_string(c.industries, chr(31)))
                           THEN r.industries ELSE c.industries END,
         employee_count = CASE WHEN r.employee_count IS NOT NULL
                                 AND public.crm_may_bring(c.brought_fields, 'employee_count', c.employee_count::text)
                               THEN r.employee_count ELSE c.employee_count END,
         size = CASE WHEN r.size IS NOT NULL AND public.crm_may_bring(c.brought_fields, 'size', c.size) THEN r.size ELSE c.size END,
         founded_year = CASE WHEN r.founded_year IS NOT NULL
                               AND public.crm_may_bring(c.brought_fields, 'founded_year', c.founded_year::text)
                             THEN r.founded_year ELSE c.founded_year END,
         logo = CASE WHEN r.logo IS NOT NULL AND public.crm_may_bring(c.brought_fields, 'logo', c.logo) THEN r.logo ELSE c.logo END,
         brought_fields = NULLIF(COALESCE(c.brought_fields, '{}'::jsonb) || jsonb_strip_nulls(jsonb_build_object(
           'description', CASE WHEN public.crm_may_bring(c.brought_fields, 'description', c.description) THEN md5(r.description) END,
           'industries', CASE WHEN public.crm_may_bring(c.brought_fields, 'industries', array_to_string(c.industries, chr(31)))
                              THEN md5(array_to_string(r.industries, chr(31))) END,
           'employee_count', CASE WHEN public.crm_may_bring(c.brought_fields, 'employee_count', c.employee_count::text)
                                  THEN md5(r.employee_count::text) END,
           'size', CASE WHEN public.crm_may_bring(c.brought_fields, 'size', c.size) THEN md5(r.size) END,
           'founded_year', CASE WHEN public.crm_may_bring(c.brought_fields, 'founded_year', c.founded_year::text)
                                THEN md5(r.founded_year::text) END,
           'logo', CASE WHEN public.crm_may_bring(c.brought_fields, 'logo', c.logo) THEN md5(r.logo) END)), '{}'::jsonb),
         updated_at = now()
    FROM (SELECT e.v, d.description, d.industries, d.employee_count, d.size, d.founded_year, d.logo
            FROM jsonb_array_elements(p_rows) AS e(v) CROSS JOIN LATERAL public.crm_company_details(e.v) AS d) AS r
   WHERE c.id = (r.v->>'id')::uuid
     AND c.organization_id = p_organization_id;
  GET DIAGNOSTICS v_count = ROW_COUNT;
  RETURN jsonb_build_object('updated', v_count);
END;
$$;

-- 3. The lookups --------------------------------------------------------------------------------------------------------
-- 520's queue: two more sources. Paid research stays what it was, the tick of a list upload (its own check).
ALTER TABLE public.company_work_queue DROP CONSTRAINT IF EXISTS company_work_queue_source_check;
ALTER TABLE public.company_work_queue ADD CONSTRAINT company_work_queue_source_check
  CHECK (source IN ('added_by_hand', 'list_upload', 'crm_import', 'crm_sync'));
ALTER TABLE public.company_work_queue
  ADD COLUMN IF NOT EXISTS company_before timestamptz,
  ADD COLUMN IF NOT EXISTS company_after timestamptz,
  ADD COLUMN IF NOT EXISTS company_filled jsonb;
COMMENT ON COLUMN public.company_work_queue.company_after IS
  '521: companies.updated_at right after the lookup of an import or a sync saved what it found, company_before the one right before. A company whose only touch was this one is untouched for an undo and for crm_outbox_sweep.';
COMMENT ON COLUMN public.company_work_queue.company_filled IS
  '521: the fields this lookup filled, each with the md5 of the value, written before the save. A field that still holds it is never sent to a CRM.';

-- The empty companies of one run (E2, E6): details only, never research. A page of the run's records, or of the companies
-- it and the webhooks made (p_created_only: a later sync looks up only new ones); call again with next_after until it is NULL. Repeating it
-- adds nothing. One lookup per domain: not when a company of that domain in the workspace waits for one or had one.
CREATE OR REPLACE FUNCTION public.crm_queue_company_lookups(
  p_organization_id text,
  p_run_id          uuid,
  p_requested_by    text,
  p_created_only    boolean DEFAULT false,
  p_after           bigint DEFAULT 0,
  p_limit           integer DEFAULT 5000
) RETURNS jsonb
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = public, pg_temp
AS $$
DECLARE
  v_run     public.crm_sync_runs;
  v_import  public.crm_imports;
  v_limit   integer := LEAST(GREATEST(COALESCE(p_limit, 5000), 1), 5000);
  v_ids     uuid[];
  v_last    bigint;
  v_rows    integer;
  v_queued  integer := 0;
BEGIN
  SELECT r.* INTO v_run FROM public.crm_sync_runs r WHERE r.id = p_run_id AND r.organization_id = p_organization_id;
  IF v_run.id IS NULL THEN
    RAISE EXCEPTION 'crm_queue_company_lookups: no such run' USING ERRCODE = 'P0002';
  END IF;
  SELECT i.* INTO v_import FROM public.crm_imports i
   WHERE i.run_id = v_run.id AND i.organization_id = p_organization_id AND i.kind = 'import'
   ORDER BY i.created_at DESC LIMIT 1;
  IF v_import.status IN ('undoing', 'undone') THEN
    RETURN jsonb_build_object('queued', 0, 'next_after', NULL);
  END IF;

  IF COALESCE(p_created_only, false) THEN
    SELECT array_agg(DISTINCT x.sellton_id), max(x.id), count(*) INTO v_ids, v_last, v_rows FROM (
      SELECT e.id, e.sellton_id FROM public.crm_external_ids e
       WHERE (e.created_run_id = v_run.id
              -- what the connection's webhooks made since: their job asks for nothing, the next poll does
              OR e.created_run_id IN (SELECT w.id FROM public.crm_sync_runs w WHERE w.connection_id = v_run.connection_id
                                         AND w.mode = 'webhook' AND w.started_at > now() - interval '2 days'))
         AND e.organization_id = p_organization_id AND e.object = 'company'
         AND e.tombstoned_at IS NULL AND e.id > COALESCE(p_after, 0)
       ORDER BY e.id LIMIT v_limit) x;
  ELSE
    SELECT array_agg(DISTINCT e.sellton_id), max(x.id), count(*) INTO v_ids, v_last, v_rows FROM (
      SELECT s.id, s.remote_id FROM public.crm_sync_records s
       WHERE s.run_id = v_run.id AND s.object = 'company' AND s.id > COALESCE(p_after, 0)
       ORDER BY s.id LIMIT v_limit) x
      LEFT JOIN public.crm_external_ids e ON e.connection_id = v_run.connection_id AND e.object = 'company'
        AND e.remote_id = x.remote_id AND e.organization_id = p_organization_id AND e.tombstoned_at IS NULL;
  END IF;

  -- two runs at the same moment never ask for one domain twice
  PERFORM pg_advisory_xact_lock(hashtextextended('crm_queue_company_lookups:' || p_organization_id, 0));
  WITH had AS MATERIALIZED (
    -- what the workspace asked already: open, done, or failed (under this very import; for a later sync under any)
    SELECT q.company_id, o.domain FROM public.company_work_queue q JOIN public.companies o ON o.id = q.company_id
     WHERE q.organization_id = p_organization_id AND q.kind = 'details'
       AND (q.status <> 'failed' OR p_created_only OR q.source_id = COALESCE(v_import.id, v_run.id))
  ), empty AS MATERIALIZED (
    -- a website that is LinkedIn's own says nothing of the domain
    SELECT c.id, c.organization_id, c.created_at, CASE WHEN c.domain !~ '(^|\.)linkedin\.com$' THEN c.domain END AS domain
      FROM public.companies c
     WHERE c.id = ANY (COALESCE(v_ids, '{}')) AND c.organization_id = p_organization_id
       AND public.crm_company_is_empty(c) AND public.crm_company_has_address(c)
       AND NULLIF(btrim(c.ai_ark_company_id), '') IS NULL
  ), wanted AS (
    SELECT DISTINCT ON (COALESCE(e.domain, e.id::text)) e.id, e.organization_id
      FROM empty e
     -- NOT IN: hashed whatever the planner thinks of the sizes
     WHERE e.id NOT IN (SELECT h.company_id FROM had h)
       AND (e.domain IS NULL OR e.domain NOT IN (SELECT h.domain FROM had h WHERE h.domain IS NOT NULL))
     ORDER BY COALESCE(e.domain, e.id::text), e.created_at, e.id
  )
  INSERT INTO public.company_work_queue (organization_id, company_id, kind, source, source_id, requested_by)
  SELECT w.organization_id, w.id, 'details', CASE WHEN v_import.id IS NULL THEN 'crm_sync' ELSE 'crm_import' END,
         COALESCE(v_import.id, v_run.id), COALESCE(NULLIF(left(btrim(p_requested_by), 200), ''), 'crm')
    FROM wanted w
  ON CONFLICT DO NOTHING;
  GET DIAGNOSTICS v_queued = ROW_COUNT;

  RETURN jsonb_build_object('queued', v_queued, 'next_after', CASE WHEN v_rows >= v_limit THEN v_last END);
END;
$$;

-- 4. The companies of one import ----------------------------------------------------------------------------------------
-- Each company once, with one state:
--   queued (a lookup waits or runs), filled (empty at the import, its lookup filled it), have_data, and for an empty one with
--   no lookup ahead: nothing_found, lookup_failed, no_address (no website and no LinkedIn page), not_asked (never queued:
--   another company of its domain was, or the queueing did not get to it).
CREATE OR REPLACE FUNCTION public.crm_import_company_states(p_organization_id text, p_import_id uuid)
RETURNS TABLE (company_id uuid, created boolean, state text, waits_for_limit boolean)
LANGUAGE plpgsql
STABLE
SECURITY DEFINER
SET search_path = public, pg_temp
AS $$
DECLARE
  v_import public.crm_imports;
  v_connection uuid;
BEGIN
  SELECT i.* INTO v_import FROM public.crm_imports i
   WHERE i.id = p_import_id AND i.organization_id = p_organization_id AND i.kind = 'import';
  IF v_import.id IS NULL THEN
    RAISE EXCEPTION 'crm_import_company_states: no such import' USING ERRCODE = 'P0002', DETAIL = 'import_not_found';
  END IF;
  SELECT r.connection_id INTO v_connection FROM public.crm_sync_runs r WHERE r.id = v_import.run_id;
  RETURN QUERY
  WITH mine AS MATERIALIZED (
    SELECT e.sellton_id AS id, bool_or(e.created_run_id IS NOT DISTINCT FROM v_import.run_id) AS made
      FROM (SELECT DISTINCT s.remote_id FROM public.crm_sync_records s WHERE s.run_id = v_import.run_id AND s.object = 'company') x
      JOIN public.crm_external_ids e ON e.connection_id = v_connection AND e.object = 'company' AND e.remote_id = x.remote_id
     WHERE e.organization_id = p_organization_id AND e.tombstoned_at IS NULL
     GROUP BY e.sellton_id
  ), work AS MATERIALIZED (
    SELECT q.company_id AS id, bool_or(q.status IN ('waiting', 'running')) AS open,
           bool_or(q.status = 'waiting' AND q.blocked_since IS NOT NULL) AS blocked,
           bool_or(q.status = 'done') AS done, COALESCE(bool_or(q.status = 'done' AND q.source_id = v_import.id), false) AS done_here,
           bool_or(q.status = 'failed') AS failed
      FROM public.company_work_queue q
     WHERE q.organization_id = p_organization_id AND q.kind = 'details'
     GROUP BY q.company_id
  )
  SELECT c.id, m.made,
         CASE WHEN w.open THEN 'queued'
              WHEN NOT public.crm_company_is_empty(c) THEN CASE WHEN w.done_here THEN 'filled' ELSE 'have_data' END
              WHEN w.done OR NULLIF(btrim(c.ai_ark_company_id), '') IS NOT NULL THEN 'nothing_found'
              WHEN w.failed THEN 'lookup_failed'
              WHEN NOT public.crm_company_has_address(c) THEN 'no_address'
              ELSE 'not_asked' END,
         COALESCE(w.blocked, false)
    FROM mine m
    JOIN public.companies c ON c.id = m.id AND c.organization_id = p_organization_id
    LEFT JOIN work w ON w.id = c.id;
END;
$$;

-- The numbers for the import's page, read live. `cannot_be_looked_up` is the sum of the three that follow it.
CREATE OR REPLACE FUNCTION public.crm_import_company_data(p_organization_id text, p_import_id uuid)
RETURNS jsonb
LANGUAGE sql
STABLE
SECURITY DEFINER
SET search_path = public, pg_temp
AS $$
  SELECT jsonb_build_object(
    'companies', count(*),
    'have_data', count(*) FILTER (WHERE s.state = 'have_data'),
    'queued', count(*) FILTER (WHERE s.state = 'queued'),
    'waiting_for_limit', count(*) FILTER (WHERE s.state = 'queued' AND s.waits_for_limit),
    'filled', count(*) FILTER (WHERE s.state = 'filled'),
    'cannot_be_looked_up', count(*) FILTER (WHERE s.state IN ('no_address', 'nothing_found', 'lookup_failed')),
    'no_address', count(*) FILTER (WHERE s.state = 'no_address'),
    'nothing_found', count(*) FILTER (WHERE s.state = 'nothing_found'),
    'lookup_failed', count(*) FILTER (WHERE s.state = 'lookup_failed'),
    'not_asked', count(*) FILTER (WHERE s.state = 'not_asked'))
    FROM public.crm_import_company_states(p_organization_id, p_import_id) AS s
$$;

-- The companies themselves, in the order of their ids (for "reach them", "watch for signals", "add to a list").
CREATE OR REPLACE FUNCTION public.crm_import_company_page(
  p_organization_id text, p_import_id uuid, p_state text DEFAULT NULL, p_after uuid DEFAULT NULL, p_limit integer DEFAULT 500
) RETURNS TABLE (company_id uuid, name text, website text, domain text, linkedin_url text, created boolean, state text)
LANGUAGE sql
STABLE
SECURITY DEFINER
SET search_path = public, pg_temp
AS $$
  SELECT c.id, c.name, c.website, c.domain, c.linkedin_url, s.created, s.state
    FROM public.crm_import_company_states(p_organization_id, p_import_id) AS s
    JOIN public.companies c ON c.id = s.company_id
   WHERE (p_state IS NULL OR s.state = p_state) AND (p_after IS NULL OR c.id > p_after)
   ORDER BY c.id
   LIMIT LEAST(GREATEST(COALESCE(p_limit, 500), 1), 1000)
$$;

-- 5. The undo -----------------------------------------------------------------------------------------------------------
-- 519's body, with one more way to be untouched: the only touch since was the lookup of an import
CREATE OR REPLACE FUNCTION public.crm_undo_delete(p_import public.crm_imports, p_object text, p_ids uuid[])
RETURNS uuid[]
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = public, pg_temp
AS $$
DECLARE
  v_table text := CASE p_object WHEN 'deal' THEN 'deals' WHEN 'person' THEN 'contacts' ELSE 'companies' END;
  v_task text := CASE p_object WHEN 'deal' THEN 'deal_id' WHEN 'person' THEN 'contact_id' ELSE 'company_id' END;
  v_lookup text := CASE WHEN p_object IN ('deal', 'person') THEN '' ELSE
      'OR EXISTS (SELECT 1 FROM public.company_work_queue q
                   WHERE q.company_id = r.id AND q.kind = ''details'' AND q.source = ''crm_import''
                     AND q.company_after = r.updated_at AND q.company_before <= mine.since)' END;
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
       WHERE r.id = mine.sellton_id AND r.id = ANY ($6) AND r.organization_id = $3 AND (r.updated_at <= mine.since %s)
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
    SELECT ARRAY_AGG(id) FROM gone', v_table, v_lookup, v_task, v_uses)
    INTO v_gone USING p_import.restarts, p_import.finished_at, p_import.organization_id, p_object, p_import.run_id, p_ids,
          p_import.file_sha256;
  RETURN COALESCE(v_gone, '{}');
END;
$$;

-- 508's body, with the one condition
CREATE OR REPLACE FUNCTION public.crm_outbox_sweep(
  p_organization_id text,
  p_connection_id   uuid,
  p_limit           integer DEFAULT 1000
) RETURNS jsonb
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = public, pg_temp
AS $$
DECLARE
  v_conn public.crm_connections := public.crm_connection_of(p_organization_id, p_connection_id);
  v_limit integer := LEAST(GREATEST(COALESCE(p_limit, 1000), 1), 1000);
  v_rows jsonb;
BEGIN
  IF v_conn.status <> 'active' OR NOT public.crm_provider_is_crm(v_conn.provider) THEN
    RETURN jsonb_build_object('added', 0, 'dropped', 0, 'job_queued', false);
  END IF;
  WITH opted AS (
    SELECT x.sellton_id, min(x.id) AS at
      FROM public.crm_external_ids x
      JOIN public.contacts ct ON ct.id = x.sellton_id AND ct.organization_id = p_organization_id
     WHERE x.connection_id = p_connection_id AND x.organization_id = p_organization_id AND x.object = 'person'
       AND x.tombstoned_at IS NULL AND x.remote_deleted_at IS NULL AND x.opt_out_pushed_at IS NULL
       AND (ct.do_not_contact OR ct.unsubscribed_at IS NOT NULL)
       -- D34: only when the admin named the remote's field
       AND EXISTS (SELECT 1 FROM public.crm_field_maps f
                    WHERE f.connection_id = p_connection_id AND f.object = 'person' AND f.map_kind = 'do_not_contact'
                      AND f.remote_key IS NOT NULL)
       AND NOT EXISTS (SELECT 1 FROM public.crm_sync_outbox o
                        WHERE o.connection_id = p_connection_id AND o.object = 'person' AND o.sellton_id = x.sellton_id
                          AND (o.status IN ('waiting', 'in_flight')
                               OR (o.status = 'failed' AND o.finished_at > now() - interval '1 day')
                               OR (o.status = 'done' AND o.finished_at > now() - interval '1 day'
                                   AND o.finished_at >= GREATEST(ct.updated_at, x.updated_at))))
     GROUP BY x.sellton_id
     ORDER BY min(x.id)
     LIMIT (v_limit + 1) / 2
  ), changed AS (
    SELECT x.object, x.sellton_id, min(r.updated_at) AS updated_at
      FROM public.crm_external_ids x
      JOIN LATERAL (
        SELECT d.updated_at FROM public.deals d
         WHERE x.object = 'deal' AND d.id = x.sellton_id AND d.organization_id = p_organization_id
        UNION ALL
        SELECT c.updated_at FROM public.companies c
         WHERE x.object = 'company' AND c.id = x.sellton_id AND c.organization_id = p_organization_id
        UNION ALL
        SELECT ct.updated_at FROM public.contacts ct
         WHERE x.object = 'person' AND ct.id = x.sellton_id AND ct.organization_id = p_organization_id
      ) r ON true
     WHERE x.connection_id = p_connection_id AND x.organization_id = p_organization_id
       AND x.object IN ('deal', 'company', 'person')
       AND x.tombstoned_at IS NULL AND x.remote_deleted_at IS NULL
       AND r.updated_at > GREATEST(x.created_at, COALESCE(x.last_pulled_at, x.created_at),
                                   COALESCE(x.last_pushed_at, x.created_at)) + interval '1 minute'
       -- 521: what a lookup filled is not the customer's: a company nobody else touched is no change of Sellton's
       AND NOT (x.object = 'company' AND EXISTS (
             SELECT 1 FROM public.company_work_queue q
              WHERE q.company_id = x.sellton_id AND q.kind = 'details' AND q.company_after = r.updated_at
                AND q.company_before <= GREATEST(x.created_at, COALESCE(x.last_pulled_at, x.created_at),
                                                 COALESCE(x.last_pushed_at, x.created_at)) + interval '1 minute'))
       AND NOT EXISTS (SELECT 1 FROM public.crm_sync_outbox o
                        WHERE o.connection_id = p_connection_id AND o.object = x.object
                          AND o.sellton_id = x.sellton_id
                          AND (o.status IN ('waiting', 'in_flight')
                               OR (o.status = 'failed' AND o.finished_at >= r.updated_at)))
     GROUP BY x.object, x.sellton_id
     ORDER BY min(r.updated_at)
     LIMIT v_limit
  ), unlinked AS (
    -- D21: a deal made in Sellton (by a person or by a reply) in the connection's push pipeline, not yet linked
    SELECT 'deal'::text AS object, d.id AS sellton_id, d.created_at
      FROM public.deals d
     WHERE d.organization_id = p_organization_id
       AND d.pipeline_id::text = v_conn.settings->>'push_pipeline_id'
       AND d.source_kind IS DISTINCT FROM 'crm_sync'
       AND d.created_at > v_conn.created_at
       AND NOT EXISTS (SELECT 1 FROM public.crm_external_ids x
                        WHERE x.organization_id = p_organization_id AND x.object = 'deal' AND x.sellton_id = d.id
                          AND x.connection_id = p_connection_id)
       AND NOT EXISTS (SELECT 1 FROM public.crm_sync_outbox o
                        WHERE o.connection_id = p_connection_id AND o.object = 'deal' AND o.sellton_id = d.id
                          AND (o.status IN ('waiting', 'in_flight')
                               -- 508: what it waited for is linked since: once more
                               OR (o.status = 'failed' AND NOT (o.error_code = 'create_not_certain' AND EXISTS (
                                     SELECT 1 FROM public.crm_external_ids x
                                      WHERE x.connection_id = p_connection_id AND x.organization_id = p_organization_id
                                        AND ((x.object = 'person' AND x.sellton_id = d.primary_contact_id)
                                             OR (x.object = 'company' AND x.sellton_id = d.company_id))
                                        AND x.tombstoned_at IS NULL AND x.remote_deleted_at IS NULL
                                        AND x.created_at > o.finished_at)))))
     ORDER BY d.created_at
     LIMIT v_limit
  ), queued AS (
    SELECT 0 AS part, row_number() OVER (ORDER BY op.at) AS n, 'person'::text AS object, op.sellton_id,
           'update'::text AS operation
      FROM opted op
    UNION ALL
    SELECT 1, row_number() OVER (ORDER BY ch.updated_at), ch.object, ch.sellton_id, 'update' FROM changed ch
     WHERE NOT (ch.object = 'person' AND ch.sellton_id IN (SELECT op.sellton_id FROM opted op))
    UNION ALL
    SELECT 1, row_number() OVER (ORDER BY u.created_at), u.object, u.sellton_id, 'create' FROM unlinked u
  )
  SELECT COALESCE(jsonb_agg(z.row), '[]'::jsonb) INTO v_rows FROM (
    SELECT jsonb_build_object('object', q.object, 'sellton_id', q.sellton_id, 'operation', q.operation) AS row
      FROM queued q ORDER BY q.part, q.n, q.operation LIMIT v_limit
  ) z;
  IF jsonb_array_length(v_rows) = 0 THEN
    RETURN jsonb_build_object('added', 0, 'dropped', 0, 'job_queued', false);
  END IF;
  RETURN public.crm_outbox_add(p_organization_id, p_connection_id, v_rows);
END;
$$;

-- An import that is undone asks for nothing more. A lookup under way ends by itself.
CREATE OR REPLACE FUNCTION public.crm_drop_import_lookups()
RETURNS trigger
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = public, pg_temp
AS $$
BEGIN
  DELETE FROM public.company_work_queue q
   WHERE q.source_id = NEW.id AND q.source = 'crm_import' AND q.status = 'waiting';
  RETURN NULL;
END;
$$;
DROP TRIGGER IF EXISTS trg_crm_drop_import_lookups ON public.crm_imports;
CREATE TRIGGER trg_crm_drop_import_lookups
  AFTER UPDATE OF status ON public.crm_imports
  FOR EACH ROW WHEN (NEW.status IN ('undoing', 'undone') AND OLD.status IS DISTINCT FROM NEW.status)
  EXECUTE FUNCTION public.crm_drop_import_lookups();

-- 6. Issue kinds (501's list and two more). value_kept: a company that was there holds another value of the named field, it
--    was not replaced (E11). value_not_read: a value of the source that is none (E10), left out.
ALTER TABLE public.crm_sync_issues DROP CONSTRAINT IF EXISTS crm_sync_issues_kind_check;
ALTER TABLE public.crm_sync_issues ADD CONSTRAINT crm_sync_issues_kind_check CHECK (kind IN (
  'skipped', 'duplicate_in_source', 'name_collision', 'rename_not_applied', 'email_change_not_applied',
  'company_not_found', 'owner_not_paired', 'owner_differs', 'member_removed', 'push_failed', 'remote_deleted',
  'merged', 'reconcile_stopped', 'conflict', 'not_admin', 'value_unmapped', 'field_missing', 'value_kept', 'value_not_read'));

REVOKE ALL ON FUNCTION public.crm_company_details(jsonb) FROM PUBLIC, anon, authenticated;
REVOKE ALL ON FUNCTION public.crm_may_bring(jsonb, text, text) FROM PUBLIC, anon, authenticated;
REVOKE ALL ON FUNCTION public.crm_company_is_empty(public.companies) FROM PUBLIC, anon, authenticated;
REVOKE ALL ON FUNCTION public.crm_company_has_address(public.companies) FROM PUBLIC, anon, authenticated;
REVOKE ALL ON FUNCTION public.crm_queue_company_lookups(text, uuid, text, boolean, bigint, integer) FROM PUBLIC, anon, authenticated;
REVOKE ALL ON FUNCTION public.crm_import_company_states(text, uuid) FROM PUBLIC, anon, authenticated;
REVOKE ALL ON FUNCTION public.crm_import_company_data(text, uuid) FROM PUBLIC, anon, authenticated;
REVOKE ALL ON FUNCTION public.crm_import_company_page(text, uuid, text, uuid, integer) FROM PUBLIC, anon, authenticated;
REVOKE ALL ON FUNCTION public.crm_drop_import_lookups() FROM PUBLIC, anon, authenticated;
GRANT EXECUTE ON FUNCTION public.crm_company_is_empty(public.companies) TO service_role;
GRANT EXECUTE ON FUNCTION public.crm_company_has_address(public.companies) TO service_role;
GRANT EXECUTE ON FUNCTION public.crm_queue_company_lookups(text, uuid, text, boolean, bigint, integer) TO service_role;
GRANT EXECUTE ON FUNCTION public.crm_import_company_states(text, uuid) TO service_role;
GRANT EXECUTE ON FUNCTION public.crm_import_company_data(text, uuid) TO service_role;
GRANT EXECUTE ON FUNCTION public.crm_import_company_page(text, uuid, text, uuid, integer) TO service_role;

-- 7. The column of section 1. No rewrite and no default: companies is locked only from here to the commit.
ALTER TABLE public.companies ADD COLUMN IF NOT EXISTS brought_fields jsonb;
COMMENT ON COLUMN public.companies.brought_fields IS
  '521 (E8, E12): the fields an import or a connector set on this company, each with the md5 of the value it set; NULL = none. A play does not write over a field named here. A value that is not that md5 any more was changed by a person.';

-- Verify:
-- select count(*) from public.companies where brought_fields is not null;                     -> 0
-- select count(*) from public.company_work_queue where source in ('crm_import', 'crm_sync');  -> 0
