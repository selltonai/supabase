-- Disposable database only, after migration 507. Everything is rolled back.
-- docs/CONTRACT_CRM.md 8 and 9.9: the fair claim (p_max_per_org, no job hidden by older ones of another kind), the budget's
-- shares, the lease and the tokens of an OAuth connection, pending associations.
BEGIN;
SET LOCAL TIME ZONE 'UTC';
INSERT INTO organization(id) VALUES ('ul-a'), ('ul-b'), ('ul-c') ON CONFLICT DO NOTHING;
INSERT INTO crm_providers(provider, display_name, is_crm) VALUES ('acme_crm', 'Acme CRM', true);

-- 1. the claim ------------------------------------------------------------------------------------------------------------
DO $$
DECLARE
  t0 timestamptz := '2026-12-02T12:00:00Z';
  kinds text[] := ARRAY['sync_run', 'sync_push', 'webhook_process', 'csv_import', 'csv_export'];
  got text[]; n integer; i integer; j crm_jobs; first_id uuid;
BEGIN
  -- five kinds of one workspace, oldest first
  FOR i IN 1..5 LOOP
    PERFORM crm_enqueue_job('ul-a', kinds[i], '{}', 'ul-a:' || kinds[i], t0 + make_interval(secs => i));
  END LOOP;
  PERFORM crm_enqueue_job('ul-b', 'purge', '{}', 'ul-b:purge', t0 + interval '30 seconds');
  SELECT array_agg(c.organization_id || ' ' || c.kind ORDER BY c.run_after) INTO got
    FROM crm_claim_jobs(t0 + interval '1 minute', 600, 5, NULL) c;
  IF got <> ARRAY['ul-a sync_run', 'ul-a sync_push', 'ul-b purge'] THEN RAISE EXCEPTION 'two per workspace: %', got; END IF;
  -- its running jobs count, whatever the kinds asked for
  SELECT count(*) INTO n FROM crm_claim_jobs(t0 + interval '1 minute', 600, 5, ARRAY['csv_import', 'csv_export']);
  IF n <> 0 THEN RAISE EXCEPTION 'running jobs were not counted: %', n; END IF;
  -- a higher limit lets one more in, the oldest
  SELECT array_agg(c.kind) INTO got FROM crm_claim_jobs(t0 + interval '1 minute', 600, 5, NULL, 3) c;
  IF got <> ARRAY['webhook_process'] THEN RAISE EXCEPTION 'limit 3: %', got; END IF;
  -- one that ends frees a place
  SELECT * INTO j FROM crm_jobs WHERE organization_id = 'ul-a' AND kind = 'sync_run';
  PERFORM crm_finish_job('ul-a', j.id, 'done', j.locked_until);
  SELECT count(*) INTO n FROM crm_claim_jobs(t0 + interval '1 minute', 600, 5, NULL, NULL);
  IF n <> 0 THEN RAISE EXCEPTION 'no limit given is not 2: %', n; END IF;
  SELECT array_agg(c.kind) INTO got FROM crm_claim_jobs(t0 + interval '1 minute', 600, 5, NULL, 4) c;
  IF got <> ARRAY['csv_import', 'csv_export'] AND got <> ARRAY['csv_export', 'csv_import'] THEN RAISE EXCEPTION 'limit 4: %', got; END IF;
  BEGIN
    PERFORM crm_claim_jobs(t0, 600, 5, NULL, 0);
    RAISE EXCEPTION 'a limit of 0 was taken';
  EXCEPTION WHEN invalid_parameter_value THEN NULL;
  END;
  -- three arguments, as before
  SELECT count(*) INTO n FROM crm_claim_jobs(t0 + interval '1 minute', 600, 5);
  IF n <> 0 THEN RAISE EXCEPTION 'three arguments: %', n; END IF;

  -- past its lock a job is no worker's any more: it is taken back before a waiting one of its kind, and it counts
  UPDATE crm_jobs SET status = 'done' WHERE organization_id IN ('ul-a', 'ul-b');
  PERFORM crm_enqueue_job('ul-a', 'sync_run', '{}', 'ul-a:r1', t0);
  SELECT c.id INTO first_id FROM crm_claim_jobs(t0, 60, 5, NULL) c;
  PERFORM crm_enqueue_job('ul-a', 'sync_run', '{}', 'ul-a:r2', t0 - interval '1 hour');
  PERFORM crm_enqueue_job('ul-a', 'sync_push', '{}', 'ul-a:p1', t0 + interval '1 second');
  PERFORM crm_enqueue_job('ul-a', 'csv_import', '{}', 'ul-a:c1', t0 + interval '2 seconds');
  SELECT array_agg(c.kind ORDER BY c.run_after) INTO got FROM crm_claim_jobs(t0 + interval '2 minutes', 600, 5, NULL) c;
  IF got <> ARRAY['sync_run', 'sync_push'] THEN RAISE EXCEPTION 'stale: %', got; END IF;
  SELECT * INTO j FROM crm_jobs WHERE id = first_id;
  IF j.status <> 'running' OR j.attempts <> 1 OR j.error_code <> 'lock_expired' THEN RAISE EXCEPTION 'take-back: %', j; END IF;

  -- oldest first within a workspace and kind, and no job is hidden: 200 older jobs of one kind do not keep others from
  -- the claim, however small the limit
  UPDATE crm_jobs SET status = 'done' WHERE organization_id IN ('ul-a', 'ul-b');
  FOR i IN 1..200 LOOP
    PERFORM crm_enqueue_job('ul-a', 'csv_import', '{}', 'ul-a:many:' || i, t0 + make_interval(secs => i));
  END LOOP;
  PERFORM crm_enqueue_job('ul-a', 'csv_export', '{}', 'ul-a:other', t0 + interval '10 minutes');
  PERFORM crm_enqueue_job('ul-b', 'csv_import', '{}', 'ul-b:one', t0 + interval '11 minutes');
  PERFORM crm_enqueue_job('ul-c', 'purge', '{}', 'ul-c:one', t0 + interval '12 minutes');
  PERFORM crm_enqueue_job('ul-c', 'lessons', '{}', 'ul-c:later', t0 + interval '2 hours');
  SELECT array_agg(c.dedupe_key ORDER BY c.run_after) INTO got FROM crm_claim_jobs(t0 + interval '1 hour', 600, 3, NULL) c;
  IF got <> ARRAY['ul-a:many:1', 'ul-a:other', 'ul-b:one'] THEN RAISE EXCEPTION 'hidden: %', got; END IF;
  SELECT array_agg(c.dedupe_key) INTO got FROM crm_claim_jobs(t0 + interval '1 hour', 600, 3, NULL) c;
  IF got <> ARRAY['ul-c:one'] THEN RAISE EXCEPTION 'the next claim: %', got; END IF;
  UPDATE crm_jobs SET status = 'done' WHERE status = 'running' AND organization_id LIKE 'ul-%';
  SELECT array_agg(c.dedupe_key) INTO got FROM crm_claim_jobs(t0 + interval '1 hour', 600, 1, ARRAY['csv_import']) c;
  IF got <> ARRAY['ul-a:many:2'] THEN RAISE EXCEPTION 'order within a kind: %', got; END IF;
  -- an empty queue
  UPDATE crm_jobs SET status = 'done' WHERE organization_id LIKE 'ul-%';
  SELECT count(*) INTO n FROM crm_claim_jobs(t0 + interval '3 hours', 600, 5, NULL) c;
  IF n <> 0 THEN RAISE EXCEPTION 'empty: %', n; END IF;
