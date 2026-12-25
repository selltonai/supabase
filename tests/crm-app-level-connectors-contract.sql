-- Disposable database only, after 480 to 483 and 501 to 510 and 546. Rolled back.
-- 546 (PLAN_HUBSPOT_CONNECTOR_2026_12_12.md E1, E2, E4): the three connector settings, crm_connect checked (one account
-- per workspace, one CRM per workspace), the app-level delivery split by account, and the closing job of a connector that
-- undoes its install. The connector here is a made-up one (vendor neutral); the seeded rows are checked once.
BEGIN;
SET LOCAL TIME ZONE 'UTC';
INSERT INTO organization(id) VALUES ('crm-al-a'), ('crm-al-b'), ('crm-al-c'), ('crm-al-d') ON CONFLICT DO NOTHING;
INSERT INTO "user"(id, email) VALUES ('al-u1', 'ada@example.com') ON CONFLICT DO NOTHING;
INSERT INTO user_organizations(user_id, organization_id, role) VALUES
  ('al-u1', 'crm-al-a', 'org:admin'), ('al-u1', 'crm-al-b', 'org:admin'), ('al-u1', 'crm-al-c', 'org:admin'),
  ('al-u1', 'crm-al-d', 'org:admin');
INSERT INTO crm_providers (provider, display_name, is_crm, one_workspace_per_account, app_webhook_account_key,
                           uninstall_at_close)
VALUES ('app_crm', 'App CRM', true, true, 'accountRef', true), ('plain_crm', 'Plain CRM', true, false, NULL, false),
  ('plain2_crm', 'Plain CRM 2', true, false, NULL, false);

DO $$
DECLARE
  a text := 'crm-al-a'; b text := 'crm-al-b'; c3 text := 'crm-al-c'; d text := 'crm-al-d';
  c crm_connections; c2 crm_connections; p crm_connections; v jsonb; n integer; v_text text; r record;
