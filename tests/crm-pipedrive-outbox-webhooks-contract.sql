-- Disposable database only, after 480 to 483, 501 and 502. Rolled back.
-- docs/CONTRACT_CRM.md 9.5 (502): the outbox (fold, claim, echo, finish, back-off, failed issue), webhook events,
-- audit and history, reconcile with the 2% stop, record links, purge; a second workspace never reached.
BEGIN;
SET LOCAL TIME ZONE 'UTC';
INSERT INTO organization(id) VALUES ('crm-pd2-a'), ('crm-pd2-b') ON CONFLICT DO NOTHING;
INSERT INTO "user"(id, email) VALUES ('pd2-u1', 'ada@example.com') ON CONFLICT DO NOTHING;
INSERT INTO user_organizations(user_id, organization_id, role) VALUES ('pd2-u1', 'crm-pd2-a', 'org:admin');

DO $$
DECLARE
  a text := 'crm-pd2-a';
  b text := 'crm-pd2-b';
  c public.crm_connections; cb public.crm_connections;
  v jsonb; n integer; k1 uuid := gen_random_uuid(); k2 uuid := gen_random_uuid(); co uuid;
  o public.crm_sync_outbox; ids bigint[]; v_run uuid; i integer; e bigint; nm text;
BEGIN
  c := crm_connect(a, 'pipedrive', '7001', 'api_token', '{}', 'pd2-u1');
  cb := crm_connect(b, 'pipedrive', '7002', 'api_token', '{}', NULL);

  -- outbox: two changes of one record fold into one waiting row; create wins; one push job
  v := crm_outbox_add(a, c.id, jsonb_build_array(
         jsonb_build_object('object', 'deal', 'sellton_id', k1, 'operation', 'update', 'fields', jsonb_build_array('stage')),
         jsonb_build_object('object', 'deal', 'sellton_id', k2, 'operation', 'create', 'fields', jsonb_build_array('name'))));
  IF (v->>'added')::int <> 2 OR NOT (v->>'job_queued')::boolean THEN RAISE EXCEPTION 'outbox add: %', v; END IF;
  v := crm_outbox_add(a, c.id, jsonb_build_array(
         jsonb_build_object('object', 'deal', 'sellton_id', k1, 'operation', 'create', 'fields', jsonb_build_array('amount'))));
  SELECT * INTO o FROM crm_sync_outbox WHERE sellton_id = k1;
  IF o.operation <> 'create' OR o.fields <> ARRAY['amount', 'stage'] THEN RAISE EXCEPTION 'not folded: % %', o.operation, o.fields; END IF;
  SELECT count(*) INTO n FROM crm_sync_outbox WHERE connection_id = c.id;
  IF n <> 2 THEN RAISE EXCEPTION 'a second waiting row for one record'; END IF;
  SELECT count(*) INTO n FROM crm_jobs WHERE organization_id = a AND kind = 'sync_push' AND status = 'waiting';
  IF n <> 1 THEN RAISE EXCEPTION 'push jobs: %', n; END IF;
  BEGIN
    PERFORM crm_outbox_add(b, c.id, '[]');
    RAISE EXCEPTION 'workspace b wrote to a''s outbox';
  EXCEPTION WHEN no_data_found THEN NULL;
  END;

  -- paused: nothing claimed; active: claimed in flight, once
  PERFORM crm_set_connection_paused(a, c.id, true);
  SELECT count(*) INTO n FROM crm_outbox_claim(a, c.id, 100);
  IF n <> 0 THEN RAISE EXCEPTION 'claimed while paused'; END IF;
  PERFORM crm_set_connection_paused(a, c.id, false);
  -- ids[1] = k1's row, ids[2] = k2's row (the claim order follows run_after and id, not the record)
  SELECT array_agg(x.id ORDER BY (x.sellton_id = k2)) INTO ids FROM crm_outbox_claim(a, c.id, 100) x;
  IF cardinality(ids) <> 2 THEN RAISE EXCEPTION 'claimed % rows', cardinality(ids); END IF;
  SELECT count(*) INTO n FROM crm_outbox_claim(a, c.id, 100);
  IF n <> 0 THEN RAISE EXCEPTION 'claimed twice'; END IF;

  -- a change while in flight waits as a new row; echo: in flight, or the same hash
  PERFORM crm_outbox_add(a, c.id, jsonb_build_array(jsonb_build_object('object', 'deal', 'sellton_id', k2, 'fields', jsonb_build_array('stage'))));
  INSERT INTO crm_external_ids (organization_id, connection_id, object, sellton_id, remote_id, field_hash)
  VALUES (a, c.id, 'deal', k1, 'd-1', 'hash-old');
  SELECT count(*) INTO n FROM crm_echo_check(a, c.id, 'deal', '[{"remote_id":"d-1","raw_hash":"other"}]') x WHERE x.echo AND x.in_flight;
  IF n <> 1 THEN RAISE EXCEPTION 'an in-flight push was not an echo'; END IF;

  -- finish: k1 done (its link gets the pushed hash); k2 fails and folds into its waiting twin
  v := crm_outbox_finish(a, c.id, jsonb_build_array(
         jsonb_build_object('id', ids[1], 'ok', true, 'remote_id', 'd-1', 'pushed_hash', 'hash-new'),
         jsonb_build_object('id', ids[2], 'ok', false, 'error_code', 'http_500')));
  IF (v->>'done')::int <> 1 OR (v->>'folded')::int <> 1 THEN RAISE EXCEPTION 'finish: %', v; END IF;
  IF (SELECT field_hash FROM crm_external_ids WHERE connection_id = c.id AND remote_id = 'd-1') <> 'hash-new' THEN
    RAISE EXCEPTION 'the link did not take the pushed hash';
  END IF;
  SELECT count(*) INTO n FROM crm_echo_check(a, c.id, 'deal', '[{"remote_id":"d-1","raw_hash":"hash-new"},{"remote_id":"d-9","raw_hash":"x"}]') x WHERE x.echo;
  IF n <> 1 THEN RAISE EXCEPTION 'echo by hash wrong'; END IF;
  SELECT * INTO o FROM crm_sync_outbox WHERE sellton_id = k2 AND status = 'waiting';
  IF o.operation <> 'create' OR o.attempts <> 1 OR NOT ('name' = ANY (o.fields)) THEN RAISE EXCEPTION 'twin fold wrong'; END IF;

  -- back-off then failed with one issue at the fourth failure
  FOR i IN 1..3 LOOP
    UPDATE crm_sync_outbox SET run_after = now() - interval '1 second' WHERE id = o.id;
    SELECT array_agg(id) INTO ids FROM crm_outbox_claim(a, c.id, 100);
    v := crm_outbox_finish(a, c.id, jsonb_build_array(jsonb_build_object('id', o.id, 'ok', false, 'error_code', 'http_500')));
  END LOOP;
  SELECT * INTO o FROM crm_sync_outbox WHERE id = o.id;
  IF o.status <> 'failed' OR o.attempts <> 4 THEN RAISE EXCEPTION 'not failed after 4: % %', o.status, o.attempts; END IF;
  SELECT count(*) INTO n FROM crm_sync_issues WHERE connection_id = c.id AND kind = 'push_failed' AND sellton_id = k2;
  IF n <> 1 THEN RAISE EXCEPTION 'push_failed issues: %', n; END IF;

  -- a stale in-flight row comes back
  PERFORM crm_outbox_add(a, c.id, jsonb_build_array(jsonb_build_object('object', 'company', 'sellton_id', k1)));
  SELECT id INTO e FROM crm_outbox_claim(a, c.id, 1);
  UPDATE crm_sync_outbox SET in_flight_until = now() - interval '1 second' WHERE id = e;
  SELECT count(*) INTO n FROM crm_outbox_claim(a, c.id, 1) WHERE id = e;
  IF n <> 1 THEN RAISE EXCEPTION 'a stale in-flight row did not come back'; END IF;

  -- a tombstoned record and a disconnected connection take nothing
  INSERT INTO crm_external_ids (organization_id, connection_id, object, sellton_id, remote_id, tombstoned_at)
  VALUES (a, c.id, 'person', k2, 'p-1', now());
  v := crm_outbox_add(a, c.id, jsonb_build_array(jsonb_build_object('object', 'person', 'sellton_id', k2)));
  IF (v->>'added')::int <> 0 THEN RAISE EXCEPTION 'a tombstoned record was queued'; END IF;

  -- the sweep: a linked company changed after its last pull gets an update row; a fresh pull does not
  INSERT INTO companies (organization_id, name, updated_at) VALUES (a, 'PD2 Sweep Co', now()) RETURNING id INTO co;
  INSERT INTO crm_external_ids (organization_id, connection_id, object, sellton_id, remote_id, last_pulled_at, created_at)
  VALUES (a, c.id, 'company', co, 'org-sw', now() - interval '2 hours', now() - interval '3 hours');
  INSERT INTO companies (organization_id, name, updated_at) VALUES (a, 'PD2 Fresh Co', now()) RETURNING id INTO k1;
  INSERT INTO crm_external_ids (organization_id, connection_id, object, sellton_id, remote_id, last_pulled_at, created_at)
  VALUES (a, c.id, 'company', k1, 'org-fr', now(), now() - interval '3 hours');
  v := crm_outbox_sweep(a, c.id, 1000);
  IF (v->>'added')::int <> 1 THEN RAISE EXCEPTION 'sweep: %', v; END IF;
  SELECT count(*) INTO n FROM crm_sync_outbox WHERE sellton_id = co AND status = 'waiting';
  IF n <> 1 THEN RAISE EXCEPTION 'sweep did not queue the changed company'; END IF;
  v := crm_outbox_sweep(a, c.id, 1000);
  IF (v->>'added')::int <> 0 THEN RAISE EXCEPTION 'sweep queued a waiting record twice'; END IF;
  DELETE FROM crm_external_ids WHERE connection_id = c.id AND remote_id IN ('org-sw', 'org-fr');
  -- the sweep: a deal made in Sellton in the push pipeline gets a create row; a pulled one does not
  INSERT INTO deals (organization_id, company_id, name, stage) VALUES (a, co, 'PD2 Sellton deal', 'LEAD') RETURNING id INTO k2;
  PERFORM crm_set_connection_settings(a, c.id, jsonb_build_object('push_pipeline_id', (SELECT pipeline_id FROM deals WHERE id = k2)));
  INSERT INTO deals (organization_id, company_id, name, stage, source_kind) VALUES (a, k1, 'PD2 pulled deal', 'LEAD', 'crm_sync');
  UPDATE crm_connections SET created_at = now() - interval '1 day' WHERE id = c.id;
  v := crm_outbox_sweep(a, c.id, 1000);
  SELECT count(*) INTO n FROM crm_sync_outbox WHERE connection_id = c.id AND object = 'deal' AND operation = 'create' AND status = 'waiting';
  IF (v->>'added')::int <> 1 OR n <> 1 OR NOT EXISTS (SELECT 1 FROM crm_sync_outbox WHERE sellton_id = k2 AND operation = 'create') THEN
    RAISE EXCEPTION 'sweep of unlinked deals: % %', v, n;
  END IF;

  -- webhooks: the receiver's check, store once, claim, finish
  PERFORM crm_set_webhook_credentials(a, c.id, 'sellton', repeat('ab', 32), '["w1","w2"]');
  SELECT count(*) INTO n FROM crm_webhook_connection(c.id, 'sellton', repeat('AB', 32));
  IF n <> 1 THEN RAISE EXCEPTION 'the right password was refused'; END IF;
  SELECT count(*) INTO n FROM crm_webhook_connection(c.id, 'sellton', repeat('cd', 32));
  IF n <> 0 THEN RAISE EXCEPTION 'a wrong password was taken'; END IF;
  v := crm_store_webhook_events(a, c.id,
         '[{"event_id":"e1","object":"deal","action":"change","remote_id":"d-1","change_source":"api"},
           {"event_id":"e1","object":"deal","action":"change","remote_id":"d-1"},
           {"event_id":"e2","object":"person","action":"merge","remote_id":"p-2","merged_into_remote_id":"p-3"}]');
  IF (v->>'stored')::int <> 2 OR NOT (v->>'job_queued')::boolean THEN RAISE EXCEPTION 'store: %', v; END IF;
  v := crm_store_webhook_events(a, c.id, '[{"event_id":"e2","object":"person","action":"merge","remote_id":"p-2"}]');
  IF (v->>'stored')::int <> 0 THEN RAISE EXCEPTION 'a duplicate event was stored'; END IF;
  SELECT array_agg(id ORDER BY id) INTO ids FROM crm_claim_webhook_events(a, c.id, 500);
  IF cardinality(ids) <> 2 THEN RAISE EXCEPTION 'claimed events: %', cardinality(ids); END IF;
  SELECT count(*) INTO n FROM crm_claim_webhook_events(a, c.id, 500);
  IF n <> 0 THEN RAISE EXCEPTION 'events claimed twice'; END IF;
  n := crm_finish_webhook_events(a, c.id, jsonb_build_array(jsonb_build_object('id', ids[1], 'outcome', 'echo'),
                                                            jsonb_build_object('id', ids[2], 'outcome', 'applied')));
  IF n <> 2 THEN RAISE EXCEPTION 'finished events: %', n; END IF;

  -- audit and history; a run of another connection is refused
  INSERT INTO crm_sync_runs (organization_id, connection_id, mode) VALUES (a, c.id, 'push') RETURNING id INTO v_run;
  n := crm_audit_write(a, c.id, v_run, jsonb_build_array(
         jsonb_build_object('object', 'deal', 'sellton_id', k1, 'remote_id', 'd-1', 'field', 'stage', 'before', 'LEAD', 'after', repeat('x', 900), 'direction', 'push')));
  SELECT count(*) INTO n FROM crm_sync_history(a, 'deal', k1, 10) h WHERE h.provider = 'pipedrive' AND length(h.after_value) = 500;
  IF n <> 1 THEN RAISE EXCEPTION 'history wrong'; END IF;
  SELECT count(*) INTO n FROM crm_sync_history(b, 'deal', k1, 10);
  IF n <> 0 THEN RAISE EXCEPTION 'workspace b read a''s history'; END IF;
  BEGIN
    PERFORM crm_audit_write(b, cb.id, v_run, '[]');
    RAISE EXCEPTION 'another connection''s run was taken';
  EXCEPTION WHEN no_data_found THEN NULL;
  END;

  -- reconcile: 10 companies linked an hour ago, 9 seen: 10% missing stops at 2%, marks at 20%
  FOR i IN 1..10 LOOP
    INSERT INTO crm_external_ids (organization_id, connection_id, object, sellton_id, remote_id, created_at)
    VALUES (a, c.id, 'company', gen_random_uuid(), 'org-' || i, now() - interval '1 hour');
  END LOOP;
  INSERT INTO crm_sync_runs (organization_id, connection_id, mode, objects) VALUES (a, c.id, 'reconcile', ARRAY['company'])
  RETURNING id INTO v_run;
  INSERT INTO crm_sync_records (organization_id, connection_id, run_id, object, remote_id)
  SELECT a, c.id, v_run, 'company', 'org-' || g FROM generate_series(1, 9) g;
  v := crm_reconcile_finish(a, c.id, v_run, 'company');
  IF NOT (v->>'stopped')::boolean OR (v->>'missing')::int <> 1 THEN RAISE EXCEPTION 'reconcile at 2%%: %', v; END IF;
  SELECT count(*) INTO n FROM crm_external_ids WHERE connection_id = c.id AND remote_deleted_at IS NOT NULL;
  IF n <> 0 THEN RAISE EXCEPTION 'marked deleted over the stop'; END IF;
  v := crm_reconcile_finish(a, c.id, v_run, 'company', 0.2);
  IF (v->>'marked')::int <> 1 THEN RAISE EXCEPTION 'reconcile at 20%%: %', v; END IF;
  IF (SELECT remote_deleted_at FROM crm_external_ids WHERE connection_id = c.id AND remote_id = 'org-10') IS NULL THEN
    RAISE EXCEPTION 'org-10 not marked deleted';
  END IF;
  SELECT count(*) INTO n FROM crm_sync_issues WHERE run_id = v_run AND kind IN ('reconcile_stopped', 'remote_deleted');
  IF n <> 2 THEN RAISE EXCEPTION 'reconcile issues: %', n; END IF;

  -- record links: the remote owner's name and whether it is paired
  INSERT INTO companies (organization_id, name) VALUES (a, 'PD2 Link Co') RETURNING id INTO co;
  INSERT INTO crm_external_ids (organization_id, connection_id, object, sellton_id, remote_id, remote_owner_id)
  VALUES (a, c.id, 'company', co, 'org-77', '13');
  INSERT INTO crm_user_pairs (organization_id, connection_id, remote_user_id, name) VALUES (a, c.id, '13', 'Anna Klein');
  SELECT remote_owner_name INTO nm FROM crm_record_links(a, 'company', ARRAY[co]) WHERE NOT owner_paired;
  IF nm IS DISTINCT FROM 'Anna Klein' THEN RAISE EXCEPTION 'record link owner: %', nm; END IF;
  SELECT count(*) INTO n FROM crm_record_links(b, 'company', ARRAY[co]);
  IF n <> 0 THEN RAISE EXCEPTION 'workspace b read a''s links'; END IF;

  -- purge: old events, finished outbox rows, audit, payloads; new rows stay
  UPDATE crm_webhook_events SET received_at = now() - interval '15 days' WHERE id = ids[1];
  UPDATE crm_sync_outbox SET finished_at = now() - interval '31 days' WHERE status = 'failed';
  UPDATE crm_sync_audit SET created_at = now() - interval '91 days';
  INSERT INTO crm_sync_records (organization_id, connection_id, run_id, object, remote_id, payload, created_at)
  VALUES (a, c.id, v_run, 'company', 'org-old', '{"name":"x"}', now() - interval '15 days');
  v := purge_crm_sync(a, now(), 1000);
  IF (v->>'webhook_events')::int <> 1 OR (v->>'outbox')::int <> 1 OR (v->>'audit')::int <> 1 OR (v->>'payloads_cut')::int <> 1 THEN
    RAISE EXCEPTION 'purge: %', v;
  END IF;
  SELECT count(*) INTO n FROM crm_webhook_events WHERE connection_id = c.id;
  IF n <> 1 THEN RAISE EXCEPTION 'purge took a fresh event'; END IF;

  -- a disconnected connection: events and outbox rows dropped
  PERFORM crm_disconnect(a, c.id, 'pd2-u1');
  v := crm_store_webhook_events(a, c.id, '[{"event_id":"e9","object":"deal","action":"change","remote_id":"d-1"}]');
  IF (v->>'stored')::int <> 0 OR (v->>'dropped')::int <> 1 THEN RAISE EXCEPTION 'stored for a disconnected connection'; END IF;
  v := crm_outbox_add(a, c.id, jsonb_build_array(jsonb_build_object('object', 'deal', 'sellton_id', k1)));
  IF (v->>'added')::int <> 0 THEN RAISE EXCEPTION 'queued for a disconnected connection'; END IF;

  IF has_table_privilege('authenticated', 'public.crm_sync_outbox', 'SELECT')
     OR has_function_privilege('anon', 'public.crm_webhook_connection(uuid, text, text)', 'EXECUTE')
     OR has_function_privilege('authenticated', 'public.crm_outbox_add(text, uuid, jsonb)', 'EXECUTE') THEN
    RAISE EXCEPTION 'a role other than service_role has rights';
  END IF;
  RAISE NOTICE '502 contract passed';
END;
$$;
ROLLBACK;