END $$;

-- 2. the budget's shares --------------------------------------------------------------------------------------------------
DO $$
DECLARE
  c crm_connections; s record;
BEGIN
  c := crm_connect('ul-a', 'acme_crm', '1', 'api_token', '{}', 'ul-u1');
  SELECT * INTO s FROM crm_budget_spend('ul-a', c.id, DATE '2026-12-02', 600, 1000, 400, NULL, 0.9, 0.05);
  IF s.stop OR s.units_spent <> 600 OR s.day_budget <> 1000 OR s.day_remaining <> 400 THEN RAISE EXCEPTION 'looser shares: %', s; END IF;
  SELECT * INTO s FROM crm_budget_spend('ul-a', c.id, DATE '2026-12-02', 300, NULL, 100, NULL, 0.9, 0.05);
  IF NOT s.stop THEN RAISE EXCEPTION 'the spent share: %', s; END IF;
  SELECT * INTO s FROM crm_budget_spend('ul-a', c.id, DATE '2026-12-02', 0, NULL, 999, NULL, NULL, NULL);
  IF NOT s.stop THEN RAISE EXCEPTION 'a stopped day stays stopped'; END IF;
  SELECT * INTO s FROM crm_budget_spend('ul-a', c.id, DATE '2026-12-03', 10, 1000, 49, NULL, 0.9, 0.05);
  IF NOT s.stop THEN RAISE EXCEPTION 'the remaining share: %', s; END IF;
  SELECT * INTO s FROM crm_budget_spend('ul-a', c.id, DATE '2026-12-04', 990, 1000, 1, NULL, NULL, NULL);
  IF s.stop THEN RAISE EXCEPTION 'no share stopped: %', s; END IF;
  -- without shares: 501's half and quarter, to the unit
  SELECT * INTO s FROM crm_budget_spend('ul-a', c.id, DATE '2026-12-05', 499, 1000, 250);
  IF s.stop THEN RAISE EXCEPTION 'before the half: %', s; END IF;
  SELECT * INTO s FROM crm_budget_spend('ul-a', c.id, DATE '2026-12-05', 1);
  IF NOT s.stop THEN RAISE EXCEPTION 'the half: %', s; END IF;
  SELECT * INTO s FROM crm_budget_spend('ul-a', c.id, DATE '2026-12-06', 1, 1000, 249, NULL);
  IF NOT s.stop THEN RAISE EXCEPTION 'the quarter: %', s; END IF;
  SELECT * INTO s FROM crm_budget_spend('ul-a', c.id, DATE '2026-12-07', 100000);
  IF s.stop OR s.day_budget IS NOT NULL THEN RAISE EXCEPTION 'no budget known: %', s; END IF;
  BEGIN
    PERFORM crm_budget_spend('ul-a', c.id, DATE '2026-12-08', 1, 1000, 1, NULL, 1.5, 0.1);
    RAISE EXCEPTION 'a share over the day was taken';
  EXCEPTION WHEN invalid_parameter_value THEN NULL;
  END;
  BEGIN
    PERFORM crm_budget_spend('ul-b', c.id, DATE '2026-12-08', 1, 1000, 1, NULL, 0.5, 0.1);
    RAISE EXCEPTION 'another workspace spent';
  EXCEPTION WHEN no_data_found THEN NULL;
  END;
  UPDATE crm_connections SET status = 'disconnected' WHERE id = c.id;
