-- Reverses 556: puts back 521's crm_update_companies and 507's crm_update_contacts exactly as they define them. Grants
-- are 482's and are not touched by either; 556's crm_import_company_no_keys is dropped. Not lossy: names written while
-- 556 was in place stay.
SET LOCAL lock_timeout = '10s';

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
           -- name is never written (a 'name' key is ignored); first and last name only fill an empty field
           SET firstname = CASE WHEN NULLIF(btrim(ct.firstname), '') IS NULL
                                THEN COALESCE(NULLIF(btrim(v->>'firstname'), ''), ct.firstname) ELSE ct.firstname END,
               lastname = CASE WHEN NULLIF(btrim(ct.lastname), '') IS NULL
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

DROP FUNCTION IF EXISTS public.crm_import_company_no_keys(text, uuid);
