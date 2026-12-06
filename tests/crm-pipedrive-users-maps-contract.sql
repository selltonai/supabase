-- Disposable database only, after 480 to 483 and 501. Rolled back.
-- docs/CONTRACT_CRM.md 9.4 (501): connect, reconnect and disconnect; user pairs and owners (U1, U3, U5, U10, D30,
-- D31); tombstones (D23); field maps; settings keys; issues; the budget stop (D25); a second workspace never reached.
BEGIN;
SET LOCAL TIME ZONE 'UTC';
INSERT INTO organization(id) VALUES ('crm-pd-a'), ('crm-pd-b') ON CONFLICT DO NOTHING;
INSERT INTO "user"(id, email) VALUES ('pd-u1', 'ada@example.com'), ('pd-u2', 'ben@example.com'), ('pd-u3', 'out@example.com')
  ON CONFLICT DO NOTHING;
INSERT INTO user_organizations(user_id, organization_id, role)
  VALUES ('pd-u1', 'crm-pd-a', 'org:admin'), ('pd-u2', 'crm-pd-a', 'org:member'), ('pd-u3', 'crm-pd-b', 'org:member');

DO $$
DECLARE
  a text := 'crm-pd-a';
  b text := 'crm-pd-b';
  c public.crm_connections; c2 public.crm_connections; c3 public.crm_connections;
  p public.crm_user_pairs;
  v jsonb; n integer; co1 uuid; co2 uuid; ct1 uuid; d1 uuid; d2 uuid; j uuid; stop_now boolean; v_state text;