END $$;

-- 3. the OAuth tokens -----------------------------------------------------------------------------------------------------
DO $$
DECLARE
  c crm_connections; o crm_connections; l1 timestamptz; l2 timestamptz; h text;
BEGIN
  -- a static token has no lease and takes no OAuth tokens
  c := crm_connect('ul-b', 'acme_crm', '9', 'api_token', '{}', 'ul-u1');
  PERFORM crm_set_connection_secret('ul-b', c.id, 'v1:static');
  IF crm_token_lease('ul-b', c.id, 60) IS NOT NULL THEN RAISE EXCEPTION 'a static token was leased'; END IF;
  BEGIN
    PERFORM crm_set_connection_tokens('ul-b', c.id, 'v1:a', 'v1:r', NULL, NULL, NULL);
    RAISE EXCEPTION 'a static connection took OAuth tokens';
  EXCEPTION WHEN object_not_in_prerequisite_state THEN NULL;
  END;
  IF crm_set_needs_reconnect('ul-b', c.id, 'x', encode(sha256('v1:static'::bytea), 'hex')) THEN
    RAISE EXCEPTION 'a static connection was marked'; END IF;
  SELECT * INTO c FROM crm_connections WHERE id = c.id;
  IF c.status <> 'active' OR c.secret_ciphertext <> 'v1:static' THEN RAISE EXCEPTION 'static: %', c.status; END IF;

  -- the connect route
  o := crm_connect('ul-c', 'acme_crm', '1', 'oauth', '{"region":"eu","push_pipeline_id":"p"}', 'ul-u1');
  BEGIN
    PERFORM crm_set_connection_tokens('ul-c', o.id, 'v1:a1', NULL, NULL, NULL, NULL);
    RAISE EXCEPTION 'a sign-in without a refresh token was taken';
  EXCEPTION WHEN invalid_parameter_value THEN NULL;
  END;
  IF NOT crm_set_connection_tokens('ul-c', o.id, 'v1:a1', 'v1:r1', '2026-12-02T13:00:00Z', NULL, NULL) THEN
    RAISE EXCEPTION 'the sign-in was not stored'; END IF;
  BEGIN
    PERFORM crm_set_connection_tokens('ul-c', o.id, 'in clear', 'v1:r1', NULL, NULL, NULL);
    RAISE EXCEPTION 'an unsealed token was stored';
  EXCEPTION WHEN check_violation THEN NULL;
  END;

  -- one lease at a time; another workspace has none
  l1 := crm_token_lease('ul-c', o.id, 60);
  IF l1 IS NULL OR crm_token_lease('ul-c', o.id, 60) IS NOT NULL THEN RAISE EXCEPTION 'lease: %', l1; END IF;
  BEGIN
    PERFORM crm_token_lease('ul-b', o.id, 60);
    RAISE EXCEPTION 'another workspace got a lease';
  EXCEPTION WHEN no_data_found THEN NULL;
  END;
  BEGIN
    PERFORM crm_token_lease('ul-c', o.id, 601);
    RAISE EXCEPTION 'a lease of any length';
  EXCEPTION WHEN invalid_parameter_value THEN NULL;
  END;
  -- given back by its holder only
  IF crm_token_release('ul-c', o.id, l1 - interval '1 second') OR NOT crm_token_release('ul-c', o.id, l1) THEN
    RAISE EXCEPTION 'release'; END IF;
  -- a renewal under the lease; a remote that keeps its refresh token; the admin's keys are not the adapter's
  l1 := crm_token_lease('ul-c', o.id, 60);
  IF NOT crm_set_connection_tokens('ul-c', o.id, 'v1:a2', NULL, '2026-12-02T14:00:00Z',
                                   '{"region":"us","push_pipeline_id":"hack"}', l1) THEN RAISE EXCEPTION 'renewal'; END IF;
  SELECT * INTO o FROM crm_connections WHERE id = o.id;
  IF o.secret_ciphertext IS DISTINCT FROM 'v1:a2' OR o.refresh_token_ciphertext IS DISTINCT FROM 'v1:r1' OR o.refresh_locked_until IS NOT NULL
     OR o.secret_expires_at IS DISTINCT FROM '2026-12-02T14:00:00Z' OR o.settings <> '{"region":"us","push_pipeline_id":"p"}'::jsonb THEN
    RAISE EXCEPTION 'renewed: %', row_to_json(o); END IF;
  -- the lease that was used up, and one that ran out and was taken over, write nothing
  IF crm_set_connection_tokens('ul-c', o.id, 'v1:late', 'v1:late', NULL, NULL, l1) THEN RAISE EXCEPTION 'a used lease wrote'; END IF;
  l1 := crm_token_lease('ul-c', o.id, 60);
  UPDATE crm_connections SET refresh_locked_until = clock_timestamp() - interval '1 second' WHERE id = o.id RETURNING refresh_locked_until INTO l1;
  l2 := crm_token_lease('ul-c', o.id, 60);
  IF l2 IS NULL THEN RAISE EXCEPTION 'a lease that ran out holds'; END IF;
  IF crm_set_connection_tokens('ul-c', o.id, 'v1:late', 'v1:late', NULL, NULL, l1) THEN RAISE EXCEPTION 'a lost lease wrote'; END IF;
  -- one that ran out and nobody took still writes
  UPDATE crm_connections SET refresh_locked_until = clock_timestamp() - interval '1 second' WHERE id = o.id RETURNING refresh_locked_until INTO l2;
  IF NOT crm_set_connection_tokens('ul-c', o.id, 'v1:a3', 'v1:r3', NULL, NULL, l2) THEN RAISE EXCEPTION 'an untaken lease'; END IF;
  -- a new sign-in takes the lease away from a renewal under way
  l1 := crm_token_lease('ul-c', o.id, 60);
  PERFORM crm_set_connection_tokens('ul-c', o.id, 'v1:a4', 'v1:r4', NULL, NULL, NULL);
  IF crm_set_connection_tokens('ul-c', o.id, 'v1:late', 'v1:late', NULL, NULL, l1) THEN RAISE EXCEPTION 'wrote over a sign-in'; END IF;

  -- needs_reconnect: only for the token the caller saw
  h := encode(sha256('v1:a3'::bytea), 'hex');
  IF crm_set_needs_reconnect('ul-c', o.id, 'refused', h) THEN RAISE EXCEPTION 'an older refusal undid a sign-in'; END IF;
  h := encode(sha256('v1:a4'::bytea), 'hex');
  IF NOT crm_set_needs_reconnect('ul-c', o.id, repeat('x', 400), h) THEN RAISE EXCEPTION 'not marked'; END IF;
  SELECT * INTO o FROM crm_connections WHERE id = o.id;
  IF o.status <> 'needs_reconnect' OR length(o.last_error) <> 300 THEN RAISE EXCEPTION 'marked: %', o.status; END IF;
  IF crm_token_lease('ul-c', o.id, 60) IS NOT NULL THEN RAISE EXCEPTION 'a lease to renew what was refused'; END IF;
  PERFORM crm_connect('ul-c', 'acme_crm', '1', 'oauth', '{}', 'ul-u1');
  PERFORM crm_set_connection_tokens('ul-c', o.id, 'v1:a5', 'v1:r5', NULL, NULL, NULL);
  SELECT * INTO o FROM crm_connections WHERE id = o.id;
  IF o.status <> 'active' OR o.last_error IS NOT NULL THEN RAISE EXCEPTION 'signed in again: %', o.status; END IF;
  -- disconnected: no lease, no tokens, and the secrets go
  l1 := crm_token_lease('ul-c', o.id, 60);
  PERFORM crm_disconnect('ul-c', o.id, 'ul-u1');
  IF crm_set_connection_tokens('ul-c', o.id, 'v1:late', 'v1:late', NULL, NULL, l1) THEN RAISE EXCEPTION 'a renewal after the end'; END IF;
  BEGIN
    PERFORM crm_set_connection_tokens('ul-c', o.id, 'v1:late', 'v1:late', NULL, NULL, NULL);
    RAISE EXCEPTION 'tokens on a disconnected connection';
  EXCEPTION WHEN object_not_in_prerequisite_state THEN NULL;
  END;
  PERFORM crm_clear_connection_secret('ul-c', o.id);
  SELECT * INTO o FROM crm_connections WHERE id = o.id;
  IF o.secret_ciphertext IS NOT NULL OR o.refresh_token_ciphertext IS NOT NULL THEN RAISE EXCEPTION 'secrets left'; END IF;
