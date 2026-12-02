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
    PERFORM crm_set_connection_tokens('ul-b', c.id, 'v1:a', 'v1:r', NULL, NULL, NULL, NULL);
    RAISE EXCEPTION 'a static connection took OAuth tokens';
  EXCEPTION WHEN object_not_in_prerequisite_state THEN NULL;
  END;
  IF crm_set_needs_reconnect('ul-b', c.id, 'x', encode(sha256('v1:static'::bytea), 'hex'), NULL) THEN
    NULL; END IF;
  -- a refused static token is marked too, and a new one (501's call) makes it active; no refresh token is left behind
  SELECT * INTO c FROM crm_connections WHERE id = c.id;
  IF c.status <> 'needs_reconnect' OR c.secret_ciphertext <> 'v1:static' THEN RAISE EXCEPTION 'static: %', c.status; END IF;
  UPDATE crm_connections SET refresh_token_ciphertext = 'v1:old' WHERE id = c.id;
  PERFORM crm_set_connection_secret('ul-b', c.id, 'v1:static');
  SELECT * INTO c FROM crm_connections WHERE id = c.id;
  IF c.status <> 'active' OR c.refresh_token_ciphertext IS NOT NULL THEN RAISE EXCEPTION 'static again: % %', c.status, c.refresh_token_ciphertext; END IF;

  -- the connect route
  o := crm_connect('ul-c', 'acme_crm', '1', 'oauth', '{"region":"eu","push_pipeline_id":"p"}', 'ul-u1');
  BEGIN
    PERFORM crm_set_connection_tokens('ul-c', o.id, 'v1:a1', NULL, NULL, NULL, NULL, NULL);
    RAISE EXCEPTION 'a sign-in without a refresh token was taken';
  EXCEPTION WHEN invalid_parameter_value THEN NULL;
  END;
  IF NOT crm_set_connection_tokens('ul-c', o.id, 'v1:a1', 'v1:r1', '2026-12-02T13:00:00Z', NULL, NULL, NULL) THEN
    RAISE EXCEPTION 'the sign-in was not stored'; END IF;
  BEGIN
    PERFORM crm_set_connection_tokens('ul-c', o.id, 'in clear', 'v1:r1', NULL, NULL, NULL, NULL);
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
                                   '{"region":"us","push_pipeline_id":"hack","webhook_ids":["x"],"webhook_url":"x","day_budget_override":9,"disconnected_by":"x"}', l1, NULL) THEN RAISE EXCEPTION 'renewal'; END IF;
  SELECT * INTO o FROM crm_connections WHERE id = o.id;
  IF o.secret_ciphertext IS DISTINCT FROM 'v1:a2' OR o.refresh_token_ciphertext IS DISTINCT FROM 'v1:r1' OR o.refresh_locked_until IS NOT NULL
     OR o.secret_expires_at IS DISTINCT FROM '2026-12-02T14:00:00Z' OR o.settings <> '{"region":"us","push_pipeline_id":"p"}'::jsonb THEN
    RAISE EXCEPTION 'renewed: %', row_to_json(o); END IF;
  -- the lease that was used up, and one that ran out and was taken over, write nothing
  IF crm_set_connection_tokens('ul-c', o.id, 'v1:late', 'v1:late', NULL, NULL, l1, NULL) THEN RAISE EXCEPTION 'a used lease wrote'; END IF;
  l1 := crm_token_lease('ul-c', o.id, 60);
  UPDATE crm_connections SET refresh_locked_until = clock_timestamp() - interval '1 second' WHERE id = o.id RETURNING refresh_locked_until INTO l1;
  l2 := crm_token_lease('ul-c', o.id, 60);
  IF l2 IS NULL THEN RAISE EXCEPTION 'a lease that ran out holds'; END IF;
  IF crm_set_connection_tokens('ul-c', o.id, 'v1:late', 'v1:late', NULL, NULL, l1, NULL) THEN RAISE EXCEPTION 'a lost lease wrote'; END IF;
  -- a late owner whose stored token is still the one it renewed writes; a later one, and one after another sign-in, do not
  h := encode(sha256('v1:a2'::bytea), 'hex');
  IF NOT crm_set_connection_tokens('ul-c', o.id, 'v1:a2b', 'v1:r2b', NULL, NULL, l1, h) THEN RAISE EXCEPTION 'a good token was thrown away'; END IF;
  SELECT * INTO o FROM crm_connections WHERE id = o.id;
  IF o.refresh_locked_until IS DISTINCT FROM l2 OR o.secret_ciphertext <> 'v1:a2b' THEN RAISE EXCEPTION 'the other lease: %', row_to_json(o); END IF;
  IF crm_set_connection_tokens('ul-c', o.id, 'v1:late', 'v1:late', NULL, NULL, l1, h) THEN RAISE EXCEPTION 'a token of an older sign-in was stored'; END IF;
  -- a refusal never takes the connection from a renewal under way (another's live lease); its own holder may
  h := encode(sha256('v1:a2b'::bytea), 'hex');
  IF crm_set_needs_reconnect('ul-c', o.id, 'refused', h, NULL) OR crm_set_needs_reconnect('ul-c', o.id, 'refused', h, l1) THEN
    RAISE EXCEPTION 'marked under another lease'; END IF;
  IF NOT crm_set_needs_reconnect('ul-c', o.id, 'refused', h, l2) THEN RAISE EXCEPTION 'the holder could not mark'; END IF;
  -- and one that got a good token late makes it active again
  IF NOT crm_set_connection_tokens('ul-c', o.id, 'v1:a2c', 'v1:r2c', NULL, NULL, l1, h) THEN RAISE EXCEPTION 'late after the mark'; END IF;
  l2 := crm_token_lease('ul-c', o.id, 60);
  -- one that ran out and nobody took still writes
  UPDATE crm_connections SET refresh_locked_until = clock_timestamp() - interval '1 second' WHERE id = o.id RETURNING refresh_locked_until INTO l2;
  IF NOT crm_set_connection_tokens('ul-c', o.id, 'v1:a3', 'v1:r3', NULL, NULL, l2, NULL) THEN RAISE EXCEPTION 'an untaken lease'; END IF;
  -- a new sign-in takes the lease away from a renewal under way
  l1 := crm_token_lease('ul-c', o.id, 60);
  PERFORM crm_set_connection_tokens('ul-c', o.id, 'v1:a4', 'v1:r4', NULL, NULL, NULL, NULL);
  IF crm_set_connection_tokens('ul-c', o.id, 'v1:late', 'v1:late', NULL, NULL, l1, NULL) THEN RAISE EXCEPTION 'wrote over a sign-in'; END IF;

  -- needs_reconnect: only for the token the caller saw
  h := encode(sha256('v1:a3'::bytea), 'hex');
  IF crm_set_needs_reconnect('ul-c', o.id, 'refused', h, NULL) THEN RAISE EXCEPTION 'an older refusal undid a sign-in'; END IF;
  h := encode(sha256('v1:a4'::bytea), 'hex');
  IF NOT crm_set_needs_reconnect('ul-c', o.id, repeat('x', 400), h, NULL) THEN RAISE EXCEPTION 'not marked'; END IF;
  SELECT * INTO o FROM crm_connections WHERE id = o.id;
  IF o.status <> 'needs_reconnect' OR length(o.last_error) <> 300 THEN RAISE EXCEPTION 'marked: %', o.status; END IF;
  IF crm_token_lease('ul-c', o.id, 60) IS NOT NULL THEN RAISE EXCEPTION 'a lease to renew what was refused'; END IF;
  PERFORM crm_connect('ul-c', 'acme_crm', '1', 'oauth', '{}', 'ul-u1');
  PERFORM crm_set_connection_tokens('ul-c', o.id, 'v1:a5', 'v1:r5', NULL, NULL, NULL, NULL);
  SELECT * INTO o FROM crm_connections WHERE id = o.id;
  IF o.status <> 'active' OR o.last_error IS NOT NULL THEN RAISE EXCEPTION 'signed in again: %', o.status; END IF;
  -- disconnected: no lease, no tokens, and the secrets go
  l1 := crm_token_lease('ul-c', o.id, 60);
  PERFORM crm_disconnect('ul-c', o.id, 'ul-u1');
  IF crm_set_connection_tokens('ul-c', o.id, 'v1:late', 'v1:late', NULL, NULL, l1, NULL) THEN RAISE EXCEPTION 'a renewal after the end'; END IF;
  BEGIN
    PERFORM crm_set_connection_tokens('ul-c', o.id, 'v1:late', 'v1:late', NULL, NULL, NULL, NULL);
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

-- 6. contacts row by row: a taken email or LinkedIn address never stops the page, an opt-out is never lost ------------------
DO $$
DECLARE
  k1 uuid; k2 uuid; k3 uuid; v jsonb; n integer; t text;
BEGIN
  INSERT INTO contacts (organization_id, name, email, linkedin_url) VALUES ('ul-b', 'Holder', 'taken@example.com', 'https://www.linkedin.com/in/taken') RETURNING id INTO k1;
  INSERT INTO contacts (organization_id, name) VALUES ('ul-b', 'Second') RETURNING id INTO k2;
  INSERT INTO contacts (organization_id, name) VALUES ('ul-b', 'Third') RETURNING id INTO k3;
  v := crm_update_contacts('ul-b', jsonb_build_array(
    jsonb_build_object('id', k2, 'email', 'Taken@Example.com', 'linkedin_url', 'https://linkedin.com/in/Taken/', 'phone', '1', 'do_not_contact', true),
    jsonb_build_object('id', k3, 'email', 'free@example.com', 'headline', 'CFO')));
  IF (v->>'updated')::int <> 2 OR v->'refused' <> jsonb_build_array(jsonb_build_object('id', k2, 'columns', '["email","linkedin_url"]'::jsonb, 'reason', 'taken'))
     THEN RAISE EXCEPTION 'taken: %', v; END IF;
  SELECT count(*) INTO n FROM contacts WHERE (id = k2 AND email IS NULL AND linkedin_url IS NULL AND phone = '1' AND do_not_contact)
     OR (id = k3 AND email = 'free@example.com' AND headline = 'CFO') OR (id = k1 AND email = 'taken@example.com' AND NOT do_not_contact);
  IF n <> 3 THEN RAISE EXCEPTION 'rows: %', n; END IF;
  -- two rows of one contact: the opt-out of the first stays
  v := crm_update_contacts('ul-b', jsonb_build_array(jsonb_build_object('id', k3, 'do_not_contact', true), jsonb_build_object('id', k3, 'do_not_contact', false, 'phone', '2')));
  SELECT count(*) INTO n FROM contacts WHERE id = k3 AND do_not_contact AND phone = '2';
  IF n <> 1 THEN RAISE EXCEPTION 'an opt-out of one of two rows was lost'; END IF;
  -- a row that cannot be written keeps its opt-out, is named, and the others go on; no value of a person is in the answer
  UPDATE contacts SET do_not_contact = false WHERE id = k2;
  ALTER TABLE contacts ADD CONSTRAINT ul_phone CHECK (length(phone) < 20);
  v := crm_update_contacts('ul-b', jsonb_build_array(
    jsonb_build_object('id', k2, 'phone', repeat('9', 30), 'do_not_contact', true), jsonb_build_object('id', k3, 'headline', 'CEO'),
    jsonb_build_object('id', 'no uuid', 'headline', 'x')));
  ALTER TABLE contacts DROP CONSTRAINT ul_phone;
  SELECT count(*) INTO n FROM contacts WHERE (id = k2 AND do_not_contact) OR (id = k3 AND headline = 'CEO');
  IF n <> 2 OR (v->>'updated')::int <> 1 OR jsonb_array_length(v->'refused') <> 2 OR v->'refused'->0->>'reason' <> 'refused:23514'
     OR v::text LIKE '%99999%' THEN RAISE EXCEPTION 'refused: % %', n, v; END IF;
  v := crm_update_contacts('ul-c', jsonb_build_array(jsonb_build_object('id', k3, 'headline', 'hack')));
  IF (v->>'updated')::int <> 0 THEN RAISE EXCEPTION 'another workspace'; END IF;
END $$;

-- 7. the sweep, the outbox, creates, skips, the Do Not Contact map ---------------------------------------------------------
DO $$
DECLARE
  a text := 'ul-d'; c crm_connections; k uuid[] := '{}'; kid uuid; v jsonb; n integer; m integer; o crm_sync_outbox; t timestamptz; v_run uuid;
BEGIN
  INSERT INTO organization(id) VALUES (a) ON CONFLICT DO NOTHING;
  c := crm_connect(a, 'acme_crm', '77', 'api_token', '{}', 'ul-u1');
  FOR i IN 1..5 LOOP
    INSERT INTO contacts (organization_id, name, updated_at) VALUES (a, 'Sweep ' || i, now() - interval '5 hours') RETURNING id INTO kid;
    k := k || kid;
    INSERT INTO crm_external_ids (organization_id, connection_id, object, sellton_id, remote_id, created_at, last_pulled_at)
    VALUES (a, c.id, 'person', kid, 'p' || i, now() - interval '6 hours', now());
  END LOOP;
  -- an opt-out hidden by a pull that wrote the record after it: queued only when the remote's field is named
  UPDATE contacts SET do_not_contact = true WHERE id = k[1];
  UPDATE contacts SET unsubscribed_at = now() - interval '4 hours' WHERE id = k[2];
  v := crm_outbox_sweep(a, c.id, 100);
  IF (v->>'added')::int <> 0 THEN RAISE EXCEPTION 'an opt-out without a map: %', v; END IF;
  PERFORM crm_set_field_maps(a, c.id, 'do_not_contact', '[{"object":"person","remote_key":"dnc","remote_value":"7"}]', 'ul-u1');
  v := crm_outbox_sweep(a, c.id, 100);
  SELECT count(*) INTO n FROM crm_sync_outbox WHERE connection_id = c.id AND object = 'person' AND sellton_id IN (k[1], k[2]) AND status = 'waiting';
  IF (v->>'added')::int <> 2 OR n <> 2 THEN RAISE EXCEPTION 'opt-outs: % %', v, n; END IF;
  -- one that failed is tried again after a day, a known one never
  UPDATE crm_sync_outbox SET status = 'failed', finished_at = now() WHERE connection_id = c.id;
  v := crm_outbox_sweep(a, c.id, 100);
  IF (v->>'added')::int <> 0 THEN RAISE EXCEPTION 'a failed opt-out every hour: %', v; END IF;
  UPDATE crm_sync_outbox SET finished_at = now() - interval '25 hours' WHERE connection_id = c.id;
  UPDATE crm_external_ids SET opt_out_pushed_at = now() WHERE connection_id = c.id AND remote_id = 'p2';
  v := crm_outbox_sweep(a, c.id, 100);
  IF (v->>'added')::int <> 1 OR NOT EXISTS (SELECT 1 FROM crm_sync_outbox WHERE sellton_id = k[1] AND status = 'waiting') THEN RAISE EXCEPTION 'a day later: %', v; END IF;
  DELETE FROM crm_sync_outbox WHERE connection_id = c.id;
  UPDATE crm_external_ids SET opt_out_pushed_at = now() WHERE connection_id = c.id;
  -- opt-outs are never behind the limit; a record whose push failed after its change is left out
  UPDATE contacts SET updated_at = now() WHERE id IN (k[3], k[4], k[5]);
  UPDATE crm_external_ids SET last_pulled_at = now() - interval '5 hours' WHERE connection_id = c.id;
  UPDATE contacts SET do_not_contact = true WHERE id = k[5];
  UPDATE crm_external_ids SET opt_out_pushed_at = NULL WHERE connection_id = c.id AND remote_id = 'p5';
  v := crm_outbox_sweep(a, c.id, 1);
  SELECT * INTO o FROM crm_sync_outbox WHERE connection_id = c.id;
  IF (v->>'added')::int <> 1 OR o.sellton_id <> k[5] OR o.fields <> '{}' THEN RAISE EXCEPTION 'starved: % %', v, o; END IF;
  INSERT INTO crm_sync_outbox (organization_id, connection_id, object, sellton_id, operation, status, finished_at)
  VALUES (a, c.id, 'person', k[3], 'update', 'failed', now() + interval '1 second');
  v := crm_outbox_sweep(a, c.id, 100);
  IF (v->>'added')::int <> 1 OR EXISTS (SELECT 1 FROM crm_sync_outbox WHERE sellton_id = k[3] AND status = 'waiting') THEN RAISE EXCEPTION 'failed rows every hour: %', v; END IF;
  -- merged persons share an opt-out given later, and the survivor is queued
  UPDATE crm_external_ids SET remote_deleted_at = now(), merged_into_remote_id = 'p3' WHERE connection_id = c.id AND remote_id = 'p1';
  UPDATE crm_external_ids SET opt_out_pushed_at = NULL WHERE connection_id = c.id AND remote_id = 'p3';
  DELETE FROM crm_sync_outbox WHERE connection_id = c.id;
  v := crm_outbox_sweep(a, c.id, 100);
  IF NOT EXISTS (SELECT 1 FROM contacts WHERE id = k[3] AND do_not_contact) OR NOT EXISTS (SELECT 1 FROM crm_sync_outbox WHERE sellton_id = k[3] AND status = 'waiting')
     THEN RAISE EXCEPTION 'a later opt-out of a merged person: %', v; END IF;
  -- a push stamps both links of a duplicate; a wait for a parent is no attempt
  INSERT INTO crm_external_ids (organization_id, connection_id, object, sellton_id, remote_id, created_at) VALUES (a, c.id, 'person', k[4], 'p4b', now() - interval '6 hours');
  DELETE FROM crm_sync_outbox WHERE connection_id = c.id;
  PERFORM crm_outbox_add(a, c.id, jsonb_build_array(jsonb_build_object('object', 'person', 'sellton_id', k[4]), jsonb_build_object('object', 'person', 'sellton_id', k[5])));
  PERFORM crm_outbox_claim(a, c.id, 100);
  PERFORM crm_outbox_finish(a, c.id, (SELECT jsonb_agg(CASE WHEN q.sellton_id = k[4] THEN jsonb_build_object('id', q.id, 'ok', true, 'remote_id', 'p4')
    ELSE jsonb_build_object('id', q.id, 'ok', false, 'count', false, 'error_code', 'parent_not_linked_yet', 'retry_after_seconds', 60) END) FROM crm_sync_outbox q WHERE q.connection_id = c.id));
  SELECT count(*) INTO n FROM crm_external_ids WHERE connection_id = c.id AND sellton_id = k[4] AND last_pushed_at = now();
  SELECT * INTO o FROM crm_sync_outbox WHERE connection_id = c.id AND sellton_id = k[5];
  IF n <> 2 OR o.status <> 'waiting' OR o.attempts <> 0 OR o.run_after <> now() + interval '60 seconds' THEN RAISE EXCEPTION 'finish: % %', n, o; END IF;
  UPDATE crm_sync_outbox SET attempts = 3, status = 'in_flight', in_flight_until = now() + interval '1 minute' WHERE id = o.id;
  PERFORM crm_outbox_finish(a, c.id, jsonb_build_array(jsonb_build_object('id', o.id, 'ok', false, 'count', false, 'error_code', 'parent_not_linked_yet')));
  SELECT * INTO o FROM crm_sync_outbox WHERE id = o.id;
  IF o.status <> 'waiting' OR o.attempts <> 3 THEN RAISE EXCEPTION 'a wait failed the row: %', o; END IF;

  -- creates whose end is not known
  IF crm_create_started(a, c.id, 'deal', k[1]) IS NOT NULL THEN RAISE EXCEPTION 'a first create'; END IF;
  t := crm_create_started(a, c.id, 'deal', k[1]);
  IF t IS NULL OR t > clock_timestamp() OR t < now() OR crm_create_started(a, c.id, 'person', k[1]) IS NOT NULL THEN RAISE EXCEPTION 'an earlier create: %', t; END IF;
  IF NOT crm_create_ended(a, c.id, 'deal', k[1]) OR crm_create_started(a, c.id, 'deal', k[1]) IS NOT NULL THEN RAISE EXCEPTION 'ended'; END IF;
  BEGIN
    PERFORM crm_create_started('ul-b', c.id, 'deal', k[1]);
    RAISE EXCEPTION 'another workspace';
  EXCEPTION WHEN no_data_found THEN NULL;
  END;

  -- skipped records come again: what may pass, the newest row only, not at once, not for ever
  INSERT INTO crm_sync_runs (organization_id, connection_id, mode, objects) VALUES (a, c.id, 'poll', '{deal}') RETURNING id INTO v_run;
  INSERT INTO crm_sync_records (organization_id, connection_id, run_id, object, remote_id, payload, resolved_at, outcome, skip_reason, created_at) VALUES
    (a, c.id, v_run, 'deal', 's1', '{}', now(), 'skipped', 'refused:40P01:', now() - interval '1 hour'),
    (a, c.id, v_run, 'deal', 's2', '{}', now(), 'skipped', 'company_not_found', now() - interval '10 minutes'),
    (a, c.id, v_run, 'deal', 's3', '{}', now(), 'skipped', 'tombstoned', now() - interval '1 hour'),
    (a, c.id, v_run, 'deal', 's4', '{}', now(), 'skipped', 'open_deal_in_pipeline', now() - interval '2 hours'),
    (a, c.id, v_run, 'deal', 's4', '{}', now(), 'updated', NULL, now() - interval '1 hour'),
    (a, c.id, v_run, 'deal', 's5', '{"skip_tries": 3}', now(), 'skipped', 'company_not_found', now() - interval '2 hours'),
    (a, c.id, v_run, 'deal', 's6', '{"skip_tries": 3}', now(), 'skipped', 'company_not_found', now() - interval '7 hours'),
    (a, c.id, v_run, 'deal', 's7', '{"skip_tries": 30}', now(), 'skipped', 'company_not_found', now() - interval '9 days'),
    (a, c.id, v_run, 'deal', 's8', '{"skip_tries": 20}', now(), 'skipped', 'company_not_found', now() - interval '24 hours'),
    (a, c.id, v_run, 'deal', 's9', NULL, now(), 'skipped', 'insert_failed', now() - interval '20 days'),
    (a, c.id, v_run, 'deal_line', 'l1', '{"deal_remote_id":"d9"}', now(), 'skipped', 'deal_not_found', now() - interval '2 hours'),
    (a, c.id, v_run, 'person', 'h1', '{}', now(), 'updated', 'company_pending', now() - interval '2 hours'),
    (a, c.id, v_run, 'person', 'h2', '{}', NULL, NULL, 'company_pending', now() - interval '2 hours');
  IF (SELECT array_agg(q.remote_id ORDER BY q.remote_id) FROM crm_skipped_to_retry(a, c.id, 'deal', 100) q) <> ARRAY['s1', 's6', 's8', 's9']
     OR (SELECT array_agg(q.remote_id || q.deal_remote_id) FROM crm_skipped_to_retry(a, c.id, 'deal_line', 100) q) <> ARRAY['l1d9']
     OR (SELECT array_agg(q.remote_id) FROM crm_skipped_to_retry(a, c.id, 'person', 100) q) <> ARRAY['h1']
     OR (SELECT count(*) FROM crm_skipped_to_retry(a, c.id, 'deal', 2)) <> 2 THEN
    RAISE EXCEPTION 'skips: %', (SELECT array_agg(q.remote_id ORDER BY q.remote_id) FROM crm_skipped_to_retry(a, c.id, 'deal', 100) q); END IF;

  -- a Do Not Contact map of a field with options names the option
  PERFORM crm_set_remote_metadata(a, c.id, '{"fields":{"person":[{"key":"dnc","options":[{"id":"7","name":"Yes"}]},{"key":"flag","options":[]}]}}');
  BEGIN
    PERFORM crm_set_field_maps(a, c.id, 'do_not_contact', '[{"object":"person","remote_key":"dnc"}]', 'ul-u1');
    RAISE EXCEPTION 'a field with options was taken without one';
  EXCEPTION WHEN invalid_parameter_value THEN NULL;
  END;
  SELECT count(*) INTO n FROM crm_field_maps WHERE connection_id = c.id AND map_kind = 'do_not_contact' AND remote_value = '7';
  UPDATE crm_external_ids SET opt_out_pushed_at = now() WHERE connection_id = c.id AND remote_id = 'p2';
  PERFORM crm_set_field_maps(a, c.id, 'do_not_contact', '[{"object":"person","remote_key":"flag"}]', 'ul-u1');
  SELECT count(*) INTO m FROM crm_field_maps WHERE connection_id = c.id AND map_kind = 'do_not_contact' AND remote_key = 'flag';
  IF n <> 1 OR m <> 1 THEN RAISE EXCEPTION 'maps: % %', n, m; END IF;
  IF EXISTS (SELECT 1 FROM crm_external_ids WHERE connection_id = c.id AND opt_out_pushed_at IS NOT NULL) THEN
    RAISE EXCEPTION 'a new field is taken as told'; END IF;
END $$;

-- 8. mail waits behind no limit and takes no place --------------------------------------------------------------------------
DO $$
DECLARE
  t0 timestamptz := '2027-12-02T12:00:00Z'; got text[];
BEGIN
  INSERT INTO organization(id) VALUES ('ul-e') ON CONFLICT DO NOTHING;
  DELETE FROM crm_jobs;
  PERFORM crm_enqueue_job('ul-e', q.k, '{}', 'ul-e:' || q.k, t0 + make_interval(secs => q.n::int))
    FROM unnest(ARRAY['sync_run', 'sync_push', 'csv_export', 'mailbox_send']) WITH ORDINALITY AS q(k, n);
  SELECT array_agg(c.kind ORDER BY c.run_after) INTO got FROM crm_claim_jobs(t0 + interval '1 minute', 600, 10, NULL) c;
  IF got <> ARRAY['sync_run', 'sync_push', 'mailbox_send'] THEN RAISE EXCEPTION 'mail: %', got; END IF;
END $$;

-- 5. rights ---------------------------------------------------------------------------------------------------------------
DO $$
DECLARE
  f text;
BEGIN
  FOREACH f IN ARRAY ARRAY[
    'public.crm_token_lease(text, uuid, integer)', 'public.crm_token_release(text, uuid, timestamptz)',
    'public.crm_set_connection_tokens(text, uuid, text, text, timestamptz, jsonb, timestamptz, text)',
    'public.crm_set_needs_reconnect(text, uuid, text, text, timestamptz)',
    'public.crm_set_connection_secret(text, uuid, text, timestamptz)', 'public.crm_enqueue_job(text, text, jsonb, text, timestamptz)',
    'public.crm_update_contacts(text, jsonb)', 'public.crm_outbox_sweep(text, uuid, integer)', 'public.crm_outbox_finish(text, uuid, jsonb)',
    'public.crm_create_started(text, uuid, text, uuid)', 'public.crm_create_ended(text, uuid, text, uuid)',
    'public.crm_skipped_to_retry(text, uuid, text, integer)', 'public.crm_set_field_maps(text, uuid, text, jsonb, text)',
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
