-- Disposable database or stage inside this transaction only, after migrations 421, 273, 480 to 483. Rolled back.
-- docs/CONTRACT_CRM.md sections 7.3, 9.0, 9.K-I.6, 9.2: the csv connection, staging with its cursor, the match and
-- write functions of the resolver, do_not_contact never cleared, no rename, and a second workspace never reached.
BEGIN;
SET LOCAL TIME ZONE 'UTC';
INSERT INTO organization(id) VALUES ('crm-conn-contract-a'), ('crm-conn-contract-b') ON CONFLICT DO NOTHING;

DO $$
DECLARE
  a text := 'crm-conn-contract-a';
  b text := 'crm-conn-contract-b';
  c1 public.crm_connections; c2 public.crm_connections; cb public.crm_connections;
  v_run uuid; n integer; v jsonb; co1 uuid; co2 uuid; ct1 uuid; ct2 uuid; flag boolean; nm text;
BEGIN
  -- one csv connection per workspace
  SELECT * INTO c1 FROM crm_ensure_csv_connection(a);
  SELECT * INTO c2 FROM crm_ensure_csv_connection(a);
  SELECT * INTO cb FROM crm_ensure_csv_connection(b);
  IF c1.id IS DISTINCT FROM c2.id OR c1.id = cb.id OR c1.provider <> 'csv' THEN
    RAISE EXCEPTION 'csv connection not one per workspace';
  END IF;
  BEGIN
    UPDATE crm_connections SET secret_ciphertext = 'v1:x:y' WHERE id = c1.id;
    RAISE EXCEPTION 'a csv connection took a secret';
  EXCEPTION WHEN check_violation THEN NULL;
  END;

  -- staging with its cursor, in one call
  INSERT INTO crm_sync_runs (organization_id, connection_id, mode, objects)
  VALUES (a, c1.id, 'first_import', ARRAY['company', 'person']) RETURNING id INTO v_run;
  v := crm_stage_page(a, c1.id, v_run, 'company',
         '[{"remote_id":"r1","raw_hash":"h1","domain_norm":"acme-crm.example.com","payload":{"name":"Acme"}},
           {"remote_id":"r2","raw_hash":"h2","payload":{"name":"Beta"}}]', 'page-2', '2026-11-30T10:00:00Z', false);
  IF (v->>'staged')::int <> 2 THEN RAISE EXCEPTION 'stage_page did not stage 2: %', v; END IF;
  SELECT count(*) INTO n FROM crm_sync_cursors
   WHERE connection_id = c1.id AND object = 'company' AND cursor = 'page-2' AND NOT object_done AND run_id = v_run;
  IF n <> 1 THEN RAISE EXCEPTION 'the cursor did not move with the page'; END IF;
  PERFORM crm_stage_page(a, c1.id, v_run, 'company', '[]', 'ignored', NULL, true);
  SELECT count(*) INTO n FROM crm_sync_cursors
   WHERE connection_id = c1.id AND object = 'company' AND cursor IS NULL AND object_done
     AND since_watermark = '2026-11-30T10:00:00Z';
  IF n <> 1 THEN RAISE EXCEPTION 'the last page did not clear the cursor and keep the watermark'; END IF;
  BEGIN
    PERFORM crm_stage_page(b, c1.id, v_run, 'company', '[]', NULL, NULL, false);
    RAISE EXCEPTION 'another workspace staged into this run';
  EXCEPTION WHEN no_data_found THEN NULL;
  END;

  -- companies: insert, a taken name, the domain of 421, the matches
  SELECT id INTO co1 FROM crm_insert_companies(a, '[{"key":"r1","name":"Acme CRM Test","website":"https://www.Acme-CRM.example.com/x","location":"Graz, Austria"}]')
   WHERE created;
  IF co1 IS NULL THEN RAISE EXCEPTION 'the company was not created'; END IF;
  SELECT id INTO co2 FROM crm_insert_companies(a, '[{"key":"r9","name":"Acme CRM Test","website":"other.example.com"}]')
   WHERE NOT created;
  IF co2 IS DISTINCT FROM co1 THEN RAISE EXCEPTION 'a taken name did not return the existing company'; END IF;
  SELECT count(*) INTO n FROM companies
   WHERE id = co1 AND domain = 'acme-crm.example.com' AND processing_status = 'imported' AND blocked_by_icp = false;
  IF n <> 1 THEN RAISE EXCEPTION 'the new company is not imported with its domain'; END IF;
  SELECT count(*) INTO n FROM crm_match_companies(a, ARRAY['acme-crm.example.com'], '{}', '{}') WHERE id = co1;
  IF n <> 1 THEN RAISE EXCEPTION 'no match on companies.domain'; END IF;
  SELECT count(*) INTO n FROM crm_match_companies(a, '{}', '{}', ARRAY['acme crm test']) WHERE id = co1;
  IF n <> 1 THEN RAISE EXCEPTION 'no match on the normalised name'; END IF;
  SELECT count(*) INTO n FROM crm_match_companies(b, ARRAY['acme-crm.example.com'], '{}', ARRAY['acme crm test']);
  IF n <> 0 THEN RAISE EXCEPTION 'a company of another workspace was matched'; END IF;
  v := crm_update_companies(a, jsonb_build_array(jsonb_build_object('id', co1, 'location', 'Vienna', 'name', 'Renamed')));
  SELECT name INTO nm FROM companies WHERE id = co1;
  IF nm <> 'Acme CRM Test' OR (SELECT location FROM companies WHERE id = co1) <> 'Vienna' THEN
    RAISE EXCEPTION 'update renamed the company or missed the location';
  END IF;
  v := crm_update_companies(b, jsonb_build_array(jsonb_build_object('id', co1, 'location', 'Elsewhere')));
  IF (v->>'updated')::int <> 0 THEN RAISE EXCEPTION 'another workspace updated the company'; END IF;

  -- contacts: insert, a unique hit, the matches, do_not_contact never cleared
  SELECT id INTO ct1 FROM crm_insert_contacts(a, '[{"key":"p1","name":"Ada CRM","email":"Ada.CRM@Example.com","linkedin_url":"https://www.linkedin.com/in/ada-crm-test/","assigned_to_user_id":null}]')
   WHERE created;
  IF ct1 IS NULL THEN RAISE EXCEPTION 'the contact was not created'; END IF;
  SELECT id INTO ct2 FROM crm_insert_contacts(a, '[{"key":"p2","name":"Ada again","email":"ada.crm@example.com"}]')
   WHERE NOT created;
  IF ct2 IS DISTINCT FROM ct1 THEN RAISE EXCEPTION 'a taken email did not return the existing contact'; END IF;
  SELECT count(*) INTO n FROM contacts
   WHERE id = ct1 AND email = 'ada.crm@example.com' AND pipeline_stage = 'PROSPECT' AND do_not_contact = false;
  IF n <> 1 THEN RAISE EXCEPTION 'the new contact lacks the list import defaults'; END IF;
  SELECT count(*) INTO n FROM crm_match_contacts(a, ARRAY['ada.crm@example.com'], '{}', '[]') WHERE id = ct1;
  IF n <> 1 THEN RAISE EXCEPTION 'no match on lower(email)'; END IF;
  SELECT count(*) INTO n FROM crm_match_contacts(a, '{}', ARRAY['linkedin.com/in/ada-crm-test'], '[]') WHERE id = ct1;
  IF n <> 1 THEN RAISE EXCEPTION 'no match on linkedin_url_canonical'; END IF;
  SELECT count(*) INTO n FROM crm_match_contacts(b, ARRAY['ada.crm@example.com'], ARRAY['linkedin.com/in/ada-crm-test'], '[]');
  IF n <> 0 THEN RAISE EXCEPTION 'a contact of another workspace was matched'; END IF;

  v := crm_link_company_contacts(a, jsonb_build_array(jsonb_build_object('company_id', co1, 'contact_id', ct1)));
  IF (v->>'linked')::int <> 1 THEN RAISE EXCEPTION 'the pair was not linked'; END IF;
  v := crm_link_company_contacts(a, jsonb_build_array(jsonb_build_object('company_id', co1, 'contact_id', ct1)));
  IF (v->>'linked')::int <> 0 THEN RAISE EXCEPTION 'the pair was linked twice'; END IF;
  v := crm_link_company_contacts(b, jsonb_build_array(jsonb_build_object('company_id', co1, 'contact_id', ct1)));
  IF (v->>'linked')::int <> 0 THEN RAISE EXCEPTION 'another workspace linked the pair'; END IF;
  SELECT count(*) INTO n FROM crm_match_contacts(a, '{}', '{}',
           jsonb_build_array(jsonb_build_object('name_norm', 'ada crm', 'company_id', co1))) WHERE id = ct1 AND co1 = ANY (company_ids);
  IF n <> 1 THEN RAISE EXCEPTION 'no match on the name at the company'; END IF;

  PERFORM crm_update_contacts(a, jsonb_build_array(jsonb_build_object('id', ct1, 'do_not_contact', true)));
  PERFORM crm_update_contacts(a, jsonb_build_array(jsonb_build_object('id', ct1, 'do_not_contact', false, 'headline', 'CFO')));
  SELECT do_not_contact INTO flag FROM contacts WHERE id = ct1;
  IF flag IS NOT TRUE OR (SELECT headline FROM contacts WHERE id = ct1) <> 'CFO' THEN
    RAISE EXCEPTION 'do_not_contact was cleared or the headline missed';
  END IF;

  -- never a rename (DB review finding 4): name ignored, first and last name only fill an empty field
  PERFORM crm_update_contacts(a, jsonb_build_array(jsonb_build_object('id', ct1, 'name', 'Ada Renamed',
                                                   'firstname', 'Ada', 'lastname', 'Renamed')));
  PERFORM crm_update_contacts(a, jsonb_build_array(jsonb_build_object('id', ct1, 'firstname', 'Eve', 'lastname', '')));
  SELECT name INTO nm FROM contacts WHERE id = ct1;
  IF nm <> 'Ada CRM' THEN RAISE EXCEPTION 'a contact was renamed to %', nm; END IF;
  IF (SELECT firstname || ' ' || lastname FROM contacts WHERE id = ct1) IS DISTINCT FROM 'Ada Renamed' THEN
    RAISE EXCEPTION 'first or last name was overwritten or not filled';
  END IF;

  -- the link leaves app.crm_link_quiet as it found it (DB review finding 1, I's side)
  PERFORM set_config('app.crm_link_quiet', 'off', true);
  v := crm_link_company_contacts(a, jsonb_build_array(jsonb_build_object('company_id', co1, 'contact_id', ct1)));
  IF current_setting('app.crm_link_quiet', true) IS DISTINCT FROM 'off' THEN
    RAISE EXCEPTION 'the link left app.crm_link_quiet at %', current_setting('app.crm_link_quiet', true);
  END IF;

  -- links and imports
  INSERT INTO crm_external_ids (organization_id, connection_id, object, sellton_id, remote_id, field_hash, created_run_id)
  VALUES (a, c1.id, 'company', co1, 'r1', 'h1', v_run);
  BEGIN
    INSERT INTO crm_external_ids (organization_id, connection_id, object, sellton_id, remote_id)
    VALUES (a, c1.id, 'company', co1, 'r1');
    RAISE EXCEPTION 'a remote id was linked twice';
  EXCEPTION WHEN unique_violation THEN NULL;
  END;
  BEGIN
    INSERT INTO crm_imports (organization_id, kind, object, undo_until) VALUES (a, 'export', 'deal', now());
    RAISE EXCEPTION 'an export took an undo window';
  EXCEPTION WHEN check_violation THEN NULL;
  END;

  -- security on every new table and function
  IF EXISTS (SELECT 1 FROM unnest(ARRAY['crm_connections', 'crm_sync_runs', 'crm_sync_cursors', 'crm_sync_records',
                                        'crm_external_ids', 'crm_sync_issues', 'crm_imports']) t
              WHERE has_table_privilege('authenticated', 'public.' || t, 'select')
                 OR has_table_privilege('anon', 'public.' || t, 'select')
                 OR NOT (SELECT relrowsecurity FROM pg_class WHERE oid = ('public.' || t)::regclass)) THEN
    RAISE EXCEPTION 'a CRM connector table is open to public roles or has row level security off';
  END IF;
  IF EXISTS (SELECT 1 FROM pg_proc p JOIN pg_namespace s ON s.oid = p.pronamespace
              WHERE s.nspname = 'public'
                AND p.proname IN ('crm_ensure_csv_connection', 'crm_stage_page', 'crm_match_companies',
                                  'crm_match_contacts', 'crm_insert_companies', 'crm_insert_contacts',
                                  'crm_update_companies', 'crm_update_contacts', 'crm_link_company_contacts')
                AND (has_function_privilege('authenticated', p.oid, 'execute')
                     OR has_function_privilege('anon', p.oid, 'execute')
                     OR NOT has_function_privilege('service_role', p.oid, 'execute')
                     OR NOT p.prosecdef)) THEN
    RAISE EXCEPTION 'a CRM connector function has the wrong rights';
  END IF;
END $$;

ROLLBACK;