BEGIN
  -- 1. the seeded settings: only hubspot has them
  SELECT * INTO r FROM crm_providers WHERE provider = 'hubspot';
  IF (r.one_workspace_per_account, r.app_webhook_account_key, r.uninstall_at_close) IS DISTINCT FROM (true, 'portalId', true) THEN
    RAISE EXCEPTION 'hubspot settings: %', r;
  END IF;
  SELECT * INTO r FROM crm_providers WHERE provider = 'pipedrive';
  IF (r.one_workspace_per_account, r.app_webhook_account_key, r.uninstall_at_close) IS DISTINCT FROM (false, NULL::text, false) THEN
    RAISE EXCEPTION 'pipedrive settings changed: %', r;
  END IF;
  BEGIN
    UPDATE crm_providers SET app_webhook_account_key = 'bad key' WHERE provider = 'app_crm';
    RAISE EXCEPTION 'a key with a space was taken';
  EXCEPTION WHEN check_violation THEN NULL;
  END;

  -- 2. one account, one workspace (H5)
  c := crm_connect(a, 'app_crm', ' 9001 ', 'oauth', '{}', 'al-u1');
  IF c.remote_account_id <> '9001' OR c.organization_id <> a THEN RAISE EXCEPTION 'connect: %', c; END IF;
  BEGIN
    PERFORM crm_connect(b, 'app_crm', '9001', 'oauth', '{}', 'al-u1');
    RAISE EXCEPTION 'one account in two workspaces';
  EXCEPTION WHEN SQLSTATE '55000' THEN
    GET STACKED DIAGNOSTICS v_text = PG_EXCEPTION_DETAIL;
    IF v_text <> 'account_in_other_workspace' THEN RAISE EXCEPTION 'detail: %', v_text; END IF;
  END;
  -- the same workspace again is the reconnect of crm_connect: its own row comes back
  c2 := crm_connect(a, 'app_crm', '9001', 'oauth', '{"x":1}', 'al-u1');
  IF c2.id <> c.id THEN RAISE EXCEPTION 'a reconnect made a second row'; END IF;
  -- a needs_reconnect connection still holds the account
  UPDATE crm_connections SET status = 'needs_reconnect' WHERE id = c.id;
  BEGIN
    PERFORM crm_connect(b, 'app_crm', '9001', 'oauth', '{}', 'al-u1');
    RAISE EXCEPTION 'an account that needs a new sign-in was taken by another workspace';
  EXCEPTION WHEN SQLSTATE '55000' THEN NULL;
  END;
  -- disconnected, the account is free
  PERFORM crm_disconnect(a, c.id, 'al-u1');
  c2 := crm_connect(b, 'app_crm', '9001', 'oauth', '{}', 'al-u1');
  IF c2.organization_id <> b THEN RAISE EXCEPTION 'the free account was not taken'; END IF;
  -- a connector without the setting keeps today's rule: one account in two workspaces
  PERFORM crm_connect(c3, 'plain_crm', '77', 'api_token', '{}', 'al-u1');
  PERFORM crm_connect(d, 'plain_crm', '77', 'api_token', '{}', 'al-u1');
  SELECT count(*) INTO n FROM crm_connections WHERE provider = 'plain_crm' AND remote_account_id = '77' AND status <> 'disconnected';
  IF n <> 2 THEN RAISE EXCEPTION 'the plain connector lost its rule: %', n; END IF;

  -- 3. one CRM per workspace (H16), both ways
  BEGIN
    PERFORM crm_connect(c3, 'app_crm', '9100', 'oauth', '{}', 'al-u1');
    RAISE EXCEPTION 'two CRMs in one workspace';
  EXCEPTION WHEN SQLSTATE '55000' THEN
    GET STACKED DIAGNOSTICS v_text = PG_EXCEPTION_DETAIL;
    IF v_text <> 'other_crm_connected' THEN RAISE EXCEPTION 'detail: %', v_text; END IF;
  END;
  BEGIN
    PERFORM crm_connect(b, 'plain_crm', '78', 'api_token', '{}', 'al-u1');
    RAISE EXCEPTION 'two CRMs in one workspace, the other way';
  EXCEPTION WHEN SQLSTATE '55000' THEN
    GET STACKED DIAGNOSTICS v_text = PG_EXCEPTION_DETAIL;
    IF v_text <> 'other_crm_connected' THEN RAISE EXCEPTION 'detail: %', v_text; END IF;
  END;
  -- every CRM: two CRMs without the setting are refused too (d holds plain_crm)
  BEGIN
    PERFORM crm_connect(d, 'plain2_crm', '79', 'api_token', '{}', 'al-u1');
    RAISE EXCEPTION 'two plain CRMs in one workspace';
  EXCEPTION WHEN SQLSTATE '55000' THEN
    GET STACKED DIAGNOSTICS v_text = PG_EXCEPTION_DETAIL;
    IF v_text <> 'other_crm_connected' THEN RAISE EXCEPTION 'detail: %', v_text; END IF;
  END;
  -- a pair made before 546 is never refused: a sign-in again of the open connection passes, nothing else changes
  INSERT INTO crm_connections (organization_id, provider, status, auth_type, remote_account_id, settings)
  VALUES (d, 'plain2_crm', 'active', 'api_token', '79', '{}');
  PERFORM crm_connect(d, 'plain2_crm', '79', 'api_token', '{"k":1}', 'al-u1');
  PERFORM crm_connect(d, 'plain_crm', '77', 'api_token', '{}', 'al-u1');
  SELECT count(*) INTO n FROM crm_connections WHERE organization_id = d AND status <> 'disconnected';
  IF n <> 2 THEN RAISE EXCEPTION 'the pair from before 546: %', n; END IF;
  -- a file import is no CRM: it never holds a workspace
  INSERT INTO crm_connections (organization_id, provider, status, auth_type, remote_account_id, settings)
  VALUES (a, 'csv', 'active', 'api_token', 'file', '{}');
  c := crm_connect(a, 'app_crm', '9200', 'oauth', '{}', 'al-u1');
  -- unknown provider or no account
  BEGIN
    PERFORM crm_connect(a, 'nobody_crm', '1', 'oauth', '{}', 'al-u1');
    RAISE EXCEPTION 'an unknown provider was connected';
  EXCEPTION WHEN SQLSTATE '22023' THEN NULL;
  END;
  BEGIN
    PERFORM crm_connect(a, 'app_crm', '  ', 'oauth', '{}', 'al-u1');
    RAISE EXCEPTION 'no account was connected';
  EXCEPTION WHEN SQLSTATE '22023' THEN NULL;
  END;

  -- 4. an app-level delivery: split by account (open connections: a 9200, b 9001)
  v := crm_receive_app_webhook('app_crm', jsonb_build_array(
         jsonb_build_object('accountRef', 9001, 'objectId', 1),
         jsonb_build_object('accountRef', '9200', 'objectId', 2),
         jsonb_build_object('accountRef', 9001, 'objectId', 3),
         jsonb_build_object('accountRef', '4242', 'objectId', 4),
         jsonb_build_object('objectId', 5),
         '"not an object"'::jsonb),
       '{"content-type":"application/json","authorization":"x"}');
  IF (v->>'stored')::int <> 2 OR (v->>'parts')::int <> 2 OR (v->>'unknown')::int <> 3 OR (v->>'full')::int <> 0
     OR (v->>'failed')::int <> 0 THEN
    RAISE EXCEPTION 'split: %', v;
  END IF;
  SELECT raw::jsonb INTO v FROM crm_webhook_events WHERE connection_id = c2.id AND raw IS NOT NULL;
  IF v <> '[{"accountRef":9001,"objectId":1},{"accountRef":9001,"objectId":3}]'::jsonb THEN RAISE EXCEPTION 'part of 9001: %', v; END IF;
  SELECT raw::jsonb INTO v FROM crm_webhook_events WHERE connection_id = c.id AND raw IS NOT NULL;
  IF v <> '[{"accountRef":"9200","objectId":2}]'::jsonb THEN RAISE EXCEPTION 'part of 9200: %', v; END IF;
  SELECT headers INTO v FROM crm_webhook_events WHERE connection_id = c.id AND raw IS NOT NULL;
  IF v ? 'authorization' THEN RAISE EXCEPTION 'a credential header was kept: %', v; END IF;
  SELECT count(*) INTO n FROM crm_jobs WHERE dedupe_key IN ('webhook_process:' || c.id, 'webhook_process:' || c2.id);
  IF n <> 2 THEN RAISE EXCEPTION 'jobs queued: %', n; END IF;
  -- a disconnected account is dropped, answered as unknown
  PERFORM crm_disconnect(a, c.id, 'al-u1');
  v := crm_receive_app_webhook('app_crm', '[{"accountRef":"9200"}]', NULL);
  IF (v->>'stored')::int <> 0 OR (v->>'unknown')::int <> 1 THEN RAISE EXCEPTION 'disconnected: %', v; END IF;
  -- d holds plain_crm: refused, as section 3 says
  BEGIN
    p := crm_connect(d, 'app_crm', '9300', 'oauth', '{}', 'al-u1');
    RAISE EXCEPTION 'd holds plain_crm and took app_crm';
  EXCEPTION WHEN SQLSTATE '55000' THEN NULL;
  END;
