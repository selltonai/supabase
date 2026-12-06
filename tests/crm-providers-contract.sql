-- Disposable database only, after 474, 480 to 483 and 501 to 505. Rolled back.
-- docs/CONTRACT_CRM.md 9.7 (505): the provider registry; a made-up connector is one row: it connects, its deals are
-- guarded, its links tombstoned, swept and read, with no function changed; csv stays no CRM; no vendor list is left.
BEGIN;
SET LOCAL TIME ZONE 'UTC';
INSERT INTO organization(id) VALUES ('crm-pv-a'), ('crm-pv-b') ON CONFLICT DO NOTHING;
INSERT INTO "user"(id, email) VALUES ('pv-u1', 'ada@example.com') ON CONFLICT DO NOTHING;
INSERT INTO user_organizations(user_id, organization_id, role) VALUES ('pv-u1', 'crm-pv-a', 'org:admin');

DO $$
DECLARE
  a text := 'crm-pv-a';
  c crm_connections; csv crm_connections; co uuid; pl uuid; d uuid; n integer; nm text; v jsonb;
BEGIN
  SELECT string_agg(provider || ':' || display_name || ':' || is_crm, ',' ORDER BY provider) INTO nm FROM crm_providers;
  IF nm <> 'csv:CSV:false,hubspot:HubSpot:true,pipedrive:Pipedrive:true' THEN RAISE EXCEPTION 'seed: %', nm; END IF;
  IF crm_provider_is_crm('csv') OR crm_provider_is_crm('nope') OR crm_provider_is_crm(NULL) OR NOT crm_provider_is_crm('hubspot')
     OR crm_provider_display_name('nope') IS NOT NULL OR crm_provider_display_name('hubspot') <> 'HubSpot' THEN RAISE EXCEPTION 'reads'; END IF;

  -- unknown, csv and no provider are refused by crm_connect; the table refuses an unknown one too
  FOREACH nm IN ARRAY ARRAY['acme_crm', 'csv', NULL] LOOP
    BEGIN
      PERFORM crm_connect(a, nm, '1', 'api_token', '{}', 'pv-u1');
      RAISE EXCEPTION 'connected to %', nm;
    EXCEPTION WHEN invalid_parameter_value THEN NULL;
    END;
  END LOOP;
  BEGIN
    INSERT INTO crm_connections (organization_id, provider, status, auth_type) VALUES (a, 'acme_crm', 'active', 'api_token');
    RAISE EXCEPTION 'an unknown provider was stored';
  EXCEPTION WHEN foreign_key_violation THEN NULL;
  END;
  BEGIN
    INSERT INTO crm_providers VALUES ('Bad Name', 'x', true);
    RAISE EXCEPTION 'a bad provider key';
  EXCEPTION WHEN check_violation THEN NULL;
  END;

  -- a made-up connector: one row, no function changed
  INSERT INTO crm_providers (provider, display_name, is_crm) VALUES ('acme_crm', 'Acme CRM', true);
  c := crm_connect(a, 'acme_crm', '1', 'api_token', '{}', 'pv-u1');
  SELECT x.name_used INTO nm FROM crm_sync_pipelines(a, '[{"key":"1","name":"Sales"}]', c.id) x;
  IF nm <> 'Sales (Acme CRM)' THEN RAISE EXCEPTION 'its word: %', nm; END IF;
  pl := ensure_crm_default_pipeline(a);
  INSERT INTO companies (organization_id, name) VALUES (a, 'Acme Provider Co') RETURNING id INTO co;
  SELECT x.deal_id INTO d FROM crm_sync_deals(a, c.id, NULL, jsonb_build_array(
    jsonb_build_object('key', 'r1', 'company_id', co, 'pipeline_id', pl, 'status', 'open', 'owner_user_id', 'pv-u1'))) x;
  IF NOT crm_deal_is_synced(a, d) THEN RAISE EXCEPTION 'the D33 guard does not know the made-up connector'; END IF;
  SELECT count(*) INTO n FROM crm_record_links(a, 'deal', ARRAY[d]) x WHERE x.provider = 'acme_crm' AND x.remote_id = 'r1';
  IF n <> 1 THEN RAISE EXCEPTION 'record links: %', n; END IF;
  -- the aged list (504): the made-up connector's deal is a linked one, never an unlinked one
  UPDATE deals SET last_activity_at = now() - interval '400 days' WHERE id = d;
  SELECT count(*) INTO n FROM crm_aged_open_deals(ARRAY[a], now() - interval '365 days', 10, NULL, TRUE) x WHERE x.id = d;
  IF n <> 1 THEN RAISE EXCEPTION 'aged, linked: %', n; END IF;
  SELECT count(*) INTO n FROM crm_aged_open_deals(ARRAY[a], now() - interval '365 days', 10, NULL, FALSE) x WHERE x.id = d;
  IF n <> 0 THEN RAISE EXCEPTION 'an aged deal of the made-up connector would be closed'; END IF;
  UPDATE crm_external_ids SET created_at = now() - interval '3 hours', last_pulled_at = now() - interval '2 hours' WHERE connection_id = c.id;
  v := crm_outbox_sweep(a, c.id, 10);
  IF (v->>'added')::int <> 1 THEN RAISE EXCEPTION 'sweep: %', v; END IF;
  DELETE FROM deals WHERE id = d;
  IF NOT EXISTS (SELECT 1 FROM crm_external_ids WHERE connection_id = c.id AND remote_id = 'r1' AND tombstoned_at IS NOT NULL) THEN RAISE EXCEPTION 'not tombstoned'; END IF;

  -- csv is still no CRM: not guarded, not swept, not read, not tombstoned
  SELECT * INTO csv FROM crm_ensure_csv_connection(a);
  INSERT INTO deals (organization_id, company_id, name, pipeline_id) VALUES (a, co, 'From a file', pl) RETURNING id INTO d;
  INSERT INTO crm_external_ids (organization_id, connection_id, object, sellton_id, remote_id, created_at) VALUES (a, csv.id, 'deal', d, 'f1', now() - interval '3 hours');
  v := crm_outbox_sweep(a, csv.id, 10);
  SELECT count(*) INTO n FROM crm_record_links(a, 'deal', ARRAY[d]);
  IF crm_deal_is_synced(a, d) OR (v->>'added')::int <> 0 OR n <> 0 THEN RAISE EXCEPTION 'csv became a CRM'; END IF;
  UPDATE deals SET last_activity_at = now() - interval '400 days' WHERE id = d;
  SELECT count(*) INTO n FROM crm_aged_open_deals(ARRAY[a], now() - interval '365 days', 10, NULL, FALSE) x WHERE x.id = d;
  IF n <> 1 THEN RAISE EXCEPTION 'an aged csv deal left the list'; END IF;
  DELETE FROM deals WHERE id = d;
  IF EXISTS (SELECT 1 FROM crm_external_ids WHERE connection_id = csv.id AND tombstoned_at IS NOT NULL) THEN RAISE EXCEPTION 'a csv link was tombstoned'; END IF;

  -- a provider in use cannot go
  BEGIN
    DELETE FROM crm_providers WHERE provider = 'acme_crm';
    RAISE EXCEPTION 'a provider in use was removed';
  EXCEPTION WHEN foreign_key_violation THEN NULL;
  END;

  -- the rule's check: no public crm function's code (comments aside) or crm_connections check names a vendor
  SELECT string_agg(p.proname, ',') INTO nm FROM pg_proc p
   WHERE p.pronamespace = 'public'::regnamespace AND p.proname ~ 'crm' AND p.prokind = 'f'
     AND regexp_replace(p.prosrc, '--[^\n]*', '', 'g') ~* 'pipedrive|hubspot';
  IF nm IS NOT NULL THEN RAISE EXCEPTION 'a vendor is named in: %', nm; END IF;
  SELECT string_agg(conname, ',') INTO nm FROM pg_constraint
   WHERE conrelid = 'public.crm_connections'::regclass AND pg_get_constraintdef(oid) ~* 'pipedrive|hubspot';
  IF nm IS NOT NULL THEN RAISE EXCEPTION 'a vendor is named in constraint %', nm; END IF;

  IF has_table_privilege('authenticated', 'public.crm_providers', 'SELECT') OR has_table_privilege('anon', 'public.crm_providers', 'INSERT')
     OR NOT has_table_privilege('service_role', 'public.crm_providers', 'INSERT')
     OR has_function_privilege('authenticated', 'public.crm_provider_is_crm(text)', 'EXECUTE')
     OR has_function_privilege('authenticated', 'public.crm_aged_open_deals(TEXT[], TIMESTAMPTZ, INTEGER, UUID, BOOLEAN)', 'EXECUTE')
     OR NOT has_function_privilege('service_role', 'public.crm_aged_open_deals(TEXT[], TIMESTAMPTZ, INTEGER, UUID, BOOLEAN)', 'EXECUTE')
     OR NOT (SELECT relrowsecurity FROM pg_class WHERE oid = 'public.crm_providers'::regclass) THEN RAISE EXCEPTION 'rights'; END IF;
  RAISE NOTICE '505 contract passed';
END $$;
ROLLBACK;