END $$;

-- 4. pending associations -------------------------------------------------------------------------------------------------
DO $$
DECLARE
  c crm_connections; x jsonb;
BEGIN
  SELECT * INTO c FROM crm_connections WHERE organization_id = 'ul-b' LIMIT 1;
  INSERT INTO crm_external_ids(organization_id, connection_id, object, sellton_id, remote_id, pending_associations)
  VALUES ('ul-b', c.id, 'deal', gen_random_uuid(), 'd1', '[["company","c1"],["person","p1"]]');
  INSERT INTO crm_external_ids(organization_id, connection_id, object, sellton_id, remote_id)
  VALUES ('ul-b', c.id, 'deal', gen_random_uuid(), 'd2');
  FOREACH x IN ARRAY ARRAY['{}'::jsonb, '[]'::jsonb, '"c1"'::jsonb] LOOP
    BEGIN
      UPDATE crm_external_ids SET pending_associations = x WHERE connection_id = c.id AND remote_id = 'd2';
      RAISE EXCEPTION 'pending % was taken', x;
    EXCEPTION WHEN check_violation THEN NULL;
    END;
  END LOOP;
  UPDATE crm_external_ids SET pending_associations = NULL WHERE connection_id = c.id AND remote_id = 'd1';
END $$;

-- 5. rights ---------------------------------------------------------------------------------------------------------------
DO $$
DECLARE
  f text;
BEGIN
  FOREACH f IN ARRAY ARRAY[
    'public.crm_token_lease(text, uuid, integer)', 'public.crm_token_release(text, uuid, timestamptz)',
    'public.crm_set_connection_tokens(text, uuid, text, text, timestamptz, jsonb, timestamptz)',
    'public.crm_set_needs_reconnect(text, uuid, text, text)',
    'public.crm_budget_spend(text, uuid, date, integer, integer, integer, jsonb)',
    'public.crm_budget_spend(text, uuid, date, integer, integer, integer, jsonb, numeric, numeric)',
    'public.crm_claim_jobs(timestamptz, integer, integer, text[])',
    'public.crm_claim_jobs(timestamptz, integer, integer, text[], integer)'] LOOP
    IF has_function_privilege('anon', f, 'execute') OR has_function_privilege('authenticated', f, 'execute')
       OR NOT has_function_privilege('service_role', f, 'execute') THEN
      RAISE EXCEPTION 'rights of %', f;
    END IF;
  END LOOP;
END $$;

ROLLBACK;
