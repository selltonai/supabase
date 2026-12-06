-- ============================================================
-- Migration: 482_crm-staging-links-resolver
-- Date:      2026-12-01
-- Purpose:   PLAN_SELLTON_CRM_AND_CONNECTORS_A_TO_Z_2026_11_30 sections 7.2, 9.1, 9.7, tasks I-4 to I-6;
--            docs/CONTRACT_CRM.md section 9.0, 9.K-I.6, 9.1 and 9.2; decisions 1, 2 and 4 confirmed by Borce
--            2026-12-01 ("2. defaults").
--              1. crm_sync_records: each staged page as rows with normalised keys and a hash. The payload is cut by
--                 the purge job after 14 days, not at resolve (9.1 item 2).
--              2. crm_external_ids: remote id to Sellton id per connection and object; created_run_id marks what a
--                 run created (decision 2: the undo of a CSV import reads it). No tombstone column until the push
--                 (9.2 item 2).
--              3. crm_sync_issues: every skip and conflict, by kind.
--              4. crm_stage_page: a page and its cursor in one transaction (a forced stop resumes on the next page).
--              5. crm_match_companies, crm_match_contacts: the resolver's reads, one call per page each. Companies
--                 match on companies.domain (the generated column of 421) through idx_companies_domain_organization
--                 (9.2 item 1: no new index on companies); contacts on lower(email) and linkedin_url_canonical through
--                 the unique indexes of 273.
--              6. crm_insert_companies, crm_insert_contacts, crm_update_companies, crm_update_contacts,
--                 crm_link_company_contacts: the resolver's writes, one call per page each. An insert that meets a
--                 unique key (company name per workspace, contact email or LinkedIn URL) returns the existing row
--                 with created false. do_not_contact is only ever set to true, never cleared (D34). Neither a
--                 company nor a contact is renamed here: a contact's name is never changed and its first and last
--                 name are only filled where empty (DB review of #119, finding 4). crm_link_company_contacts sets
--                 app.crm_link_quiet to 'on' for its own insert (read by DB's 472 in 350's trigger), then back: an
--                 import never opens a deal (C44; DB review finding 1). New rows carry the same defaults the list import writes
--                 (selltonai-modal crm_service.py:2580-2621 for companies, :3140-3160 for contacts).
-- Projects:  selltonai-database/supabase (owner); selltonai-modal sellton_api/services/crm_connect/store.py
--            (SupabaseCrmStore), resolver.py and runner.py.
-- Contract:  Additive. Three new tables, eight new functions. Writes to companies, contacts and company_contacts only
--            through the functions, inside the caller's workspace.
-- Depends:   480, 481; public.companies (421: domain), public.contacts (273: linkedin_url_canonical, the unique
--            indexes, sellton.normalize_linkedin_url), public.company_contacts.
-- Rollback:  rollback/482_crm-staging-links-resolver.rollback.sql
-- ============================================================

SET LOCAL lock_timeout = '10s';

CREATE TABLE IF NOT EXISTS public.crm_sync_records (
  id              bigint GENERATED ALWAYS AS IDENTITY PRIMARY KEY,
  organization_id text NOT NULL REFERENCES public.organization(id) ON DELETE CASCADE,
  connection_id   uuid NOT NULL REFERENCES public.crm_connections(id) ON DELETE CASCADE,
  run_id          uuid NOT NULL REFERENCES public.crm_sync_runs(id) ON DELETE CASCADE,
  object          text NOT NULL,
  remote_id       text NOT NULL CHECK (length(remote_id) BETWEEN 1 AND 300),
  email_norm      text,
  domain_norm     text,
  linkedin_norm   text,
  raw_hash        text,
  payload         jsonb,
  resolved_at     timestamptz,
  outcome         text,
  skip_reason     text,
  created_at      timestamptz NOT NULL DEFAULT now(),
  CONSTRAINT crm_sync_records_object_check CHECK (object IN (
    'user', 'company', 'person', 'pipeline', 'stage', 'offer', 'deal', 'deal_line', 'note', 'activity', 'label',
    'close_reason')),
  CONSTRAINT crm_sync_records_outcome_check CHECK (
    outcome IS NULL OR outcome IN ('created', 'matched', 'updated', 'unchanged', 'skipped'))
);

COMMENT ON TABLE public.crm_sync_records IS
  'Staging (plan 7.2): each pulled page as rows. Resolved in id order; payload cut to keys and hash by the purge job after 14 days.';

-- the resolver's read of what is staged and not resolved
CREATE INDEX IF NOT EXISTS idx_crm_sync_records_unresolved
  ON public.crm_sync_records (run_id, object, id) WHERE resolved_at IS NULL;
CREATE INDEX IF NOT EXISTS idx_crm_sync_records_connection_remote
  ON public.crm_sync_records (connection_id, object, remote_id);
CREATE INDEX IF NOT EXISTS idx_crm_sync_records_connection_email
  ON public.crm_sync_records (connection_id, email_norm) WHERE email_norm IS NOT NULL;
CREATE INDEX IF NOT EXISTS idx_crm_sync_records_connection_domain
  ON public.crm_sync_records (connection_id, domain_norm) WHERE domain_norm IS NOT NULL;
CREATE INDEX IF NOT EXISTS idx_crm_sync_records_created
  ON public.crm_sync_records (created_at);

CREATE TABLE IF NOT EXISTS public.crm_external_ids (
  id                    bigint GENERATED ALWAYS AS IDENTITY PRIMARY KEY,
  organization_id       text NOT NULL REFERENCES public.organization(id) ON DELETE CASCADE,
  connection_id         uuid NOT NULL REFERENCES public.crm_connections(id) ON DELETE CASCADE,
  object                text NOT NULL,
  sellton_id            uuid NOT NULL,
  remote_id             text NOT NULL CHECK (length(remote_id) BETWEEN 1 AND 300),
  field_hash            text,
  last_pulled_at        timestamptz,
  last_pushed_at        timestamptz,
  remote_deleted_at     timestamptz,
  merged_into_remote_id text,
  created_run_id        uuid REFERENCES public.crm_sync_runs(id) ON DELETE SET NULL,
  created_at            timestamptz NOT NULL DEFAULT now(),
  updated_at            timestamptz NOT NULL DEFAULT now(),
  CONSTRAINT crm_external_ids_connection_object_remote_key UNIQUE (connection_id, object, remote_id),
  CONSTRAINT crm_external_ids_object_check CHECK (object IN (
    'user', 'company', 'person', 'pipeline', 'stage', 'offer', 'deal', 'deal_line', 'note', 'activity', 'label',
    'close_reason'))
);

COMMENT ON COLUMN public.crm_external_ids.field_hash IS
  'The canonical record''s hash at the last pull or push: equal = unchanged, nothing is written.';
COMMENT ON COLUMN public.crm_external_ids.created_run_id IS
  'Set only on the link of a Sellton record this run created (decision 2): the undo of an import deletes what its run created and nothing touched since.';

CREATE INDEX IF NOT EXISTS idx_crm_external_ids_org_object_sellton
  ON public.crm_external_ids (organization_id, object, sellton_id);
CREATE INDEX IF NOT EXISTS idx_crm_external_ids_created_run
  ON public.crm_external_ids (created_run_id) WHERE created_run_id IS NOT NULL;

CREATE TABLE IF NOT EXISTS public.crm_sync_issues (
  id              bigint GENERATED ALWAYS AS IDENTITY PRIMARY KEY,
  organization_id text NOT NULL REFERENCES public.organization(id) ON DELETE CASCADE,
  connection_id   uuid NOT NULL REFERENCES public.crm_connections(id) ON DELETE CASCADE,
  run_id          uuid REFERENCES public.crm_sync_runs(id) ON DELETE SET NULL,
  object          text NOT NULL,
  remote_id       text,
  kind            text NOT NULL,
  reason          text CHECK (reason IS NULL OR length(reason) <= 300),
  sellton_id      uuid,
  created_at      timestamptz NOT NULL DEFAULT now(),
  CONSTRAINT crm_sync_issues_object_check CHECK (object IN (
    'user', 'company', 'person', 'pipeline', 'stage', 'offer', 'deal', 'deal_line', 'note', 'activity', 'label',
    'close_reason')),
  CONSTRAINT crm_sync_issues_kind_check CHECK (kind IN (
    'skipped', 'duplicate_in_source', 'name_collision', 'rename_not_applied', 'email_change_not_applied',
    'company_not_found'))
);

COMMENT ON COLUMN public.crm_sync_issues.reason IS 'Codes and remote values only; the app words each kind (COPY.md).';

CREATE INDEX IF NOT EXISTS idx_crm_sync_issues_run_kind ON public.crm_sync_issues (run_id, kind);
CREATE INDEX IF NOT EXISTS idx_crm_sync_issues_connection_created
  ON public.crm_sync_issues (connection_id, created_at DESC);

REVOKE ALL ON TABLE public.crm_sync_records, public.crm_external_ids, public.crm_sync_issues FROM anon, authenticated;
GRANT ALL ON TABLE public.crm_sync_records, public.crm_external_ids, public.crm_sync_issues TO service_role;
ALTER TABLE public.crm_sync_records ENABLE ROW LEVEL SECURITY;
ALTER TABLE public.crm_external_ids ENABLE ROW LEVEL SECURITY;
ALTER TABLE public.crm_sync_issues ENABLE ROW LEVEL SECURITY;

-- ------------------------------------------------------------
-- crm_stage_page: a page and its cursor in one transaction
-- ------------------------------------------------------------
CREATE OR REPLACE FUNCTION public.crm_stage_page(
  p_organization_id text,
  p_connection_id   uuid,
  p_run_id          uuid,
  p_object          text,
  p_rows            jsonb,
  p_cursor          text,
  p_since_watermark text,
  p_object_done     boolean
) RETURNS jsonb
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = public, pg_temp
AS $$
DECLARE
  v_count integer;
BEGIN
  IF p_rows IS NULL OR jsonb_typeof(p_rows) <> 'array' OR jsonb_array_length(p_rows) > 1000 THEN
    RAISE EXCEPTION 'crm_stage_page: rows must be an array of at most 1000' USING ERRCODE = '22023';
  END IF;
  IF NOT EXISTS (SELECT 1 FROM public.crm_sync_runs r
                  WHERE r.id = p_run_id AND r.connection_id = p_connection_id
                    AND r.organization_id = p_organization_id) THEN
    RAISE EXCEPTION 'crm_stage_page: no such run in this workspace' USING ERRCODE = 'P0002';
  END IF;

  INSERT INTO public.crm_sync_records (organization_id, connection_id, run_id, object, remote_id, email_norm,
                                       domain_norm, linkedin_norm, raw_hash, payload)
  SELECT p_organization_id, p_connection_id, p_run_id, p_object, e->>'remote_id', NULLIF(e->>'email_norm', ''),
         NULLIF(e->>'domain_norm', ''), NULLIF(e->>'linkedin_norm', ''), e->>'raw_hash', e->'payload'
    FROM jsonb_array_elements(p_rows) AS e;
  GET DIAGNOSTICS v_count = ROW_COUNT;

  INSERT INTO public.crm_sync_cursors (organization_id, connection_id, object, cursor, since_watermark, object_done,
                                       run_id, updated_at)
  VALUES (p_organization_id, p_connection_id, p_object, CASE WHEN p_object_done THEN NULL ELSE p_cursor END,
          p_since_watermark, COALESCE(p_object_done, false), p_run_id, now())
  ON CONFLICT (connection_id, object) DO UPDATE
     SET cursor = EXCLUDED.cursor,
         since_watermark = COALESCE(EXCLUDED.since_watermark, public.crm_sync_cursors.since_watermark),
         object_done = EXCLUDED.object_done,
         run_id = EXCLUDED.run_id,
         updated_at = now()
   WHERE public.crm_sync_cursors.organization_id = p_organization_id;

  RETURN jsonb_build_object('staged', v_count);
END;
$$;

-- ------------------------------------------------------------
-- crm_match_companies: domain (421's column and index), LinkedIn URL, normalised name
-- ------------------------------------------------------------
CREATE OR REPLACE FUNCTION public.crm_match_companies(
  p_organization_id text,
  p_domains         text[],
  p_linkedin        text[],
  p_names           text[]
) RETURNS TABLE (id uuid, name text, website text, linkedin_url text, location text, domain_norm text,
                 linkedin_norm text, name_norm text)
LANGUAGE sql
STABLE
SECURITY DEFINER
SET search_path = public, pg_temp
AS $$
  WITH hits AS (
    SELECT c.id FROM public.companies c
     WHERE c.organization_id = p_organization_id
       AND cardinality(COALESCE(p_domains, '{}'::text[])) > 0
       AND c.domain = ANY (p_domains)
    UNION
    SELECT c.id FROM public.companies c
     WHERE c.organization_id = p_organization_id
       AND cardinality(COALESCE(p_linkedin, '{}'::text[])) > 0
       AND c.linkedin_url IS NOT NULL
       AND sellton.normalize_linkedin_url(c.linkedin_url) = ANY (p_linkedin)
    UNION
    SELECT c.id FROM public.companies c
     WHERE c.organization_id = p_organization_id
       AND cardinality(COALESCE(p_names, '{}'::text[])) > 0
       AND lower(btrim(btrim(regexp_replace(c.name, '\s+', ' ', 'g')), '.,;:')) = ANY (p_names)
  )
  SELECT c.id, c.name, c.website, c.linkedin_url, c.location, c.domain,
         sellton.normalize_linkedin_url(c.linkedin_url),
         NULLIF(lower(btrim(btrim(regexp_replace(c.name, '\s+', ' ', 'g')), '.,;:')), '')
    FROM public.companies c
    JOIN hits h ON h.id = c.id
   WHERE c.organization_id = p_organization_id;
$$;

-- ------------------------------------------------------------
-- crm_match_contacts: lower(email) and linkedin_url_canonical (273's unique indexes), a name at a company
-- ------------------------------------------------------------
CREATE OR REPLACE FUNCTION public.crm_match_contacts(
  p_organization_id    text,
  p_emails             text[],
  p_linkedin           text[],
  p_names_at_companies jsonb
) RETURNS TABLE (id uuid, name text, firstname text, lastname text, email text, linkedin_url text, phone text,
                 headline text, do_not_contact boolean, email_norm text, linkedin_norm text, name_norm text,
                 company_ids uuid[])
LANGUAGE sql
STABLE
SECURITY DEFINER
SET search_path = public, pg_temp
AS $$
  WITH pairs AS (
    SELECT e->>'name_norm' AS name_norm, (e->>'company_id')::uuid AS company_id
      FROM jsonb_array_elements(COALESCE(p_names_at_companies, '[]'::jsonb)) AS e
     WHERE e->>'name_norm' IS NOT NULL AND e->>'company_id' IS NOT NULL
  ), hits AS (
    SELECT ct.id FROM public.contacts ct
     WHERE ct.organization_id = p_organization_id
       AND ct.canonical_contact_id IS NULL
       AND cardinality(COALESCE(p_emails, '{}'::text[])) > 0
       AND ct.email IS NOT NULL AND ct.email <> ''
       AND lower(ct.email) = ANY (p_emails)
    UNION
    SELECT ct.id FROM public.contacts ct
     WHERE ct.organization_id = p_organization_id
       AND ct.canonical_contact_id IS NULL
       AND cardinality(COALESCE(p_linkedin, '{}'::text[])) > 0
       AND ct.linkedin_url_canonical = ANY (p_linkedin)
    UNION
    SELECT ct.id FROM pairs p
      JOIN public.company_contacts cc ON cc.company_id = p.company_id AND cc.organization_id = p_organization_id
      JOIN public.contacts ct ON ct.id = cc.contact_id
     WHERE ct.organization_id = p_organization_id
       AND ct.canonical_contact_id IS NULL
       AND lower(btrim(btrim(regexp_replace(ct.name, '\s+', ' ', 'g')), '.,;:')) = p.name_norm
  )
  SELECT ct.id, ct.name, ct.firstname, ct.lastname, ct.email, ct.linkedin_url, ct.phone, ct.headline,
         ct.do_not_contact, NULLIF(lower(btrim(ct.email)), ''), ct.linkedin_url_canonical,
         NULLIF(lower(btrim(btrim(regexp_replace(ct.name, '\s+', ' ', 'g')), '.,;:')), ''),
         COALESCE((SELECT array_agg(cc.company_id ORDER BY cc.company_id) FROM public.company_contacts cc
                    WHERE cc.contact_id = ct.id AND cc.organization_id = p_organization_id), '{}'::uuid[])
    FROM public.contacts ct
    JOIN hits h ON h.id = ct.id
   WHERE ct.organization_id = p_organization_id;
$$;

-- ------------------------------------------------------------
-- crm_insert_companies: never overwrites; a taken name returns the existing company
-- ------------------------------------------------------------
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

-- ------------------------------------------------------------
-- crm_insert_contacts: a unique hit (email, LinkedIn URL) returns the existing contact
-- ------------------------------------------------------------
CREATE OR REPLACE FUNCTION public.crm_insert_contacts(
  p_organization_id text,
  p_rows            jsonb
) RETURNS TABLE (key text, id uuid, created boolean)
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = public, pg_temp
AS $$
DECLARE
  r        jsonb;
  v_id     uuid;
  v_name   text;
  v_email  text;
  v_li     text;
BEGIN
  IF p_organization_id IS NULL OR p_rows IS NULL OR jsonb_typeof(p_rows) <> 'array'
     OR jsonb_array_length(p_rows) > 1000 THEN
    RAISE EXCEPTION 'crm_insert_contacts: workspace and an array of at most 1000 rows are required'
      USING ERRCODE = '22023';
  END IF;
  IF NOT EXISTS (SELECT 1 FROM public.organization o WHERE o.id = p_organization_id) THEN
    RAISE EXCEPTION 'crm_insert_contacts: no such workspace' USING ERRCODE = 'P0002';
  END IF;

  FOR r IN SELECT value FROM jsonb_array_elements(p_rows) LOOP
    v_name := NULLIF(btrim(r->>'name'), '');
    IF v_name IS NULL THEN
      RAISE EXCEPTION 'crm_insert_contacts: a contact needs a name' USING ERRCODE = '22023';
    END IF;
    v_email := NULLIF(lower(btrim(r->>'email')), '');
    v_li := NULLIF(btrim(r->>'linkedin_url'), '');
    v_id := NULL;
    INSERT INTO public.contacts (organization_id, name, firstname, lastname, email, linkedin_url, phone, headline,
                                 do_not_contact, assigned_to_user_id, processing_status, pipeline_stage,
                                 stage_updated_at, email_search_status)
    VALUES (p_organization_id, v_name, NULLIF(r->>'firstname', ''), NULLIF(r->>'lastname', ''), v_email, v_li,
            NULLIF(r->>'phone', ''), NULLIF(r->>'headline', ''), COALESCE((r->>'do_not_contact')::boolean, false),
            NULLIF(r->>'assigned_to_user_id', ''), 'pending', 'PROSPECT', now(),
            CASE WHEN v_email IS NULL THEN 'search_not_started' ELSE 'finished_searching_email' END)
    ON CONFLICT DO NOTHING
    RETURNING contacts.id INTO v_id;

    key := r->>'key';
    IF v_id IS NOT NULL THEN
      id := v_id; created := true;
    ELSE
      created := false;
      SELECT ct.id INTO id FROM public.contacts ct
       WHERE ct.organization_id = p_organization_id
         AND ct.canonical_contact_id IS NULL
         AND ((v_email IS NOT NULL AND ct.email IS NOT NULL AND ct.email <> '' AND lower(ct.email) = v_email)
           OR (v_li IS NOT NULL AND ct.linkedin_url_canonical = sellton.normalize_linkedin_url(v_li)))
       LIMIT 1;
    END IF;
    RETURN NEXT;
  END LOOP;
END;
$$;

-- ------------------------------------------------------------
-- crm_update_companies: only the fields given; never the name
-- ------------------------------------------------------------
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

-- ------------------------------------------------------------
-- crm_update_contacts: only the fields given; never a rename; do_not_contact only ever set
-- ------------------------------------------------------------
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

-- ------------------------------------------------------------
-- crm_link_company_contacts: existing pairs kept; both ends must be in the workspace; no deal opened
-- ------------------------------------------------------------
CREATE OR REPLACE FUNCTION public.crm_link_company_contacts(
  p_organization_id text,
  p_pairs           jsonb
) RETURNS jsonb
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = public, pg_temp
AS $$
DECLARE
  v_count integer;
  v_quiet text;
BEGIN
  IF p_pairs IS NULL OR jsonb_typeof(p_pairs) <> 'array' OR jsonb_array_length(p_pairs) > 2000 THEN
    RAISE EXCEPTION 'crm_link_company_contacts: pairs must be an array of at most 2000' USING ERRCODE = '22023';
  END IF;

  -- An import is quiet (C44): 350's trigger on company_contacts must not open a deal for a person who already has a
  -- pipeline stage. DB's 472 makes sync_crm_deal_from_company_contact return at once while app.crm_link_quiet is
  -- 'on'. Set for this insert only, then put back, so later statements of the caller's transaction project as before.
  v_quiet := current_setting('app.crm_link_quiet', true);
  PERFORM set_config('app.crm_link_quiet', 'on', true);

  INSERT INTO public.company_contacts (company_id, contact_id, organization_id)
  SELECT DISTINCT co.id, ct.id, p_organization_id
    FROM jsonb_array_elements(p_pairs) AS e
    JOIN public.companies co ON co.id = (e->>'company_id')::uuid AND co.organization_id = p_organization_id
    JOIN public.contacts ct ON ct.id = (e->>'contact_id')::uuid AND ct.organization_id = p_organization_id
  ON CONFLICT (company_id, contact_id) DO NOTHING;
  GET DIAGNOSTICS v_count = ROW_COUNT;
  PERFORM set_config('app.crm_link_quiet', COALESCE(v_quiet, ''), true);
  RETURN jsonb_build_object('linked', v_count);
END;
$$;

REVOKE ALL ON FUNCTION public.crm_stage_page(text, uuid, uuid, text, jsonb, text, text, boolean)
  FROM PUBLIC, anon, authenticated;
GRANT EXECUTE ON FUNCTION public.crm_stage_page(text, uuid, uuid, text, jsonb, text, text, boolean) TO service_role;
REVOKE ALL ON FUNCTION public.crm_match_companies(text, text[], text[], text[]) FROM PUBLIC, anon, authenticated;
GRANT EXECUTE ON FUNCTION public.crm_match_companies(text, text[], text[], text[]) TO service_role;
REVOKE ALL ON FUNCTION public.crm_match_contacts(text, text[], text[], jsonb) FROM PUBLIC, anon, authenticated;
GRANT EXECUTE ON FUNCTION public.crm_match_contacts(text, text[], text[], jsonb) TO service_role;
REVOKE ALL ON FUNCTION public.crm_insert_companies(text, jsonb) FROM PUBLIC, anon, authenticated;
GRANT EXECUTE ON FUNCTION public.crm_insert_companies(text, jsonb) TO service_role;
REVOKE ALL ON FUNCTION public.crm_insert_contacts(text, jsonb) FROM PUBLIC, anon, authenticated;
GRANT EXECUTE ON FUNCTION public.crm_insert_contacts(text, jsonb) TO service_role;
REVOKE ALL ON FUNCTION public.crm_update_companies(text, jsonb) FROM PUBLIC, anon, authenticated;
GRANT EXECUTE ON FUNCTION public.crm_update_companies(text, jsonb) TO service_role;
REVOKE ALL ON FUNCTION public.crm_update_contacts(text, jsonb) FROM PUBLIC, anon, authenticated;
GRANT EXECUTE ON FUNCTION public.crm_update_contacts(text, jsonb) TO service_role;
REVOKE ALL ON FUNCTION public.crm_link_company_contacts(text, jsonb) FROM PUBLIC, anon, authenticated;
GRANT EXECUTE ON FUNCTION public.crm_link_company_contacts(text, jsonb) TO service_role;
