-- Disposable database only, after 480 to 483 and 501 to 510. Rolled back.
-- docs/CONTRACT_CRM.md 9.13 (510): the one-time state of a sign-in, the limit of unread deliveries, the closing of a
-- connection, maps and pairs saved whole or not at all, rights.
BEGIN;
SET LOCAL TIME ZONE 'UTC';
INSERT INTO organization(id) VALUES ('crm-af-a'), ('crm-af-b') ON CONFLICT DO NOTHING;
INSERT INTO "user"(id, email) VALUES ('af-u1', 'ada@example.com'), ('af-u2', 'ben@example.com') ON CONFLICT DO NOTHING;
INSERT INTO user_organizations(user_id, organization_id, role) VALUES ('af-u1', 'crm-af-a', 'org:admin'), ('af-u2', 'crm-af-a', 'org:member');
INSERT INTO crm_providers (provider, display_name, is_crm) VALUES ('acme_crm', 'Acme CRM', true);

DO $$
DECLARE
  a text := 'crm-af-a'; b text := 'crm-af-b'; h text := encode(sha256('s1'), 'hex');
  c crm_connections; j crm_jobs; n integer; m integer; v jsonb; r record; v_text text;
BEGIN
  -- 1. the state of a sign-in: one use, ten minutes, for what it was made for
  PERFORM crm_oauth_state_create(a, 'af-u1', 'acme_crm', upper(h), 600);
  SELECT * INTO r FROM crm_oauth_state_take(h);
  IF (r.organization_id, r.user_id, r.provider) IS DISTINCT FROM (a, 'af-u1', 'acme_crm') THEN RAISE EXCEPTION 'state: %', r; END IF;
  SELECT count(*) INTO n FROM crm_oauth_state_take(h);
  IF n <> 0 THEN RAISE EXCEPTION 'a state was used twice'; END IF;
  SELECT count(*) INTO n FROM crm_oauth_state_take(NULL);
  IF n <> 0 THEN RAISE EXCEPTION 'no state was taken'; END IF;
  -- an old one is gone and not answered
  PERFORM crm_oauth_state_create(a, 'af-u1', 'acme_crm', h, 600);
  UPDATE crm_oauth_states SET created_at = now() - interval '11 minutes', expires_at = now() - interval '1 minute';
  SELECT count(*) INTO n FROM crm_oauth_state_take(h);
  SELECT count(*) INTO m FROM crm_oauth_states;
  IF n <> 0 OR m <> 0 THEN RAISE EXCEPTION 'an old state: % %', n, m; END IF;
  -- nobody stores more than ten minutes, no sha256, no connector, no workspace, or the same twice
  FOR r IN SELECT * FROM (VALUES (a, 'af-u1', 'acme_crm', h, 601, '22023'), (a, 'af-u1', 'acme_crm', h, 0, '22023'), (a, 'af-u1', 'acme_crm', 'x', 600, '22023'),
      (a, 'af-u1', 'acme_crm', NULL, 600, '22023'), (a, 'af-u1', 'csv', h, 600, '22023'), (a, 'af-u1', NULL, h, 600, '22023'), (a, ' ', 'acme_crm', h, 600, '22023'),
      ('crm-af-none', 'af-u1', 'acme_crm', h, 600, 'P0002')) t(o, u, p, s, secs, code) LOOP
    BEGIN
      PERFORM crm_oauth_state_create(r.o, r.u, r.p, r.s, r.secs);
      RAISE EXCEPTION 'state stored: %', r;
    EXCEPTION WHEN OTHERS THEN
      IF SQLSTATE <> r.code THEN RAISE EXCEPTION 'state %: % %', r, SQLSTATE, SQLERRM; END IF;
    END;
  END LOOP;
  PERFORM crm_oauth_state_create(a, 'af-u1', 'acme_crm', h, 600);
  BEGIN
    PERFORM crm_oauth_state_create(b, 'af-u1', 'acme_crm', h, 600);
    RAISE EXCEPTION 'the same state was stored twice';
  EXCEPTION WHEN unique_violation THEN NULL;
  END;
  BEGIN
    UPDATE crm_oauth_states SET expires_at = created_at + interval '11 minutes';
    RAISE EXCEPTION 'a state may live longer than ten minutes';
  EXCEPTION WHEN check_violation THEN NULL;
  END;
  -- twenty a person, old ones are purged by the next
  FOR n IN 1..30 LOOP PERFORM crm_oauth_state_create(a, 'af-u2', 'acme_crm', encode(sha256(n::text::bytea), 'hex'), 600); END LOOP;
  SELECT count(*) INTO n FROM crm_oauth_states WHERE user_id = 'af-u2';
  IF n <> 20 THEN RAISE EXCEPTION 'open states of a person: %', n; END IF;
  UPDATE crm_oauth_states SET created_at = now() - interval '11 minutes', expires_at = now() - interval '1 minute' WHERE user_id = 'af-u2';
  PERFORM crm_oauth_state_create(a, 'af-u1', 'acme_crm', encode(sha256('new'), 'hex'), 1);
  SELECT count(*) INTO n FROM crm_oauth_states WHERE user_id = 'af-u2';
  IF n <> 0 THEN RAISE EXCEPTION 'old states stay: %', n; END IF;
  UPDATE crm_oauth_states SET created_at = now() - interval '11 minutes', expires_at = now() - interval '1 minute';
  PERFORM crm_sweep_closing();
  SELECT count(*) INTO n FROM crm_oauth_states;
  IF n <> 0 THEN RAISE EXCEPTION 'the sweep leaves old states: %', n; END IF;

  -- 2. the limit of unread deliveries
  c := crm_connect(a, 'acme_crm', '1', 'api_token', '{}', 'af-u1');
  PERFORM crm_set_connection_secret(a, c.id, 'v1:AAAA:BBBB', NULL);
  v := crm_receive_webhook(a, c.id, '{"x":1}', '{"Authorization":"Basic abc","content-type":"application/json"}');
  IF (v->>'stored')::int <> 1 THEN RAISE EXCEPTION 'receive: %', v; END IF;
  SELECT headers INTO v FROM crm_webhook_events WHERE connection_id = c.id;
  IF v <> '{"content-type":"application/json"}' THEN RAISE EXCEPTION 'headers: %', v; END IF;
  INSERT INTO crm_webhook_events (organization_id, connection_id, event_id, raw, headers)
    SELECT a, c.id, 'raw:' || g, '{}', '{}' FROM generate_series(1, crm_webhook_unread_limit() - 2) g;
  -- events the engine read do not count, nor do ended deliveries, nor what was too large long ago
  INSERT INTO crm_webhook_events (organization_id, connection_id, event_id, processed_at, outcome, error_code, received_at)
    SELECT a, c.id, 'raw:old' || g, now(), 'ignored', 'raw_too_large', now() - interval '25 hours' FROM generate_series(1, 50) g;
  INSERT INTO crm_webhook_events (organization_id, connection_id, event_id, object, action, remote_id)
    SELECT a, c.id, 'evt:' || g, 'deal', 'change', g::text FROM generate_series(1, 50) g;
  INSERT INTO crm_webhook_events (organization_id, connection_id, event_id, processed_at, outcome)
    SELECT a, c.id, 'raw:e' || g, now(), 'ignored' FROM generate_series(1, 50) g;
  PERFORM crm_receive_webhook(a, c.id, '{}', NULL);
  BEGIN
    PERFORM crm_receive_webhook(a, c.id, '{}', NULL);
    RAISE EXCEPTION 'the delivery over the limit was stored';
  EXCEPTION WHEN SQLSTATE '54000' THEN
    GET STACKED DIAGNOSTICS v_text = PG_EXCEPTION_DETAIL;
    IF v_text <> 'too_many_unread' THEN RAISE EXCEPTION 'detail: %', v_text; END IF;
  END;
  -- the engine itself still stores
  v := crm_store_webhook_events(a, c.id, '[{"event_id":"evt:new","object":"deal","action":"change","remote_id":"9"}]');
  IF (v->>'stored')::int <> 1 THEN RAISE EXCEPTION 'the engine is limited: %', v; END IF;
  -- one too large to keep counts as well, and is refused over the limit
  UPDATE crm_webhook_events SET processed_at = now(), outcome = 'parsed' WHERE connection_id = c.id AND event_id = 'raw:6';
  v := crm_receive_webhook(a, c.id, repeat('x', 262145), NULL);
  SELECT count(*) INTO n FROM crm_webhook_events WHERE connection_id = c.id AND error_code = 'raw_too_large' AND received_at > now() - interval '1 hour';
  IF n <> 1 THEN RAISE EXCEPTION 'too large: % %', v, n; END IF;
  BEGIN
    PERFORM crm_receive_webhook(a, c.id, repeat('x', 262145), NULL);
    RAISE EXCEPTION 'one too large was stored over the limit';
  EXCEPTION WHEN SQLSTATE '54000' THEN NULL;
  END;
  -- read ones make room
  UPDATE crm_webhook_events SET processed_at = now(), outcome = 'parsed' WHERE connection_id = c.id AND event_id = 'raw:5';
  PERFORM crm_receive_webhook(a, c.id, '{}', NULL);
  BEGIN
    PERFORM crm_receive_webhook(b, c.id, '{}', NULL);
    RAISE EXCEPTION 'another workspace stored one';
  EXCEPTION WHEN no_data_found THEN NULL;
  END;
  BEGIN
    PERFORM crm_receive_webhook(a, c.id, NULL, NULL);
    RAISE EXCEPTION 'nothing was stored';
  EXCEPTION WHEN invalid_parameter_value THEN NULL;
  END;
  DELETE FROM crm_webhook_events WHERE connection_id = c.id;
  DELETE FROM crm_jobs WHERE organization_id = a;

  -- 3. closing: with webhooks made the sign-in is kept for the job
  UPDATE crm_connections SET settings = settings || '{"webhook_ids":["5"],"webhook_url":"https://x.example.com/w"}' WHERE id = c.id;
  INSERT INTO crm_jobs (organization_id, kind, payload, dedupe_key) VALUES (a, 'sync_run', jsonb_build_object('connection_id', c.id), 'sync_run:' || c.id);
  v := crm_close_connection(a, c.id, 'af-u1');
  SELECT * INTO c FROM crm_connections WHERE id = c.id;
  SELECT * INTO j FROM crm_jobs WHERE organization_id = a AND dedupe_key LIKE 'webhook_close:' || c.id || ':%';
  IF v <> jsonb_build_object('closing', true, 'job_id', j.id) OR c.status <> 'disconnected' OR c.secret_ciphertext IS NULL
     OR c.closing_job_id <> j.id OR c.closing_until NOT BETWEEN now() + interval '23 hours' AND now() + interval '24 hours'
     OR c.settings->>'disconnected_by' <> 'af-u1' THEN RAISE EXCEPTION 'closing: % %', v, c; END IF;
  IF j.status <> 'waiting' OR j.kind <> 'webhook_process' OR j.run_after > now() OR j.payload <> jsonb_build_object('source', 'crm_connect',
       'connection_id', c.id, 'workspace_id', a, 'action', 'unregister', 'closing', true) THEN RAISE EXCEPTION 'close job: %', j; END IF;
  SELECT count(*) INTO n FROM crm_jobs WHERE organization_id = a AND kind = 'sync_run' AND status = 'failed' AND error_code = 'disconnected';
  IF n <> 1 THEN RAISE EXCEPTION 'the other jobs go on'; END IF;
  -- twice is once
  IF crm_close_connection(a, c.id, 'af-u1') <> v THEN RAISE EXCEPTION 'closed twice'; END IF;
  -- the job waits or runs: kept
  IF crm_sweep_closing() <> 0 THEN RAISE EXCEPTION 'swept while the job waits'; END IF;
  UPDATE crm_jobs SET status = 'running' WHERE id = j.id;
  IF crm_sweep_closing() <> 0 THEN RAISE EXCEPTION 'swept while the job runs'; END IF;
  SELECT count(*) INTO n FROM crm_connections WHERE id = c.id AND secret_ciphertext IS NOT NULL;
  IF n <> 1 THEN RAISE EXCEPTION 'cleared too early'; END IF;
  -- it ended, also with a fault: cleared
  UPDATE crm_jobs SET status = 'failed', finished_at = now() WHERE id = j.id;
  IF crm_sweep_closing() <> 1 OR crm_sweep_closing() <> 0 THEN RAISE EXCEPTION 'not swept once'; END IF;
  SELECT * INTO c FROM crm_connections WHERE id = c.id;
  IF c.secret_ciphertext IS NOT NULL OR c.closing_until IS NOT NULL OR c.closing_job_id IS NOT NULL THEN RAISE EXCEPTION 'left: %', c; END IF;

  -- a day is the longest, also when the job never ran
  c := crm_connect(a, 'acme_crm', '1', 'api_token', '{}', 'af-u1');
  PERFORM crm_set_connection_secret(a, c.id, 'v1:AAAA:BBBB', NULL);
  v := crm_close_connection(a, c.id, 'af-u1');
  UPDATE crm_connections SET closing_until = now() - interval '1 second' WHERE id = c.id;
  IF crm_sweep_closing() <> 1 THEN RAISE EXCEPTION 'kept for more than a day'; END IF;
  SELECT count(*) INTO n FROM crm_jobs WHERE id = (v->>'job_id')::uuid AND status = 'failed' AND error_code = 'disconnected';
  IF n <> 1 THEN RAISE EXCEPTION 'the late job still waits'; END IF;

  -- a connection that comes back: not closing any more, the job does not run
  c := crm_connect(a, 'acme_crm', '1', 'api_token', '{}', 'af-u1');
  PERFORM crm_set_connection_secret(a, c.id, 'v1:AAAA:CCCC', NULL);
  v := crm_close_connection(a, c.id, 'af-u1');
  c := crm_connect(a, 'acme_crm', '1', 'api_token', '{}', 'af-u1');
  IF c.status <> 'active' OR c.closing_until IS NOT NULL OR c.closing_job_id IS NOT NULL OR c.secret_ciphertext IS NULL THEN RAISE EXCEPTION 'came back: %', c; END IF;
  SELECT * INTO j FROM crm_jobs WHERE id = (v->>'job_id')::uuid;
  IF j.status <> 'failed' OR j.error_code <> 'reconnected' THEN RAISE EXCEPTION 'its job: %', j; END IF;
  UPDATE crm_jobs SET status = 'done' WHERE id = j.id;
  IF crm_sweep_closing() <> 0 THEN RAISE EXCEPTION 'an open connection was swept'; END IF;
  SELECT count(*) INTO n FROM crm_connections WHERE id = c.id AND secret_ciphertext IS NOT NULL;
  IF n <> 1 THEN RAISE EXCEPTION 'an open connection lost its sign-in'; END IF;

  -- it came back while the job ran, and is closed again: a job of its own, and the sign-in waits for that one
  v := crm_close_connection(a, c.id, 'af-u1');
  UPDATE crm_jobs SET status = 'running' WHERE id = (v->>'job_id')::uuid;
  c := crm_connect(a, 'acme_crm', '1', 'api_token', '{}', 'af-u1');
  SELECT count(*) INTO n FROM crm_jobs WHERE id = (v->>'job_id')::uuid AND status = 'running';
  IF n <> 1 THEN RAISE EXCEPTION 'a running job was ended'; END IF;
  PERFORM pg_sleep(0.002);
  v_text := crm_close_connection(a, c.id, 'af-u1')->>'job_id';
  SELECT * INTO j FROM crm_jobs WHERE id = v_text::uuid;
  IF j.id IS NULL OR j.id = (v->>'job_id')::uuid OR j.status <> 'waiting' THEN RAISE EXCEPTION 'closed again with the old job: %', j; END IF;
  UPDATE crm_jobs SET status = 'done' WHERE id = (v->>'job_id')::uuid;
  IF crm_sweep_closing() <> 0 THEN RAISE EXCEPTION 'cleared before the second job ended'; END IF;
  UPDATE crm_jobs SET status = 'done' WHERE id = j.id;
  IF crm_sweep_closing() <> 1 THEN RAISE EXCEPTION 'not cleared after the second job'; END IF;
  c := crm_connect(a, 'acme_crm', '1', 'api_token', '{}', 'af-u1');
  PERFORM crm_set_connection_secret(a, c.id, 'v1:AAAA:CCDD', NULL);

  -- webhooks in the making: the unregister waits for a worker's whole time
  UPDATE crm_connections SET settings = settings - 'webhook_ids' - 'webhook_url' WHERE id = c.id;
  INSERT INTO crm_jobs (organization_id, kind, payload, dedupe_key, status) VALUES (a, 'webhook_process', jsonb_build_object('connection_id', c.id, 'action', 'register'), 'webhook_setup:' || c.id, 'running');
  v := crm_close_connection(a, c.id, 'af-u1');
  SELECT * INTO j FROM crm_jobs WHERE id = (v->>'job_id')::uuid;
  IF j.run_after <> now() + interval '10 minutes' THEN RAISE EXCEPTION 'in the making: %', j; END IF;
  UPDATE crm_jobs SET status = 'done' WHERE organization_id = a;
  PERFORM crm_sweep_closing();

  -- nothing to remove, or a sign-in that does not work: cleared at once
  c := crm_connect(a, 'acme_crm', '1', 'api_token', '{}', 'af-u1');
  PERFORM crm_set_connection_secret(a, c.id, 'v1:AAAA:DDDD', NULL);
  IF crm_close_connection(a, c.id, 'af-u1') <> '{"closing":false,"job_id":null}' THEN RAISE EXCEPTION 'nothing to remove'; END IF;
  SELECT count(*) INTO n FROM crm_connections WHERE id = c.id AND status = 'disconnected' AND secret_ciphertext IS NULL AND closing_until IS NULL;
  IF n <> 1 THEN RAISE EXCEPTION 'not cleared at once'; END IF;
  c := crm_connect(a, 'acme_crm', '1', 'api_token', '{"webhook_ids":["5"]}', 'af-u1');
  PERFORM crm_set_connection_secret(a, c.id, 'v1:AAAA:EEEE', NULL);
  UPDATE crm_connections SET status = 'needs_reconnect' WHERE id = c.id;
  IF crm_close_connection(a, c.id, 'af-u1')->>'closing' <> 'false' THEN RAISE EXCEPTION 'waits for a sign-in that does not work'; END IF;
  -- both sides: no sign-in and no job here, and what was made there is still named for the next connect
  SELECT * INTO c FROM crm_connections WHERE id = c.id;
  IF c.secret_ciphertext IS NOT NULL OR c.closing_until IS NOT NULL OR c.settings->'webhook_ids' <> '["5"]' THEN RAISE EXCEPTION 'needs a sign-in: %', c; END IF;
  BEGIN
    PERFORM crm_close_connection(b, c.id, 'af-u1');
    RAISE EXCEPTION 'another workspace closed it';
  EXCEPTION WHEN no_data_found THEN NULL;
  END;

  -- 4. maps: whole or not at all
  c := crm_connect(a, 'acme_crm', '1', 'api_token', '{}', 'af-u1');
  PERFORM crm_set_remote_metadata(a, c.id, '{"fields":{"person":[{"key":"consent","options":[{"id":"1"}]}]}}');
  v := crm_save_connection_maps(a, c.id, '{"watch_signals":false,"pull_filter_remote_id":"7"}',
         '[{"kind":"linkedin_field","rows":[{"object":"person","remote_key":"li"}]},{"kind":"customer_label","rows":[{"object":"company","remote_key":"label","remote_value":"5"}]}]', 'af-u1');
  SELECT count(*) INTO n FROM crm_field_maps WHERE connection_id = c.id;
  IF n <> 2 OR v->>'pull_filter_remote_id' <> '7' THEN RAISE EXCEPTION 'maps: % %', n, v; END IF;
  BEGIN
    PERFORM crm_save_connection_maps(a, c.id, '{"pull_filter_remote_id":"8"}',
         '[{"kind":"linkedin_field","rows":[]},{"kind":"do_not_contact","rows":[{"object":"nothing","remote_key":"consent","direction":"push"}]}]', 'af-u1');
    RAISE EXCEPTION 'a bad map was saved';
  EXCEPTION WHEN check_violation OR invalid_parameter_value THEN NULL;
  END;
  SELECT count(*) INTO n FROM crm_field_maps WHERE connection_id = c.id;
  SELECT settings->>'pull_filter_remote_id' INTO v_text FROM crm_connections WHERE id = c.id;
  IF n <> 2 OR v_text <> '7' THEN RAISE EXCEPTION 'half saved: % %', n, v_text; END IF;
  FOR r IN SELECT * FROM (VALUES ('{"made_up":1}', '[]'), ('{}', '{}'), ('{}', '[1]'), ('{}', '[{"rows":[]}]'), ('{}', '[{"kind":"label","rows":[]},{"kind":"label","rows":[]}]'), ('{}', NULL)) t(s, k) LOOP
    BEGIN
      PERFORM crm_save_connection_maps(a, c.id, r.s::jsonb, r.k::jsonb, 'af-u1');
      RAISE EXCEPTION 'saved: %', r;
    EXCEPTION WHEN invalid_parameter_value THEN NULL;
    END;
  END LOOP;

  -- pairs the same
  INSERT INTO crm_user_pairs (organization_id, connection_id, remote_user_id, name) VALUES (a, c.id, '11', 'Ada'), (a, c.id, '12', 'Ben');
  IF crm_set_user_pairs(a, c.id, '[{"remote_user_id":"11","sellton_user_id":"af-u1"},{"remote_user_id":"12","sellton_user_id":null}]', 'af-u1') <> 2 THEN RAISE EXCEPTION 'pairs'; END IF;
  SELECT count(*) INTO n FROM crm_user_pairs WHERE connection_id = c.id AND confirmed_at IS NOT NULL AND (remote_user_id = '11') = (sellton_user_id IS NOT NULL);
  IF n <> 2 THEN RAISE EXCEPTION 'pairs saved: %', n; END IF;
  BEGIN
    PERFORM crm_set_user_pairs(a, c.id, '[{"remote_user_id":"11","sellton_user_id":null},{"remote_user_id":"99","sellton_user_id":null}]', 'af-u1');
    RAISE EXCEPTION 'an unknown user was paired';
  EXCEPTION WHEN no_data_found THEN NULL;
  END;
  SELECT sellton_user_id INTO v_text FROM crm_user_pairs WHERE connection_id = c.id AND remote_user_id = '11';
  IF v_text IS DISTINCT FROM 'af-u1' THEN RAISE EXCEPTION 'half the pairs: %', v_text; END IF;
  BEGIN
    PERFORM crm_set_user_pairs(a, c.id, '[]', 'af-u1');
    RAISE EXCEPTION 'no pairs were saved';
  EXCEPTION WHEN invalid_parameter_value THEN NULL;
  END;

  -- rights
  FOR r IN SELECT p.oid::regprocedure::text AS f FROM pg_proc p JOIN pg_namespace s ON s.oid = p.pronamespace WHERE s.nspname = 'public'
            AND p.proname IN ('crm_oauth_state_create', 'crm_oauth_state_take', 'crm_webhook_unread_limit', 'crm_receive_webhook', 'crm_close_connection',
                              'crm_sweep_closing', 'crm_save_connection_maps', 'crm_set_user_pairs', 'crm_end_closing') LOOP
    IF has_function_privilege('anon', r.f, 'EXECUTE') OR has_function_privilege('authenticated', r.f, 'EXECUTE') THEN RAISE EXCEPTION 'rights: %', r.f; END IF;
  END LOOP;
  IF has_table_privilege('anon', 'crm_oauth_states', 'SELECT') OR has_table_privilege('authenticated', 'crm_oauth_states', 'SELECT')
     OR NOT (SELECT relrowsecurity FROM pg_class WHERE oid = 'public.crm_oauth_states'::regclass) THEN RAISE EXCEPTION 'table rights'; END IF;
END;
$$;
ROLLBACK;
SELECT 'crm app fixes contract ok';