END;
$$;

DO $$
DECLARE
  b text := 'crm-al-b'; a text := 'crm-al-a'; c crm_connections; c2 crm_connections; v jsonb; n integer;
BEGIN
  SELECT * INTO c2 FROM crm_connections WHERE organization_id = b AND provider = 'app_crm' AND status <> 'disconnected';
  c := crm_connect(a, 'app_crm', '9400', 'oauth', '{}', 'al-u1');
  INSERT INTO crm_webhook_events (organization_id, connection_id, event_id, raw, headers)
    SELECT b, c2.id, 'raw:full' || g, '{}', '{}' FROM generate_series(1, crm_webhook_unread_limit()) g;
  v := crm_receive_app_webhook('app_crm', '[{"accountRef":"9001","n":1},{"accountRef":"9400","n":2}]', NULL);
  IF (v->>'stored')::int <> 1 OR (v->>'full')::int <> 1 OR (v->>'parts')::int <> 1 THEN RAISE EXCEPTION 'full: %', v; END IF;
  -- a connector without app-level webhooks, and what is no list
  BEGIN
    PERFORM crm_receive_app_webhook('plain_crm', '[]', NULL);
    RAISE EXCEPTION 'a connector without the key took a delivery';
  EXCEPTION WHEN SQLSTATE '22023' THEN NULL;
  END;
  BEGIN
    PERFORM crm_receive_app_webhook('app_crm', '{"accountRef":"9400"}', NULL);
    RAISE EXCEPTION 'an object was taken as a list';
  EXCEPTION WHEN SQLSTATE '22023' THEN NULL;
  END;
  v := crm_receive_app_webhook('app_crm', '[]', NULL);
  IF (v->>'stored')::int <> 0 THEN RAISE EXCEPTION 'empty: %', v; END IF;

  -- 5. closing: a connector that undoes its install keeps its sign-in for the closing job, without webhooks of its own
  UPDATE crm_connections SET secret_ciphertext = 'v1:x:y' WHERE id = c.id;
  v := crm_close_connection(a, c.id, 'al-u1');
  IF (v->>'closing')::boolean IS NOT TRUE OR v->>'job_id' IS NULL THEN RAISE EXCEPTION 'close: %', v; END IF;
  SELECT count(*) INTO n FROM crm_jobs WHERE id = (v->>'job_id')::uuid AND payload->>'action' = 'unregister'
                                          AND (payload->>'closing')::boolean;
  IF n <> 1 THEN RAISE EXCEPTION 'closing job: %', n; END IF;
  SELECT * INTO c FROM crm_connections WHERE id = c.id;
  IF c.secret_ciphertext IS NULL OR c.status <> 'disconnected' THEN RAISE EXCEPTION 'the sign-in was not kept: %', c.status; END IF;
