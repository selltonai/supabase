-- ============================================================
-- Migration: 556_crm-names-follow-the-source (stage: next-release/556; the number may need a bump at merge)
-- Date:      2026-12-17
-- Status:    Lane C, PR C1 (build 4 of PLAN_CRM_TWO_WAY_SIGNALS_AND_SYNC_2026_12_16.md, D48 to D55; Borce 2026-12-16
--            "Pipedrive wins on names", plan confirmed 2026-12-17).
-- Purpose:   A rename in an outside CRM reaches Sellton. Both update functions take a row key `follow_names` (true):
--            - crm_update_companies: the row's `name` is written, trimmed, unless it is blank or another company of the
--              workspace holds it (the name key of 482's crm_match_companies, so case and spacing count as the same);
--              such a row keeps its name and its id is answered in `refused_names` [id]. Row by row after the other
--              fields: two rows of one call that want one name, the first wins; a unique hit in between is refused too.
--            - crm_update_contacts: name, first and last name are written when not blank; a blank one clears nothing.
--            Without `follow_names` both functions are what they were (521's and 507's bodies): a `name` key is
--            ignored, first and last name only fill an empty field. The resolver sends it only for an outside CRM
--            after the first match (a CSV file never), so callers and contract tests of today are unchanged.
--            Deals are untouched (they follow the CRM already).
--            Build 6 (D60): crm_import_company_no_keys, the companies of one import with no website and no LinkedIn
--            page (plays match those by name only). A new function beside 521's numbers, whose answer is unchanged.
-- Rollback:  rollback/556_crm-names-follow-the-source.rollback.sql (521's and 507's bodies, the new function dropped).
--            Not lossy: names written stay.
-- ============================================================
SET LOCAL lock_timeout = '10s';

-- 1. Companies: 521's function plus the name of a follow_names row ------------------------------------------------------
CREATE OR REPLACE FUNCTION public.crm_update_companies(
  p_organization_id text,
  p_rows            jsonb
) RETURNS jsonb
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = public, pg_temp
AS $$
DECLARE
  v_count   integer;
  v_row     jsonb;
  v_name    text;
  v_rows    integer;
  v_refused jsonb := '[]'::jsonb;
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

  -- 556 (build 4, D48 to D52): the name of a row sent with follow_names. Never blank; never a name another company of
  -- the workspace holds (482's name key, the resolver's normalize_name), that row's id is answered in refused_names
  -- (the key only when there is one, so the answer of a call without names is as before) and its name stays. Row by
  -- row: two rows of one call may want one name, the first wins.
  FOR v_row IN SELECT e.v FROM jsonb_array_elements(p_rows) AS e(v)
                WHERE e.v ? 'follow_names' AND COALESCE((e.v->>'follow_names')::boolean, false)
                  AND NULLIF(btrim(e.v->>'name'), '') IS NOT NULL LOOP
    v_name := btrim(v_row->>'name');
    IF EXISTS (SELECT 1 FROM public.companies o
                WHERE o.organization_id = p_organization_id AND o.id <> (v_row->>'id')::uuid
                  AND lower(btrim(btrim(regexp_replace(o.name, '\s+', ' ', 'g')), '.,;:')) = lower(btrim(btrim(regexp_replace(v_name, '\s+', ' ', 'g')), '.,;:'))) THEN
      v_refused := v_refused || to_jsonb(v_row->>'id');
      CONTINUE;
    END IF;
    BEGIN
      UPDATE public.companies c SET name = v_name, updated_at = now()
       WHERE c.id = (v_row->>'id')::uuid AND c.organization_id = p_organization_id
         AND c.name IS DISTINCT FROM v_name;
      GET DIAGNOSTICS v_rows = ROW_COUNT;
    EXCEPTION
      WHEN unique_violation THEN
        v_refused := v_refused || to_jsonb(v_row->>'id');
    END;
  END LOOP;
  IF jsonb_array_length(v_refused) > 0 THEN
    RETURN jsonb_build_object('updated', v_count, 'refused_names', v_refused);
  END IF;
  RETURN jsonb_build_object('updated', v_count);
END;
$$;

-- 2. Contacts: 507's function with name, first and last name following on follow_names --------------------------------
CREATE OR REPLACE FUNCTION public.crm_update_contacts(
  p_organization_id text,
  p_rows            jsonb
) RETURNS jsonb
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = public, pg_temp
AS $$
DECLARE
  v         jsonb;
  v_whole   jsonb;
  v_count   integer := 0;
  v_rows    integer;
  v_gone    text[];
  v_left    text[];
  v_column  text;
  v_fault   text;
  v_taken   jsonb := '[]'::jsonb;
  v_refused jsonb := '[]'::jsonb;
BEGIN
  IF p_rows IS NULL OR jsonb_typeof(p_rows) <> 'array' OR jsonb_array_length(p_rows) > 1000 THEN
    RAISE EXCEPTION 'crm_update_contacts: rows must be an array of at most 1000' USING ERRCODE = '22023';
  END IF;

  FOR v_whole IN SELECT value FROM jsonb_array_elements(p_rows) LOOP
    v := v_whole;
    v_gone := '{}'::text[];
    v_fault := NULL;
    FOR i IN 1..3 LOOP
      BEGIN
        UPDATE public.contacts ct
           -- without follow_names a 'name' key is ignored and first and last name only fill an empty field (482); with
           -- follow_names (556, build 4, D51) name, first and last name follow the source, a blank one clears nothing
           SET name = CASE WHEN COALESCE((v->>'follow_names')::boolean, false) AND NULLIF(btrim(v->>'name'), '') IS NOT NULL
                           THEN btrim(v->>'name') ELSE ct.name END,
               firstname = CASE WHEN COALESCE((v->>'follow_names')::boolean, false) AND NULLIF(btrim(v->>'firstname'), '') IS NOT NULL
                                THEN btrim(v->>'firstname')
                                WHEN NULLIF(btrim(ct.firstname), '') IS NULL
                                THEN COALESCE(NULLIF(btrim(v->>'firstname'), ''), ct.firstname) ELSE ct.firstname END,
               lastname = CASE WHEN COALESCE((v->>'follow_names')::boolean, false) AND NULLIF(btrim(v->>'lastname'), '') IS NOT NULL
                               THEN btrim(v->>'lastname')
                               WHEN NULLIF(btrim(ct.lastname), '') IS NULL
                               THEN COALESCE(NULLIF(btrim(v->>'lastname'), ''), ct.lastname) ELSE ct.lastname END,
               email = CASE WHEN v ? 'email' AND NULLIF(btrim(v->>'email'), '') IS NOT NULL
                            THEN lower(btrim(v->>'email')) ELSE ct.email END,
               linkedin_url = CASE WHEN v ? 'linkedin_url' THEN NULLIF(v->>'linkedin_url', '') ELSE ct.linkedin_url END,
               phone = CASE WHEN v ? 'phone' THEN NULLIF(v->>'phone', '') ELSE ct.phone END,
               headline = CASE WHEN v ? 'headline' THEN NULLIF(v->>'headline', '') ELSE ct.headline END,
               do_not_contact = ct.do_not_contact OR COALESCE((v->>'do_not_contact')::boolean, false),
               -- D31: an owner only fills an empty one
               assigned_to_user_id = CASE WHEN ct.assigned_to_user_id IS NULL
                                          THEN public.crm_member_or_null(p_organization_id, v->>'assigned_to_user_id')
                                          ELSE ct.assigned_to_user_id END,
               updated_at = now()
         WHERE ct.id = (v->>'id')::uuid
           AND ct.organization_id = p_organization_id;
        GET DIAGNOSTICS v_rows = ROW_COUNT;
        v_count := v_count + v_rows;
        IF cardinality(v_gone) > 0 THEN
          v_taken := v_taken || jsonb_build_object('row', v_whole, 'columns', to_jsonb(v_gone));
        END IF;
        EXIT;
      EXCEPTION
        WHEN unique_violation THEN
          IF NOT (v ? 'email' OR v ? 'linkedin_url') THEN
            v_fault := SQLSTATE;
            EXIT;
          END IF;
          -- the one another contact has; when neither is found now (written in between), both
          IF v ? 'email' AND EXISTS (SELECT 1 FROM public.contacts o
               WHERE o.organization_id = p_organization_id AND o.id <> (v->>'id')::uuid AND o.canonical_contact_id IS NULL
                 AND o.email IS NOT NULL AND o.email <> '' AND lower(o.email) = lower(btrim(v->>'email'))) THEN
            v := v - 'email'; v_gone := v_gone || 'email'::text;
          ELSIF v ? 'linkedin_url' AND EXISTS (SELECT 1 FROM public.contacts o
               WHERE o.organization_id = p_organization_id AND o.id <> (v->>'id')::uuid AND o.canonical_contact_id IS NULL
                 AND o.linkedin_url_canonical = sellton.normalize_linkedin_url(v->>'linkedin_url')) THEN
            v := v - 'linkedin_url'; v_gone := v_gone || 'linkedin_url'::text;
          ELSE
            v_gone := v_gone || ARRAY(SELECT k FROM unnest(ARRAY['email', 'linkedin_url']) k WHERE v ? k);
            v := v - ARRAY['email', 'linkedin_url']::text[];
          END IF;
        WHEN serialization_failure OR deadlock_detected OR lock_not_available OR query_canceled THEN
          RAISE;
        WHEN OTHERS THEN
          v_fault := SQLSTATE;
          EXIT;
      END;
    END LOOP;
    IF v_fault IS NOT NULL THEN
      v_fault := 'refused:' || v_fault;
      BEGIN
        IF COALESCE((v_whole->>'do_not_contact')::boolean, false) THEN
          UPDATE public.contacts ct SET do_not_contact = true, updated_at = now()
           WHERE ct.id::text = v_whole->>'id' AND ct.organization_id = p_organization_id
             AND ct.do_not_contact IS DISTINCT FROM true;
        END IF;
      EXCEPTION
        WHEN serialization_failure OR deadlock_detected OR lock_not_available OR query_canceled THEN
          RAISE;
        WHEN OTHERS THEN
          v_fault := v_fault || ':opt_out';
      END;
      v_refused := v_refused || jsonb_build_object('id', v_whole->>'id', 'columns', '[]'::jsonb, 'reason', v_fault);
    END IF;
  END LOOP;

  FOR v IN SELECT value FROM jsonb_array_elements(v_taken) LOOP
    v_whole := v->'row';
    v_left := '{}'::text[];
    FOR v_column IN SELECT jsonb_array_elements_text(v->'columns') LOOP
      BEGIN
        UPDATE public.contacts ct
           -- as above: a blank email keeps what is there, a blank LinkedIn address is none
           SET email = CASE WHEN v_column = 'email' AND NULLIF(btrim(v_whole->>'email'), '') IS NOT NULL
                            THEN lower(btrim(v_whole->>'email')) ELSE ct.email END,
               linkedin_url = CASE WHEN v_column = 'linkedin_url' AND v_whole ? 'linkedin_url'
                                   THEN NULLIF(v_whole->>'linkedin_url', '') ELSE ct.linkedin_url END
         WHERE ct.id = (v_whole->>'id')::uuid AND ct.organization_id = p_organization_id;
      EXCEPTION
        WHEN serialization_failure OR deadlock_detected OR lock_not_available OR query_canceled THEN
          RAISE;
        WHEN OTHERS THEN
          v_left := v_left || v_column;
      END;
    END LOOP;
    IF cardinality(v_left) > 0 THEN
      v_refused := v_refused || jsonb_build_object('id', v_whole->>'id', 'columns', to_jsonb(v_left), 'reason', 'taken');
    END IF;
  END LOOP;
  RETURN jsonb_build_object('updated', v_count, 'refused', v_refused);
END;
$$;

-- 3. Build 6 (D60): the companies of one import with no website and no LinkedIn page ------------------------------------
-- Each company of the import once (521's crm_import_company_states: the import's records through their links). Blank counts
-- as none. A plain count for the import's page; another person's import or one of another workspace raises as 521 does.
CREATE OR REPLACE FUNCTION public.crm_import_company_no_keys(p_organization_id text, p_import_id uuid)
RETURNS integer
LANGUAGE sql
STABLE
SECURITY DEFINER
SET search_path = public, pg_temp
AS $$
  SELECT count(*)::integer
    FROM public.crm_import_company_states(p_organization_id, p_import_id) AS s
    JOIN public.companies c ON c.id = s.company_id AND c.organization_id = p_organization_id
   WHERE NULLIF(btrim(c.website), '') IS NULL AND NULLIF(btrim(c.linkedin_url), '') IS NULL
$$;

REVOKE ALL ON FUNCTION public.crm_import_company_no_keys(text, uuid) FROM PUBLIC, anon, authenticated;
GRANT EXECUTE ON FUNCTION public.crm_import_company_no_keys(text, uuid) TO service_role;
