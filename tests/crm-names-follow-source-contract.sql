-- Disposable database or stage inside this transaction only, after migration 556. Rolled back.
-- Build 4 of PLAN_CRM_TWO_WAY_SIGNALS_AND_SYNC_2026_12_16.md (D48 to D55): crm_update_companies and crm_update_contacts
-- with `follow_names`. A company takes the name unless it is blank or another company of the workspace holds it
-- (answered in refused_names); a contact takes name, first and last name unless blank. Without follow_names both are
-- as before (a name key is ignored, first and last name only fill an empty field). Another workspace is never reached.
BEGIN;
SET LOCAL TIME ZONE 'UTC';
INSERT INTO organization(id) VALUES ('crm-names-contract-a'), ('crm-names-contract-b') ON CONFLICT DO NOTHING;

DO $$
DECLARE
  a text := 'crm-names-contract-a';
  b text := 'crm-names-contract-b';
  v jsonb; co1 uuid; co2 uuid; co3 uuid; cob uuid; ct1 uuid; nm text; n integer;
BEGIN
  SELECT id INTO co1 FROM crm_insert_companies(a, '[{"key":"k1","name":"Names Alpha","website":"alpha-names.example.com"}]');
  SELECT id INTO co2 FROM crm_insert_companies(a, '[{"key":"k2","name":"Names Beta","website":"beta-names.example.com"}]');
  SELECT id INTO co3 FROM crm_insert_companies(a, '[{"key":"k3","name":"Names Gamma","website":"gamma-names.example.com"}]');
  SELECT id INTO cob FROM crm_insert_companies(b, '[{"key":"kb","name":"Names Other Workspace"}]');
  IF co1 IS NULL OR co2 IS NULL OR co3 IS NULL OR cob IS NULL THEN RAISE EXCEPTION 'the companies were not made'; END IF;

  -- 1. without follow_names a name is ignored, as before
  v := crm_update_companies(a, jsonb_build_array(jsonb_build_object('id', co1, 'name', 'Names Alpha New', 'location', 'Graz')));
  SELECT name INTO nm FROM companies WHERE id = co1;
  IF nm <> 'Names Alpha' OR (SELECT location FROM companies WHERE id = co1) <> 'Graz' THEN
    RAISE EXCEPTION 'a name without follow_names was written or the location missed: %', nm;
  END IF;
  IF v <> '{"updated": 1}'::jsonb THEN RAISE EXCEPTION 'the answer of a call without names changed: %', v; END IF;

  -- 2. with follow_names the name follows, trimmed
  v := crm_update_companies(a, jsonb_build_array(jsonb_build_object('id', co1, 'name', '  Names Alpha New ', 'follow_names', true)));
  SELECT name INTO nm FROM companies WHERE id = co1;
  IF nm <> 'Names Alpha New' THEN RAISE EXCEPTION 'the company did not take the name: %', nm; END IF;
  IF (v->>'updated')::int <> 1 THEN RAISE EXCEPTION 'updated is not 1: %', v; END IF;

  -- 3. a blank name clears nothing
  v := crm_update_companies(a, jsonb_build_array(jsonb_build_object('id', co1, 'name', '  ', 'follow_names', true)));
  SELECT name INTO nm FROM companies WHERE id = co1;
  IF nm <> 'Names Alpha New' THEN RAISE EXCEPTION 'a blank name cleared the company name: %', nm; END IF;

  -- 4. a name another company holds (other case and spacing) stays as it was and is answered
  v := crm_update_companies(a, jsonb_build_array(jsonb_build_object('id', co2, 'name', 'names  GAMMA', 'follow_names', true)));
  SELECT name INTO nm FROM companies WHERE id = co2;
  IF nm <> 'Names Beta' THEN RAISE EXCEPTION 'a taken name was written: %', nm; END IF;
  IF NOT (v->'refused_names') @> to_jsonb(ARRAY[co2::text]) THEN RAISE EXCEPTION 'the taken name was not answered: %', v; END IF;

  -- 5. two rows of one call that want one free name: the first wins, the second is answered
  v := crm_update_companies(a, jsonb_build_array(
         jsonb_build_object('id', co2, 'name', 'Names Shared', 'follow_names', true),
         jsonb_build_object('id', co3, 'name', 'Names Shared', 'follow_names', true)));
  IF (SELECT name FROM companies WHERE id = co2) <> 'Names Shared' OR (SELECT name FROM companies WHERE id = co3) <> 'Names Gamma' THEN
    RAISE EXCEPTION 'two rows with one name: not first wins';
  END IF;
  IF v->'refused_names' <> to_jsonb(ARRAY[co3::text]) THEN RAISE EXCEPTION 'the second row was not answered: %', v; END IF;

  -- 6. a case change of its own name is a rename, not a collision
  v := crm_update_companies(a, jsonb_build_array(jsonb_build_object('id', co3, 'name', 'NAMES GAMMA', 'follow_names', true)));
  IF (SELECT name FROM companies WHERE id = co3) <> 'NAMES GAMMA' THEN RAISE EXCEPTION 'a case change of its own name was refused'; END IF;

  -- 7. a name held only in another workspace is free; that workspace's company is never reached
  v := crm_update_companies(a, jsonb_build_array(jsonb_build_object('id', co1, 'name', 'Names Other Workspace', 'follow_names', true)));
  IF (SELECT name FROM companies WHERE id = co1) <> 'Names Other Workspace' THEN RAISE EXCEPTION 'a name of another workspace counted as taken'; END IF;
  v := crm_update_companies(b, jsonb_build_array(jsonb_build_object('id', co1, 'name', 'Names Hijack', 'follow_names', true)));
  IF (SELECT name FROM companies WHERE id = co1) <> 'Names Other Workspace' OR (v->>'updated')::int <> 0 THEN
    RAISE EXCEPTION 'another workspace renamed the company';
  END IF;

  -- contacts
  SELECT id INTO ct1 FROM crm_insert_contacts(a, '[{"key":"p1","name":"Ada Names","firstname":"Ada","lastname":"Names","email":"ada.names@example.com"}]');
  IF ct1 IS NULL THEN RAISE EXCEPTION 'the contact was not made'; END IF;

  -- 8. without follow_names: the name is ignored, first and last name only fill an empty field
  PERFORM crm_update_contacts(a, jsonb_build_array(jsonb_build_object('id', ct1, 'name', 'Eve Other', 'firstname', 'Eve', 'lastname', 'Other')));
  IF (SELECT name || '|' || firstname || '|' || lastname FROM contacts WHERE id = ct1) <> 'Ada Names|Ada|Names' THEN
    RAISE EXCEPTION 'a contact was renamed without follow_names';
  END IF;

  -- 9. with follow_names: name, first and last name follow
  v := crm_update_contacts(a, jsonb_build_array(jsonb_build_object('id', ct1, 'name', 'Ada Lovelace', 'firstname', 'Ada',
                                                'lastname', 'Lovelace', 'follow_names', true, 'headline', 'CTO')));
  IF (SELECT name || '|' || firstname || '|' || lastname || '|' || headline FROM contacts WHERE id = ct1) <> 'Ada Lovelace|Ada|Lovelace|CTO' THEN
    RAISE EXCEPTION 'the contact did not follow: %', (SELECT name || '|' || firstname || '|' || lastname FROM contacts WHERE id = ct1);
  END IF;
  IF (v->>'updated')::int <> 1 OR jsonb_array_length(v->'refused') <> 0 THEN RAISE EXCEPTION 'contact answer: %', v; END IF;

  -- 10. a blank name, first or last name clears nothing
  PERFORM crm_update_contacts(a, jsonb_build_array(jsonb_build_object('id', ct1, 'name', '', 'firstname', ' ', 'lastname', NULL::text,
                                                   'follow_names', true)));
  IF (SELECT name || '|' || firstname || '|' || lastname FROM contacts WHERE id = ct1) <> 'Ada Lovelace|Ada|Lovelace' THEN
    RAISE EXCEPTION 'a blank name cleared the contact';
  END IF;

  -- 11. another workspace never renames the contact
  v := crm_update_contacts(b, jsonb_build_array(jsonb_build_object('id', ct1, 'name', 'Hijack', 'follow_names', true)));
  IF (SELECT name FROM contacts WHERE id = ct1) <> 'Ada Lovelace' OR (v->>'updated')::int <> 0 THEN
    RAISE EXCEPTION 'another workspace renamed the contact';
  END IF;

  -- 12. D60: the companies of an import with no website and no LinkedIn page (blank counts as none)
  DECLARE
    conn uuid; run uuid; imp uuid; k1 uuid; k2 uuid; k3 uuid; k4 uuid;
  BEGIN
    INSERT INTO companies (organization_id, name, website, linkedin_url) VALUES (a, 'Keys none', NULL, NULL) RETURNING id INTO k1;
    INSERT INTO companies (organization_id, name, website, linkedin_url) VALUES (a, 'Keys blank', '  ', '') RETURNING id INTO k2;
    INSERT INTO companies (organization_id, name, website, linkedin_url) VALUES (a, 'Keys site', 'https://keys.example.com', NULL) RETURNING id INTO k3;
    INSERT INTO companies (organization_id, name, website, linkedin_url) VALUES (a, 'Keys page', NULL, 'https://www.linkedin.com/company/keys') RETURNING id INTO k4;
    SELECT id INTO conn FROM crm_ensure_csv_connection(a);
    INSERT INTO crm_sync_runs (organization_id, connection_id, mode, objects) VALUES (a, conn, 'first_import', ARRAY['company']) RETURNING id INTO run;
    INSERT INTO crm_imports (organization_id, kind, object, status, run_id, created_by) VALUES (a, 'import', 'company', 'done', run, NULL)
      RETURNING id INTO imp;
    INSERT INTO crm_external_ids (organization_id, connection_id, object, sellton_id, remote_id, created_run_id)
    SELECT a, conn, 'company', x, 'k:' || x::text, run FROM unnest(ARRAY[k1, k2, k3, k4]) AS x;
    INSERT INTO crm_sync_records (organization_id, connection_id, run_id, object, remote_id, payload)
    SELECT a, conn, run, 'company', 'k:' || x::text, '{}'::jsonb FROM unnest(ARRAY[k1, k2, k3, k4, k1]) AS x;
    IF crm_import_company_no_keys(a, imp) <> 2 THEN
      RAISE EXCEPTION 'no keys: have %, want 2', crm_import_company_no_keys(a, imp);
    END IF;
    BEGIN
      PERFORM crm_import_company_no_keys(b, imp);
      RAISE EXCEPTION 'another workspace read the import';
    EXCEPTION WHEN no_data_found THEN NULL;
    END;
  END;

  -- 13. rights
  SELECT count(*) INTO n FROM pg_proc p JOIN pg_namespace s ON s.oid = p.pronamespace
   WHERE s.nspname = 'public' AND p.proname IN ('crm_update_companies', 'crm_update_contacts', 'crm_import_company_no_keys')
     AND (has_function_privilege('anon', p.oid, 'execute') OR has_function_privilege('authenticated', p.oid, 'execute')
          OR NOT has_function_privilege('service_role', p.oid, 'execute') OR NOT p.prosecdef);
  IF n <> 0 THEN RAISE EXCEPTION 'the update functions have the wrong rights'; END IF;
END $$;

ROLLBACK;