END;
$$;

DO $$
DECLARE
  c crm_connections; v jsonb;
BEGIN
  -- a connector without the setting: no webhooks made, the sign-in is cleared at once (510 as it was)
  INSERT INTO organization(id) VALUES ('crm-al-e') ON CONFLICT DO NOTHING;
  INSERT INTO user_organizations(user_id, organization_id, role) VALUES ('al-u1', 'crm-al-e', 'org:admin');
  c := crm_connect('crm-al-e', 'plain_crm', '90', 'api_token', '{}', 'al-u1');
  UPDATE crm_connections SET secret_ciphertext = 'v1:x:y', status = 'active' WHERE id = c.id;
  v := crm_close_connection('crm-al-e', c.id, 'al-u1');
  IF (v->>'closing')::boolean IS NOT FALSE THEN RAISE EXCEPTION 'plain close: %', v; END IF;
  SELECT * INTO c FROM crm_connections WHERE id = c.id;
  IF c.secret_ciphertext IS NOT NULL THEN RAISE EXCEPTION 'the plain sign-in was kept'; END IF;
  -- rights: nobody but the service role
  IF has_function_privilege('authenticated', 'public.crm_connect(text, text, text, text, jsonb, text)', 'EXECUTE')
     OR has_function_privilege('anon', 'public.crm_receive_app_webhook(text, jsonb, jsonb)', 'EXECUTE') THEN
    RAISE EXCEPTION 'a client role may call the new functions';
  END IF;
END;
$$;
ROLLBACK;