BEGIN
  -- connect, the same account again, another account refused
  c := crm_connect(a, 'pipedrive', '9001', 'api_token', '{"api_domain":"x.pipedrive.example.com"}', 'pd-u1');
  c2 := crm_connect(a, 'pipedrive', '9001', 'api_token', '{"remote_user_id":"11"}', 'pd-u1');
  IF c2.id <> c.id OR c2.settings->>'api_domain' IS NULL OR c2.settings->>'remote_user_id' <> '11' THEN
    RAISE EXCEPTION 'a reconnect of the same account did not reuse and merge the row';
  END IF;
  BEGIN
    PERFORM crm_connect(a, 'pipedrive', '9002', 'api_token', '{}', 'pd-u1');
    RAISE EXCEPTION 'another account was connected over the open one';
  EXCEPTION WHEN object_not_in_prerequisite_state THEN
    GET STACKED DIAGNOSTICS v_state = PG_EXCEPTION_DETAIL;
    IF v_state <> 'other_account_connected' THEN RAISE EXCEPTION 'wrong detail %', v_state; END IF;
  END;
  BEGIN
    PERFORM crm_connect(a, 'csv', '1', 'api_token', '{}', 'pd-u1');
    RAISE EXCEPTION 'crm_connect took csv';
  EXCEPTION WHEN invalid_parameter_value THEN NULL;
  END;

  -- the secret, the admin settings, pause; another workspace never reaches the connection
  PERFORM crm_set_connection_secret(a, c.id, 'v1:aaa:bbb');
  v := crm_set_connection_settings(a, c.id, '{"push_pipeline_id":"p1","watch_signals":true}');
  IF v->>'push_pipeline_id' <> 'p1' OR v->>'api_domain' IS NULL THEN RAISE EXCEPTION 'settings not merged: %', v; END IF;
  v := crm_set_connection_settings(a, c.id, '{"push_pipeline_id":null}');
  IF v ? 'push_pipeline_id' THEN RAISE EXCEPTION 'a null did not remove the key'; END IF;
  BEGIN
    PERFORM crm_set_connection_settings(a, c.id, '{"api_domain":"evil.example.com"}');
    RAISE EXCEPTION 'an engine key was written by the admin call';
  EXCEPTION WHEN invalid_parameter_value THEN NULL;
  END;
  PERFORM crm_set_connection_paused(a, c.id, true);
  IF NOT (SELECT paused FROM crm_connections WHERE id = c.id) THEN RAISE EXCEPTION 'not paused'; END IF;
  PERFORM crm_set_connection_paused(a, c.id, false);
  BEGIN
    PERFORM crm_set_connection_paused(b, c.id, true);
    RAISE EXCEPTION 'workspace b paused workspace a''s connection';
  EXCEPTION WHEN no_data_found THEN NULL;
  END;
  BEGIN
    PERFORM crm_sync_issue_counts(b, c.id);
    RAISE EXCEPTION 'workspace b read workspace a''s issues';
  EXCEPTION WHEN no_data_found THEN NULL;
  END;
  PERFORM crm_set_remote_metadata(a, c.id, '{"filters":[{"id":"7","name":"Mine"}]}');
  IF (SELECT metadata_read_at FROM crm_connections WHERE id = c.id) IS NULL THEN RAISE EXCEPTION 'metadata not read'; END IF;

  -- records of the connection: a company and a contact owned by remote user 12 in Pipedrive, a deal by 12, one by 13
  SELECT id INTO co1 FROM crm_insert_companies(a, '[{"key":"o1","name":"PD Owner Test Co","assigned_to_user_id":"pd-u3"}]');
  IF (SELECT assigned_to_user_id FROM companies WHERE id = co1) IS NOT NULL THEN
    RAISE EXCEPTION 'a non-member became a company owner';
  END IF;
  SELECT id INTO co2 FROM crm_insert_companies(a, '[{"key":"o2","name":"PD Owned Co","assigned_to_user_id":"pd-u2"}]');
  IF (SELECT assigned_to_user_id FROM companies WHERE id = co2) IS DISTINCT FROM 'pd-u2' THEN
    RAISE EXCEPTION 'a member did not become the company owner';
  END IF;
  -- D31: an owner only fills an empty one
  PERFORM crm_update_companies(a, jsonb_build_array(jsonb_build_object('id', co2, 'assigned_to_user_id', 'pd-u1')));
  IF (SELECT assigned_to_user_id FROM companies WHERE id = co2) IS DISTINCT FROM 'pd-u2' THEN
    RAISE EXCEPTION 'a pull replaced an existing company owner';
  END IF;
  SELECT id INTO ct1 FROM crm_insert_contacts(a, '[{"key":"p1","name":"Paula Pull","email":"paula@example.com"}]');
  PERFORM crm_update_contacts(a, jsonb_build_array(jsonb_build_object('id', ct1, 'assigned_to_user_id', 'pd-u3')));
  IF (SELECT assigned_to_user_id FROM contacts WHERE id = ct1) IS NOT NULL THEN
    RAISE EXCEPTION 'a non-member became a contact owner';
  END IF;
  INSERT INTO deals (organization_id, company_id, name, stage) VALUES (a, co1, 'PD deal one', 'LEAD') RETURNING id INTO d1;
  INSERT INTO deals (organization_id, company_id, name, stage) VALUES (a, co2, 'PD deal two', 'LEAD') RETURNING id INTO d2;
  INSERT INTO crm_external_ids (organization_id, connection_id, object, sellton_id, remote_id, remote_owner_id)
  VALUES (a, c.id, 'company', co1, '501', '12'), (a, c.id, 'person', ct1, '601', '12'),
         (a, c.id, 'deal', d1, '701', '12'), (a, c.id, 'deal', d2, '702', '13');

  -- user pairs: 12 proposed to u2 by email, 13 not decided, 14 proposed to a non-member
  INSERT INTO crm_user_pairs (organization_id, connection_id, remote_user_id, name, email, sellton_user_id, proposed_by)
  VALUES (a, c.id, '12', 'Ben Seller', 'ben@example.com', 'pd-u2', 'email'),
         (a, c.id, '13', 'Anna Klein', 'anna@example.com', NULL, NULL),
         (a, c.id, '14', 'Out Side', 'out@example.com', 'pd-u3', 'email');
  BEGIN
    UPDATE crm_user_pairs SET use_for_push = true WHERE connection_id = c.id AND remote_user_id = '13';
    RAISE EXCEPTION 'a push owner without a confirmed pair was stored';
  EXCEPTION WHEN check_violation THEN NULL;
  END;

  -- confirm all: only the member's proposal; it becomes the push owner and fills the empty owners of 12's records
  n := crm_confirm_proposed_pairs(a, c.id, 'pd-u1');
  IF n <> 1 THEN RAISE EXCEPTION 'confirmed % pairs, expected 1', n; END IF;
  SELECT * INTO p FROM crm_user_pairs WHERE connection_id = c.id AND remote_user_id = '12';
  IF p.confirmed_at IS NULL OR NOT p.use_for_push OR p.confirmed_by <> 'pd-u1' THEN RAISE EXCEPTION 'pair 12 not confirmed as push owner'; END IF;
  IF (SELECT confirmed_at FROM crm_user_pairs WHERE connection_id = c.id AND remote_user_id = '14') IS NOT NULL THEN
    RAISE EXCEPTION 'a non-member proposal was confirmed';
  END IF;
  IF (SELECT assigned_to_user_id FROM companies WHERE id = co1) IS DISTINCT FROM 'pd-u2'
     OR (SELECT assigned_to_user_id FROM contacts WHERE id = ct1) IS DISTINCT FROM 'pd-u2'
     OR (SELECT owner_user_id FROM deals WHERE id = d1) IS DISTINCT FROM 'pd-u2'
     OR (SELECT owner_user_id FROM deals WHERE id = d2) IS NOT NULL THEN
    RAISE EXCEPTION 'U10: the pair did not fill exactly the empty owners of its remote user''s records';
  END IF;
  -- the links of what the pair changed are stamped as pulled, so 502's sweep never pushes an owner fill back
  IF (SELECT last_pulled_at FROM crm_external_ids WHERE connection_id = c.id AND remote_id = '501') IS NULL
     OR (SELECT last_pulled_at FROM crm_external_ids WHERE connection_id = c.id AND remote_id = '702') IS NOT NULL THEN
    RAISE EXCEPTION 'owner pair links not stamped exactly';
  END IF;

  -- a second remote user to the same member: paired, not a second push owner (D30)
  p := crm_set_user_pair(a, c.id, '13', 'pd-u2', 'pd-u1');
  IF p.use_for_push OR p.sellton_user_id <> 'pd-u2' OR p.proposed_by <> 'hand' THEN RAISE EXCEPTION 'pair 13 wrong: %', row_to_json(p); END IF;
  IF (SELECT owner_user_id FROM deals WHERE id = d2) IS DISTINCT FROM 'pd-u2' THEN RAISE EXCEPTION 'pair 13 not applied'; END IF;
  -- the admin says "no Sellton member" (U1)
  p := crm_set_user_pair(a, c.id, '14', NULL, 'pd-u1');
  IF p.sellton_user_id IS NOT NULL OR p.confirmed_at IS NULL OR p.use_for_push THEN RAISE EXCEPTION 'no-member pair wrong'; END IF;
  BEGIN
    PERFORM crm_set_user_pair(a, c.id, '14', 'pd-u3', 'pd-u1');
    RAISE EXCEPTION 'a non-member was paired';
  EXCEPTION WHEN check_violation THEN NULL;
  END;

  -- a frozen owner is never filled (D32)
  UPDATE deals SET owner_user_id = NULL WHERE id = d2;
  UPDATE crm_external_ids SET owner_frozen_at = now() WHERE sellton_id = d2;
  v := crm_apply_owner_pair(a, c.id, '13', 'pd-u2');
  IF (v->>'deals')::int <> 0 OR (SELECT owner_user_id FROM deals WHERE id = d2) IS NOT NULL THEN
    RAISE EXCEPTION 'a frozen owner was filled: %', v;
  END IF;

  -- U5: the member leaves: its records of this connection get no owner, nothing else
  v := crm_clear_owner_pair(a, c.id, 'pd-u2');
  IF (v->>'companies')::int <> 1 OR (v->>'contacts')::int <> 1 OR (v->>'deals')::int <> 1 THEN
    RAISE EXCEPTION 'clear_owner_pair counts wrong: %', v;
  END IF;
  IF (SELECT assigned_to_user_id FROM companies WHERE id = co2) IS DISTINCT FROM 'pd-u2' THEN
    RAISE EXCEPTION 'an unlinked record lost its owner';
  END IF;

  -- field maps: one kind replaced whole
  n := crm_set_field_maps(a, c.id, 'customer_label',
         '[{"object":"company","remote_key":"label","remote_value":"5"},{"object":"company","remote_key":"label","remote_value":"6"}]', 'pd-u1');
  n := crm_set_field_maps(a, c.id, 'customer_label', '[{"object":"company","remote_key":"label","remote_value":"6"}]', 'pd-u1');
  PERFORM crm_set_field_maps(a, c.id, 'do_not_contact', '[{"object":"person","remote_key":"abc123","remote_value":"1","direction":"push"}]', 'pd-u1');
  SELECT count(*) INTO n FROM crm_field_maps WHERE connection_id = c.id;
  IF n <> 2 THEN RAISE EXCEPTION 'field maps not replaced by kind: %', n; END IF;

  -- issues: new kinds, counts and a page, resolved ones left out
  INSERT INTO crm_sync_issues (organization_id, connection_id, object, remote_id, kind)
  VALUES (a, c.id, 'deal', '701', 'owner_not_paired'), (a, c.id, 'deal', '702', 'owner_not_paired'),
         (a, c.id, 'user', '12', 'member_removed');
  UPDATE crm_sync_issues SET resolved_at = now() WHERE connection_id = c.id AND kind = 'member_removed';
  SELECT count(*) INTO n FROM crm_sync_issue_counts(a, c.id);
  IF n <> 1 OR (SELECT issues FROM crm_sync_issue_counts(a, c.id) WHERE kind = 'owner_not_paired') <> 2 THEN
    RAISE EXCEPTION 'issue counts wrong';
  END IF;
  SELECT count(*) INTO n FROM crm_sync_issue_page(a, c.id, 'owner_not_paired', NULL, 1);
  IF n <> 1 THEN RAISE EXCEPTION 'issue page did not keep its limit'; END IF;

  -- D25: half the budget stops; a stopped day stays stopped; 25% remaining stops
  SELECT s.stop INTO stop_now FROM crm_budget_spend(a, c.id, DATE '2026-12-02', 100, 1000, 900, '{"x-ratelimit-limit":"80"}') s;
  IF stop_now THEN RAISE EXCEPTION 'stopped at 10%%'; END IF;
  SELECT s.stop INTO stop_now FROM crm_budget_spend(a, c.id, DATE '2026-12-02', 400, NULL, 600, NULL) s;
  IF NOT stop_now THEN RAISE EXCEPTION 'did not stop at half the budget'; END IF;
  SELECT s.stop INTO stop_now FROM crm_budget_spend(a, c.id, DATE '2026-12-02', 0, NULL, 999, NULL) s;
  IF NOT stop_now THEN RAISE EXCEPTION 'a stopped day started again'; END IF;
  SELECT s.stop INTO stop_now FROM crm_budget_spend(a, c.id, DATE '2026-12-03', 10, 1000, 240, NULL) s;
  IF NOT stop_now THEN RAISE EXCEPTION 'did not stop at 25%% remaining'; END IF;
  SELECT s.stop INTO stop_now FROM crm_budget_spend(a, c.id, DATE '2026-12-04', 100000, NULL, NULL, NULL) s;
  IF stop_now THEN RAISE EXCEPTION 'stopped with no budget known'; END IF;
  PERFORM crm_set_connection_settings(a, c.id, '{}');
  UPDATE crm_connections SET settings = settings || '{"day_budget_override": 1000}' WHERE id = c.id;
  SELECT s.stop INTO stop_now FROM crm_budget_spend(a, c.id, DATE '2026-12-05', 500, NULL, NULL, NULL) s;
  IF NOT stop_now THEN RAISE EXCEPTION 'the override budget was not used'; END IF;

  -- D23: a deleted deal leaves a tombstone on its pipedrive link; a csv link is left alone
  SELECT * INTO c3 FROM crm_ensure_csv_connection(a);
  INSERT INTO crm_external_ids (organization_id, connection_id, object, sellton_id, remote_id)
  VALUES (a, c3.id, 'deal', d1, 'row-1');
  DELETE FROM deals WHERE id = d1;
  IF (SELECT tombstoned_at FROM crm_external_ids WHERE connection_id = c.id AND remote_id = '701') IS NULL THEN
    RAISE EXCEPTION 'no tombstone on the pipedrive link';
  END IF;
  IF (SELECT tombstoned_at FROM crm_external_ids WHERE connection_id = c3.id AND remote_id = 'row-1') IS NOT NULL THEN
    RAISE EXCEPTION 'a csv link got a tombstone';
  END IF;

  -- sync_metadata is a job kind; disconnect fails the connection's waiting jobs, keeps the secret until cleared
  SELECT id INTO j FROM crm_enqueue_job(a, 'sync_metadata', jsonb_build_object('connection_id', c.id), 'sync_metadata:' || c.id, NULL);
  BEGIN
    PERFORM crm_clear_connection_secret(a, c.id);
    RAISE EXCEPTION 'the secret of an open connection was cleared';
  EXCEPTION WHEN object_not_in_prerequisite_state THEN NULL;
  END;
  c2 := crm_disconnect(a, c.id, 'pd-u1');
  IF c2.status <> 'disconnected' OR c2.secret_ciphertext IS NULL THEN RAISE EXCEPTION 'disconnect wrong'; END IF;
  IF (SELECT status FROM crm_jobs WHERE id = j) <> 'failed' THEN RAISE EXCEPTION 'a waiting job outlived the disconnect'; END IF;
  PERFORM crm_clear_connection_secret(a, c.id);
  IF (SELECT secret_ciphertext FROM crm_connections WHERE id = c.id) IS NOT NULL THEN RAISE EXCEPTION 'secret kept'; END IF;

  -- D37: the same account again reopens the row (links come back); another account is a new row
  c2 := crm_connect(a, 'pipedrive', '9001', 'api_token', '{}', 'pd-u1');
  IF c2.id <> c.id OR c2.status <> 'active' OR c2.disconnected_at IS NOT NULL THEN RAISE EXCEPTION 'reconnect did not reopen'; END IF;
  PERFORM crm_disconnect(a, c.id, 'pd-u1');
  c2 := crm_connect(a, 'pipedrive', '9002', 'api_token', '{}', 'pd-u1');
  IF c2.id = c.id THEN RAISE EXCEPTION 'another account reused the old row'; END IF;

  -- rights: nothing for anon and authenticated
  IF has_table_privilege('authenticated', 'public.crm_user_pairs', 'SELECT')
     OR has_function_privilege('authenticated', 'public.crm_connect(text, text, text, text, jsonb, text)', 'EXECUTE')
     OR has_function_privilege('anon', 'public.crm_set_user_pair(text, uuid, text, text, text)', 'EXECUTE') THEN
    RAISE EXCEPTION 'a role other than service_role has rights';
  END IF;
  RAISE NOTICE '501 contract passed';
END;
$$;
ROLLBACK;
