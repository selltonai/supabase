-- Disposable database only, after 474, 480 to 483 and 501 to 508. Rolled back.
-- docs/CONTRACT_CRM.md 9.8 (506): raw deliveries (cap, headers, not read twice), attempts and retry, the job sweep, staging
-- without a cursor, delete and merge on links, the read time, the sealed password, retention, rights; nothing a webhook
-- writes is swept into the outbox and the D33 guard stays on.
BEGIN;
SET LOCAL TIME ZONE 'UTC';
INSERT INTO organization(id) VALUES ('crm-wh-a'), ('crm-wh-b') ON CONFLICT DO NOTHING;
INSERT INTO "user"(id, email) VALUES ('wh-u1', 'ada@example.com') ON CONFLICT DO NOTHING;
INSERT INTO user_organizations(user_id, organization_id, role) VALUES ('wh-u1', 'crm-wh-a', 'org:admin');

DO $$
DECLARE
  a text := 'crm-wh-a'; b text := 'crm-wh-b';
  c crm_connections; e crm_webhook_events; co uuid; co2 uuid; pl uuid; d uuid; d2 uuid; n integer; m integer; t text;
  v jsonb; v_run uuid; v_run2 uuid; v_contact uuid; v_second uuid; c2 crm_connections; j crm_jobs; x crm_external_ids; big text;
BEGIN
  -- the registry: one connector's own headers; a credential header is refused
  INSERT INTO crm_providers (provider, display_name, is_crm, webhook_headers)
  VALUES ('acme_crm', 'Acme CRM', true, ARRAY['x-acme-delivery']);
  FOREACH t IN ARRAY ARRAY['authorization', 'cookie', 'X-Acme', 'x-api-key'] LOOP
    BEGIN
      UPDATE crm_providers SET webhook_headers = ARRAY[t] WHERE provider = 'csv';
      RAISE EXCEPTION 'header % was taken', t;
    EXCEPTION WHEN check_violation THEN NULL;
    END;
  END LOOP;
  SELECT count(*) INTO n FROM crm_providers WHERE provider <> 'acme_crm' AND webhook_headers <> '{}';
  IF n <> 0 THEN RAISE EXCEPTION 'a connector without its own headers has some'; END IF;

  c := crm_connect(a, 'acme_crm', '1', 'api_token', '{}', 'wh-u1');
  UPDATE crm_jobs SET status = 'done' WHERE organization_id = a;

  -- 1. a delivery as it came
  v := crm_store_webhook_events(a, c.id, jsonb_build_array(jsonb_build_object('raw', '{"x":1}', 'headers', jsonb_build_object(
         'Authorization', 'Basic abc', 'COOKIE', 's=1', 'Content-Type', 'application/json', 'X-Acme-Delivery', 'd-1',
         'x-other', 'no', 'user-agent', repeat('u', 400)))));
  IF (v->>'stored')::int <> 1 OR NOT (v->>'job_queued')::boolean THEN RAISE EXCEPTION 'store raw: %', v; END IF;
  SELECT * INTO e FROM crm_webhook_events WHERE connection_id = c.id;
  IF e.raw <> '{"x":1}' OR e.object IS NOT NULL OR e.action IS NOT NULL OR e.remote_id IS NOT NULL OR e.event_id NOT LIKE 'raw:%'
     OR e.processed_at IS NOT NULL THEN RAISE EXCEPTION 'raw row: %', e; END IF;
  IF e.headers <> jsonb_build_object('content-type', 'application/json', 'x-acme-delivery', 'd-1', 'user-agent', repeat('u', 300)) THEN
    RAISE EXCEPTION 'headers kept: %', e.headers; END IF;
  SELECT * INTO j FROM crm_jobs WHERE organization_id = a AND kind = 'webhook_process' AND status = 'waiting';
  IF j.payload <> jsonb_build_object('source', 'crm_connect', 'connection_id', c.id, 'workspace_id', a)
     OR j.dedupe_key <> 'webhook_process:' || c.id THEN RAISE EXCEPTION 'job: %', j; END IF;
  -- two equal bodies are two deliveries; no headers are no headers; one job
  v := crm_store_webhook_events(a, c.id, '[{"raw":"{\"x\":1}"},{"raw":"","headers":"no object"}]');
  SELECT count(*) INTO n FROM crm_webhook_events WHERE connection_id = c.id AND raw IS NOT NULL;
  IF (v->>'stored')::int <> 2 OR n <> 3 THEN RAISE EXCEPTION 'equal bodies: % %', v, n; END IF;
  SELECT count(*) INTO n FROM crm_jobs WHERE organization_id = a AND kind = 'webhook_process' AND status = 'waiting';
  IF n <> 1 THEN RAISE EXCEPTION 'jobs: %', n; END IF;
  -- the cap: at it stored, over it ended without its text
  big := repeat('x', 262144);
  v := crm_store_webhook_events(a, c.id, jsonb_build_array(jsonb_build_object('raw', big),
                                                           jsonb_build_object('raw', big || 'y', 'headers', '{"date":"d"}'::jsonb)));
  IF (v->>'stored')::int <> 1 OR (v->>'dropped')::int <> 1 THEN RAISE EXCEPTION 'cap: %', v; END IF;
  SELECT count(*) INTO n FROM crm_webhook_events WHERE connection_id = c.id AND outcome = 'ignored'
     AND error_code = 'raw_too_large' AND raw IS NULL AND headers IS NULL AND processed_at IS NOT NULL;
  IF n <> 1 THEN RAISE EXCEPTION 'too large: %', n; END IF;
  BEGIN
    INSERT INTO crm_webhook_events (organization_id, connection_id, event_id, raw) VALUES (a, c.id, 'raw:z', big || 'y');
    RAISE EXCEPTION 'the table took a body over the cap';
  EXCEPTION WHEN check_violation THEN NULL;
  END;
  BEGIN
    INSERT INTO crm_webhook_events (organization_id, connection_id, event_id, raw, headers)
    VALUES (a, c.id, 'raw:z', 'x', '{"authorization":"Basic x"}');
    RAISE EXCEPTION 'the table took a credential header';
  EXCEPTION WHEN check_violation THEN NULL;
  END;
  -- only a raw row may be without its parts
  BEGIN
    PERFORM crm_store_webhook_events(a, c.id, '[{"event_id":"e0","object":"deal","action":"change"}]');
    RAISE EXCEPTION 'an event without a record was stored';
  EXCEPTION WHEN check_violation THEN NULL;
  END;
  -- read events and deliveries in one call; a duplicate id is ignored
  v := crm_store_webhook_events(a, c.id, '[{"event_id":"e1","object":"deal","action":"change","remote_id":"r1"},
         {"event_id":"e1","object":"deal","action":"change","remote_id":"r1"},{"raw":"z"}]');
  IF (v->>'stored')::int <> 2 OR (v->>'dropped')::int <> 1 THEN RAISE EXCEPTION 'mixed: %', v; END IF;

  -- 2. claim counts, finish clears, retry
  SELECT count(*), max(q.attempts) INTO n, m FROM crm_claim_webhook_events(a, c.id, 500) q;
  IF n <> 6 OR m <> 1 THEN RAISE EXCEPTION 'claim: % %', n, m; END IF;
  n := crm_finish_webhook_events(a, c.id, jsonb_build_array(
         jsonb_build_object('id', e.id, 'outcome', 'parsed'),
         jsonb_build_object('id', (SELECT id FROM crm_webhook_events WHERE raw = 'z'), 'outcome', 'failed', 'error_code', 'bad_payload'),
         jsonb_build_object('id', (SELECT id FROM crm_webhook_events WHERE event_id = 'e1'), 'outcome', 'retry',
                            'retry_after_seconds', 60, 'count', false)));
  IF n <> 2 THEN RAISE EXCEPTION 'finished: %', n; END IF;
  SELECT count(*) INTO n FROM crm_webhook_events WHERE (id = e.id AND outcome = 'parsed' AND raw IS NULL AND headers IS NULL)
     OR (raw = 'z' AND outcome = 'failed' AND error_code = 'bad_payload');
  IF n <> 2 THEN RAISE EXCEPTION 'cleared: %', n; END IF;
  SELECT q.attempts INTO m FROM crm_webhook_events q WHERE event_id = 'e1' AND processed_at IS NULL AND outcome IS NULL
     AND claimed_until BETWEEN now() + interval '50 seconds' AND now() + interval '70 seconds';
  IF m <> 0 THEN RAISE EXCEPTION 'an uncounted retry: %', m; END IF;
  UPDATE crm_webhook_events SET claimed_until = now() - interval '1 second' WHERE event_id = 'e1';
  SELECT count(*) INTO n FROM crm_claim_webhook_events(a, c.id, 500) q WHERE q.event_id = 'e1' AND q.attempts = 1;
  IF n <> 1 THEN RAISE EXCEPTION 'the retried event did not come back'; END IF;
  PERFORM crm_finish_webhook_events(a, c.id, jsonb_build_array(jsonb_build_object(
    'id', (SELECT id FROM crm_webhook_events WHERE event_id = 'e1'), 'outcome', 'retry', 'error_code', 'x')));
  SELECT q.attempts INTO m FROM crm_webhook_events q WHERE event_id = 'e1';
  IF m <> 1 THEN RAISE EXCEPTION 'a counted retry: %', m; END IF;
  -- ten times, then it is ended and nothing else is held up
  UPDATE crm_webhook_events SET attempts = 10, claimed_until = now() - interval '1 second' WHERE event_id = 'e1';
  SELECT count(*) INTO n FROM crm_claim_webhook_events(a, c.id, 500) q WHERE q.event_id = 'e1';
  SELECT count(*) INTO m FROM crm_webhook_events WHERE event_id = 'e1' AND outcome = 'failed' AND error_code = 'x';
  IF n <> 0 OR m <> 1 THEN RAISE EXCEPTION 'a poisoned event: % %', n, m; END IF;

  -- the sweep: due events of an open, unpaused connection only, one job
  UPDATE crm_jobs SET status = 'done' WHERE organization_id = a;
  SELECT crm_webhook_queue_jobs() INTO n;   -- the rest is claimed and held
  IF n <> 0 THEN RAISE EXCEPTION 'swept held events: %', n; END IF;
  UPDATE crm_webhook_events SET claimed_until = now() - interval '1 second' WHERE connection_id = c.id AND processed_at IS NULL;
  PERFORM crm_set_connection_paused(a, c.id, true);
  IF crm_webhook_queue_jobs() <> 0 THEN RAISE EXCEPTION 'swept a paused connection'; END IF;
  PERFORM crm_set_connection_paused(a, c.id, false);
  UPDATE crm_connections SET status = 'needs_reconnect' WHERE id = c.id;
  IF crm_webhook_queue_jobs() <> 0 THEN RAISE EXCEPTION 'swept a connection that needs its token'; END IF;
  UPDATE crm_connections SET status = 'active' WHERE id = c.id;
  IF crm_webhook_queue_jobs() <> 1 OR crm_webhook_queue_jobs() <> 1 THEN RAISE EXCEPTION 'not swept'; END IF;
  SELECT count(*) INTO n FROM crm_jobs WHERE organization_id = a AND kind = 'webhook_process' AND status = 'waiting'
     AND payload->>'source' = 'crm_connect';
  IF n <> 1 THEN RAISE EXCEPTION 'swept jobs: %', n; END IF;

  -- another workspace's connection
  FOREACH t IN ARRAY ARRAY['store', 'claim', 'finish', 'stage', 'deleted', 'move', 'secret'] LOOP
    BEGIN
      IF t = 'store' THEN PERFORM crm_store_webhook_events(b, c.id, '[{"raw":"x"}]');
      ELSIF t = 'claim' THEN PERFORM crm_claim_webhook_events(b, c.id, 1);
      ELSIF t = 'finish' THEN PERFORM crm_finish_webhook_events(b, c.id, '[]');
      ELSIF t = 'stage' THEN PERFORM crm_stage_records(b, c.id, gen_random_uuid(), 'deal', '[]');
      ELSIF t = 'deleted' THEN PERFORM crm_set_links_deleted(b, c.id, NULL, 'deal', ARRAY['r1'], true);
      ELSIF t = 'move' THEN PERFORM crm_move_link(b, c.id, NULL, 'deal', 'r1', 'r2');
      ELSE PERFORM crm_set_webhook_secret(b, c.id, 'v1:a:b'); END IF;
      RAISE EXCEPTION 'workspace b reached % of a', t;
    EXCEPTION WHEN no_data_found THEN NULL;
    END;
  END LOOP;

  -- 3. staging without a cursor
  INSERT INTO crm_sync_runs (organization_id, connection_id, mode, objects) VALUES (a, c.id, 'webhook', ARRAY['deal'])
  RETURNING id INTO v_run;
  PERFORM crm_stage_page(a, c.id, v_run, 'deal', '[]', 'cur-9', '2026-12-01T00:00:00Z', false);
  n := crm_stage_records(a, c.id, v_run, 'deal', '[{"remote_id":"r1","raw_hash":"h1","email_norm":"","payload":{"title":"T","read_at":"2026-12-02T00:00:00Z"}}]');
  SELECT count(*) INTO m FROM crm_sync_records WHERE run_id = v_run AND remote_id = 'r1' AND raw_hash = 'h1'
     AND email_norm IS NULL AND payload->>'title' = 'T' AND resolved_at IS NULL;
  IF n <> 1 OR m <> 1 THEN RAISE EXCEPTION 'staged: % %', n, m; END IF;
  SELECT q.cursor || '|' || q.since_watermark INTO t FROM crm_sync_cursors q WHERE q.connection_id = c.id AND q.object = 'deal';
  IF t <> 'cur-9|2026-12-01T00:00:00Z' THEN RAISE EXCEPTION 'the cursor moved: %', t; END IF;
  BEGIN
    PERFORM crm_stage_records(a, c.id, v_run, 'deal', (SELECT jsonb_agg('{"remote_id":"x"}'::jsonb) FROM generate_series(1, 1001)));
    RAISE EXCEPTION 'more than 1000 rows';
  EXCEPTION WHEN invalid_parameter_value THEN NULL;
  END;

  -- delete: the mark and one issue, nothing else; a deal is written by the webhook run, never swept back, and guarded
  pl := ensure_crm_default_pipeline(a);
  INSERT INTO companies (organization_id, name) VALUES (a, 'Acme Hook Co') RETURNING id INTO co;
  INSERT INTO companies (organization_id, name) VALUES (a, 'Acme Hook Two') RETURNING id INTO co2;
  SELECT q.deal_id INTO d FROM crm_sync_deals(a, c.id, v_run, jsonb_build_array(jsonb_build_object(
    'key', 'r1', 'company_id', co, 'pipeline_id', pl, 'status', 'open', 'name', 'One'))) q;
  UPDATE crm_external_ids SET remote_read_at = '2026-12-01T10:00:00Z', field_hash = 'h1' WHERE connection_id = c.id AND remote_id = 'r1';
  UPDATE crm_external_ids SET created_at = now() - interval '3 hours', last_pulled_at = now() - interval '2 hours' WHERE connection_id = c.id;
  UPDATE deals SET updated_at = now() - interval '3 hours' WHERE id = d;
  PERFORM crm_sync_deals(a, c.id, v_run, jsonb_build_array(jsonb_build_object('key', 'r1', 'deal_id', d, 'name', 'One changed')));
  v := crm_outbox_sweep(a, c.id, 10);
  SELECT count(*) INTO n FROM crm_sync_outbox WHERE connection_id = c.id;
  IF (v->>'added')::int <> 0 OR n <> 0 THEN RAISE EXCEPTION 'a webhook write was swept: % %', v, n; END IF;
  SELECT * INTO x FROM crm_external_ids WHERE connection_id = c.id AND remote_id = 'r1';
  IF x.remote_read_at <> '2026-12-01T10:00:00Z' OR x.last_pulled_at < now() - interval '1 minute' THEN RAISE EXCEPTION '503 moved the read time: %', x; END IF;
  IF NOT crm_deal_is_synced(a, d) THEN RAISE EXCEPTION 'the D33 guard is off'; END IF;
  n := crm_set_links_deleted(a, c.id, v_run, 'deal', ARRAY['r1', 'unknown'], true);
  m := crm_set_links_deleted(a, c.id, v_run, 'deal', ARRAY['r1'], true);
  IF n <> 1 OR m <> 0 THEN RAISE EXCEPTION 'deleted: % %', n, m; END IF;
  SELECT count(*) INTO n FROM crm_sync_issues WHERE connection_id = c.id AND kind = 'remote_deleted' AND remote_id = 'r1'
     AND sellton_id = d AND run_id = v_run;
  SELECT count(*) INTO m FROM deals WHERE id = d AND stage NOT IN ('WON', 'LOST') AND closed_at IS NULL;
  IF n <> 1 OR m <> 1 THEN RAISE EXCEPTION 'delete issue: % %', n, m; END IF;
  n := crm_set_links_deleted(a, c.id, v_run, 'deal', ARRAY['r1'], false);
  SELECT * INTO x FROM crm_external_ids WHERE connection_id = c.id AND remote_id = 'r1';
  IF n <> 1 OR x.remote_deleted_at IS NOT NULL OR x.field_hash IS NOT NULL THEN RAISE EXCEPTION 'back again: % %', n, x; END IF;
  BEGIN
    PERFORM crm_set_links_deleted(a, c.id, gen_random_uuid(), 'deal', ARRAY['r1'], true);
    RAISE EXCEPTION 'a run of nobody';
  EXCEPTION WHEN no_data_found THEN NULL;
  END;

  -- merge, the survivor not linked: the link is copied, both ids point at the record
  t := crm_move_link(a, c.id, v_run, 'deal', 'r1', 'r9');
  SELECT * INTO x FROM crm_external_ids WHERE connection_id = c.id AND remote_id = 'r9';
  IF t <> 'moved' OR x.sellton_id <> d OR x.field_hash IS NOT NULL OR x.remote_deleted_at IS NOT NULL OR x.created_run_id IS NOT NULL THEN
    RAISE EXCEPTION 'moved: % %', t, x; END IF;
  SELECT * INTO x FROM crm_external_ids WHERE connection_id = c.id AND remote_id = 'r1';
  IF x.sellton_id <> d OR x.merged_into_remote_id <> 'r9' OR x.remote_deleted_at IS NULL THEN RAISE EXCEPTION 'merged away: %', x; END IF;
  IF NOT crm_deal_is_synced(a, d) THEN RAISE EXCEPTION 'the D33 guard is off after a merge'; END IF;
  IF crm_move_link(a, c.id, v_run, 'deal', 'r1', 'r9') <> 'already' OR crm_move_link(a, c.id, v_run, 'deal', 'r77', 'r9') <> 'not_linked'
     THEN RAISE EXCEPTION 'a second merge'; END IF;
  -- a merged away link is never alive again
  IF crm_set_links_deleted(a, c.id, v_run, 'deal', ARRAY['r1'], false) <> 0 THEN RAISE EXCEPTION 'a merged link came back'; END IF;
  -- both linked to different records: each link stays at its own record, one issue names the one left without a live link
  INSERT INTO crm_external_ids (organization_id, connection_id, object, sellton_id, remote_id, field_hash)
  VALUES (a, c.id, 'company', co, 'o1', 'h'), (a, c.id, 'company', co2, 'o2', 'h'), (a, c.id, 'company', co, 'o3', 'h');
  t := crm_move_link(a, c.id, v_run, 'company', 'o1', 'o2');
  SELECT count(*) INTO n FROM crm_external_ids WHERE connection_id = c.id AND object = 'company'
     AND ((remote_id = 'o1' AND sellton_id = co AND merged_into_remote_id = 'o2' AND remote_deleted_at IS NOT NULL)
       OR (remote_id = 'o2' AND sellton_id = co2 AND merged_into_remote_id IS NULL AND remote_deleted_at IS NULL));
  SELECT count(*) INTO m FROM crm_sync_issues WHERE connection_id = c.id AND kind = 'merged' AND remote_id = 'o1' AND sellton_id = co AND reason = 'merged_into=o2';
  IF t <> 'joined' OR n <> 2 OR m <> 1 THEN RAISE EXCEPTION 'joined: % % %', t, n, m; END IF;
  -- both linked to one record: no issue
  t := crm_move_link(a, c.id, v_run, 'company', 'o1', 'o4');
  IF t <> 'moved' THEN RAISE EXCEPTION 'a second merge of one id: %', t; END IF;
  UPDATE crm_external_ids SET sellton_id = co2 WHERE connection_id = c.id AND remote_id = 'o3';
  IF crm_move_link(a, c.id, v_run, 'company', 'o3', 'o2') <> 'joined' THEN RAISE EXCEPTION 'joined to one record'; END IF;
  SELECT count(*) INTO n FROM crm_sync_issues WHERE connection_id = c.id AND kind = 'merged';
  IF n <> 1 THEN RAISE EXCEPTION 'merge issues: %', n; END IF;
  -- the survivor was deleted in Sellton: it is not made again
  UPDATE crm_external_ids SET tombstoned_at = now() WHERE connection_id = c.id AND object = 'company' AND remote_id = 'o4';
  IF crm_move_link(a, c.id, v_run, 'company', 'o2', 'o4') <> 'tombstoned' OR crm_move_link(a, c.id, v_run, 'company', 'o4', 'o8') <> 'tombstoned'
     THEN RAISE EXCEPTION 'tombstones'; END IF;
  SELECT count(*) INTO n FROM companies WHERE id IN (co, co2);
  IF n <> 2 THEN RAISE EXCEPTION 'a merge touched a company'; END IF;
  -- two linked deals merged (second review 1): the merged-away deal is never made again there and stays under D33, also in
  -- the list of aged deals
  INSERT INTO companies (organization_id, name) VALUES (a, 'Acme Hook Three') RETURNING id INTO co2;
  SELECT q.deal_id INTO d2 FROM crm_sync_deals(a, c.id, v_run, jsonb_build_array(jsonb_build_object(
    'key', 'm2', 'company_id', co2, 'pipeline_id', pl, 'status', 'open', 'name', 'Two'))) q;
  INSERT INTO deals (organization_id, company_id, name, stage, pipeline_id, source_kind, created_at)
  SELECT a, co3.id, 'Three', 'LEAD', pl, 'play', now()
    FROM (SELECT id FROM companies WHERE organization_id = a AND id NOT IN (co, co2) LIMIT 1) co3 RETURNING id INTO d;
  UPDATE crm_connections SET settings = settings || jsonb_build_object('push_pipeline_id', pl), created_at = now() - interval '1 day' WHERE id = c.id;
  INSERT INTO crm_external_ids (organization_id, connection_id, object, sellton_id, remote_id, field_hash) VALUES (a, c.id, 'deal', d, 'm1', 'h');
  t := crm_move_link(a, c.id, v_run, 'deal', 'm1', 'm2');
  IF t <> 'joined' OR NOT crm_deal_is_synced(a, d) OR NOT crm_deal_is_synced(a, d2) THEN RAISE EXCEPTION 'D33 after a merge of two deals: %', t; END IF;
  UPDATE deals SET last_activity_at = now() - interval '2 years' WHERE id = d;
  IF EXISTS (SELECT 1 FROM crm_aged_open_deals(ARRAY[a], now() - interval '1 year', 100, NULL, false) q WHERE q.id = d) THEN
    RAISE EXCEPTION 'the aged close would take a merged-away deal'; END IF;
  PERFORM crm_outbox_sweep(a, c.id, 100);
  IF EXISTS (SELECT 1 FROM crm_sync_outbox o WHERE o.connection_id = c.id AND o.sellton_id = d AND o.operation = 'create') THEN
    RAISE EXCEPTION 'a merged-away deal would be made again'; END IF;
  -- chains (second review 5): what was merged into the one that goes follows it; a merge told late lands at the end of the
  -- chain; the other way round changes nothing
  INSERT INTO crm_external_ids (organization_id, connection_id, object, sellton_id, remote_id, field_hash)
  SELECT a, c.id, 'company', gen_random_uuid(), q.r, 'h' FROM unnest(ARRAY['ch1', 'ch2', 'ch3', 'ch4']) AS q(r);
  IF crm_move_link(a, c.id, v_run, 'company', 'ch1', 'ch2') <> 'joined' OR crm_move_link(a, c.id, v_run, 'company', 'ch2', 'ch3') <> 'joined'
     OR crm_move_link(a, c.id, v_run, 'company', 'ch4', 'ch2') <> 'joined' OR crm_move_link(a, c.id, v_run, 'company', 'ch3', 'ch1') <> 'already'
     THEN RAISE EXCEPTION 'chain'; END IF;
  SELECT count(*) INTO n FROM crm_external_ids WHERE connection_id = c.id AND remote_id IN ('ch1', 'ch2', 'ch4') AND merged_into_remote_id = 'ch3'
     AND remote_deleted_at IS NOT NULL;
  SELECT count(*) INTO m FROM crm_external_ids WHERE connection_id = c.id AND remote_id = 'ch3' AND merged_into_remote_id IS NULL AND remote_deleted_at IS NULL;
  IF n <> 3 OR m <> 1 THEN RAISE EXCEPTION 'chain end: % %', n, m; END IF;
  -- an opt-out of one of two merged contacts holds for both, whichever side it was on, and through a chain
  FOR t IN SELECT unnest(ARRAY['p1', 'p2', 'p3']) LOOP
    INSERT INTO contacts (organization_id, name) VALUES (a, 'Merge ' || t) RETURNING id INTO v_contact;
    INSERT INTO crm_external_ids (organization_id, connection_id, object, sellton_id, remote_id, field_hash) VALUES (a, c.id, 'person', v_contact, t, 'h');
  END LOOP;
  UPDATE contacts SET do_not_contact = true WHERE organization_id = a AND name = 'Merge p1';
  UPDATE contacts SET unsubscribed_at = '2026-11-01T00:00:00Z' WHERE organization_id = a AND name = 'Merge p3';
  PERFORM crm_move_link(a, c.id, v_run, 'person', 'p1', 'p2');
  SELECT count(*) INTO n FROM contacts WHERE organization_id = a AND name = 'Merge p2' AND do_not_contact AND unsubscribed_at IS NULL;
  IF n <> 1 THEN RAISE EXCEPTION 'the opt-out was lost in the merge'; END IF;
  PERFORM crm_move_link(a, c.id, v_run, 'person', 'p2', 'p3');
  SELECT count(*) INTO n FROM contacts WHERE organization_id = a AND name LIKE 'Merge p%' AND do_not_contact AND unsubscribed_at = '2026-11-01T00:00:00Z';
  IF n <> 3 THEN RAISE EXCEPTION 'the opt-out was lost in the chain: %', n; END IF;
  SELECT count(*) INTO n FROM crm_opt_out_notes WHERE organization_id = a AND done_at IS NULL;
  SELECT count(*) INTO m FROM crm_opt_out_notes WHERE organization_id = a AND done_at IS NULL AND flag = 'check' AND run_after = now() + interval '1 minute';
  IF n <> 5 OR m <> 5 THEN RAISE EXCEPTION 'one look a contact a minute after each merge: % %', n, m; END IF;
  UPDATE contacts SET do_not_contact = false WHERE organization_id = a AND name = 'Merge p1';   -- within the minute
  PERFORM crm_carry_opt_out_note(id) FROM crm_opt_out_notes WHERE done_at IS NULL ORDER BY id;
  IF (SELECT do_not_contact FROM contacts WHERE organization_id = a AND name = 'Merge p1') THEN RAISE EXCEPTION 'a look set it again'; END IF;
  UPDATE contacts SET do_not_contact = true WHERE organization_id = a AND name = 'Merge p1';
  PERFORM crm_carry_opt_out_note(id) FROM crm_opt_out_notes WHERE done_at IS NULL ORDER BY id;
  IF EXISTS (SELECT 1 FROM crm_opt_out_notes WHERE flag = 'check' AND result IS DISTINCT FROM 'nothing') THEN RAISE EXCEPTION 'a look that found what was there'; END IF;
  -- only a flag that is set makes a note; a clear is this contact's alone, and nothing sets it there again
  DELETE FROM crm_opt_out_notes;
  UPDATE contacts SET do_not_contact = false, unsubscribed_at = NULL WHERE organization_id = a AND name = 'Merge p2';
  IF EXISTS (SELECT 1 FROM crm_opt_out_notes) THEN RAISE EXCEPTION 'a clear was noted'; END IF;
  PERFORM crm_outbox_sweep(a, c.id, 1000);
  PERFORM crm_move_link(a, c.id, v_run, 'person', 'p1', 'p3');
  PERFORM crm_carry_opt_out_note(id) FROM crm_opt_out_notes ORDER BY id;
  SELECT array_agg(name ORDER BY name)::text INTO t FROM contacts WHERE organization_id = a AND name LIKE 'Merge p%' AND do_not_contact AND unsubscribed_at IS NOT NULL;
  IF t IS DISTINCT FROM '{"Merge p1","Merge p3"}' OR (SELECT do_not_contact FROM contacts WHERE organization_id = a AND name = 'Merge p2') THEN RAISE EXCEPTION 'a clear: %', t; END IF;
  -- nor does another merge into the group: what the group holds goes to the new one, not to the one that was cleared
  INSERT INTO contacts (organization_id, name) VALUES (a, 'Merge p5') RETURNING id INTO v_contact;
  INSERT INTO crm_external_ids (organization_id, connection_id, object, sellton_id, remote_id, field_hash) VALUES (a, c.id, 'person', v_contact, 'p5', 'h');
  PERFORM crm_move_link(a, c.id, v_run, 'person', 'p5', 'p3');
  PERFORM crm_carry_opt_out_note(id) FROM crm_opt_out_notes WHERE done_at IS NULL ORDER BY id;
  IF NOT (SELECT do_not_contact FROM contacts WHERE id = v_contact) OR (SELECT do_not_contact FROM contacts WHERE organization_id = a AND name = 'Merge p2') THEN
    RAISE EXCEPTION 'a third one'; END IF;
  -- a new opt-out of one is everybody's, through the app, a pull or a person; the write touches one contact, the note the others
  UPDATE contacts SET do_not_contact = false, unsubscribed_at = NULL WHERE organization_id = a AND name LIKE 'Merge p%';
  DELETE FROM crm_opt_out_notes;
  PERFORM crm_update_contacts(a, (SELECT jsonb_agg(jsonb_build_object('id', id, 'do_not_contact', true)) FROM contacts WHERE organization_id = a AND name = 'Merge p3'));
  SELECT count(*) INTO m FROM contacts WHERE organization_id = a AND name LIKE 'Merge p%' AND do_not_contact;
  IF m <> 1 THEN RAISE EXCEPTION 'a write touched another contact: %', m; END IF;
  PERFORM crm_carry_opt_out_note(id) FROM crm_opt_out_notes WHERE done_at IS NULL ORDER BY id;
  SELECT count(*) INTO n FROM crm_opt_out_notes;
  SELECT count(*) INTO m FROM contacts WHERE organization_id = a AND name LIKE 'Merge p%' AND do_not_contact AND unsubscribed_at IS NULL;
  IF n <> 1 OR m <> 4 THEN RAISE EXCEPTION 'a pull: % %', n, m; END IF;
  UPDATE contacts SET unsubscribed_at = '2026-11-02T00:00:00Z' WHERE organization_id = a AND name = 'Merge p1';
  PERFORM crm_carry_opt_out_note(id) FROM crm_opt_out_notes WHERE done_at IS NULL ORDER BY id;
  SELECT count(*) INTO m FROM contacts WHERE organization_id = a AND name LIKE 'Merge p%' AND unsubscribed_at = '2026-11-02T00:00:00Z';
  IF m <> 4 THEN RAISE EXCEPTION 'an unsubscribe: %', m; END IF;
  -- set and cleared in one statement, or set and taken back before the note was read: only what is set then is shared
  UPDATE contacts SET do_not_contact = (name = 'Merge p1') WHERE organization_id = a AND name LIKE 'Merge p%';
  UPDATE contacts SET do_not_contact = (name = 'Merge p2') WHERE organization_id = a AND name LIKE 'Merge p%';
  PERFORM crm_carry_opt_out_note(id) FROM crm_opt_out_notes WHERE done_at IS NULL ORDER BY id;
  SELECT count(*) INTO m FROM contacts WHERE organization_id = a AND name LIKE 'Merge p%' AND do_not_contact;
  IF m <> 4 THEN RAISE EXCEPTION 'one set, one cleared: %', m; END IF;
  UPDATE contacts SET do_not_contact = false WHERE organization_id = a AND name LIKE 'Merge p%';
  UPDATE contacts SET do_not_contact = true WHERE organization_id = a AND name = 'Merge p1';
  UPDATE contacts SET do_not_contact = false WHERE organization_id = a AND name = 'Merge p1';
  t := crm_carry_opt_out_note((SELECT id FROM crm_opt_out_notes WHERE done_at IS NULL));
  SELECT count(*) INTO m FROM contacts WHERE organization_id = a AND name LIKE 'Merge p%' AND do_not_contact;
  IF t <> 'superseded' OR m <> 0 THEN RAISE EXCEPTION 'taken back: % %', t, m; END IF;
  -- nobody else: a contact that is not merged notes nothing, nor does a write that sets neither flag
  INSERT INTO contacts (organization_id, name) VALUES (a, 'Not merged') RETURNING id INTO v_contact;
  INSERT INTO crm_external_ids (organization_id, connection_id, object, sellton_id, remote_id, field_hash) VALUES (a, c.id, 'person', v_contact, 'p9', 'h');
  UPDATE contacts SET do_not_contact = true WHERE id = v_contact;
  UPDATE contacts SET headline = 'x' WHERE organization_id = a AND name = 'Merge p3';
  IF EXISTS (SELECT 1 FROM crm_opt_out_notes WHERE done_at IS NULL) THEN RAISE EXCEPTION 'noted'; END IF;
  -- the whole set of joined contacts, over every connection: p9 and p10 are one through a second connection, p10 and p3 here (F4)
  INSERT INTO crm_providers (provider, display_name, is_crm) VALUES ('wh_second', 'Second', true);
  c2 := crm_connect(a, 'wh_second', '900', 'api_token', '{}', 'wh-u');
  INSERT INTO contacts (organization_id, name) VALUES (a, 'Merge p10') RETURNING id INTO v_second;
  INSERT INTO crm_external_ids (organization_id, connection_id, object, sellton_id, remote_id, merged_into_remote_id, remote_deleted_at) VALUES
    (a, c.id, 'person', v_second, 'p10', 'p3', now());
  INSERT INTO crm_external_ids (organization_id, connection_id, object, sellton_id, remote_id, merged_into_remote_id, remote_deleted_at) VALUES
    (a, c2.id, 'person', v_second, 's10', NULL, NULL), (a, c2.id, 'person', v_contact, 's9', 's10', now());
  UPDATE contacts SET do_not_contact = false WHERE organization_id = a;
  UPDATE contacts SET do_not_contact = true WHERE organization_id = a AND name = 'Merge p1';
  PERFORM crm_carry_opt_out_note(id) FROM crm_opt_out_notes WHERE done_at IS NULL ORDER BY id;
  SELECT count(*) INTO m FROM contacts WHERE organization_id = a AND (name LIKE 'Merge p%' OR id = v_contact) AND do_not_contact;
  IF m <> 6 THEN RAISE EXCEPTION 'joined over two connections: %', m; END IF;
  -- one of the two is disconnected: those it joins are left out and remembered; opted out meanwhile, they follow when it is back,
  -- and one that was reached and cleared since is left alone
  UPDATE contacts SET do_not_contact = false WHERE organization_id = a;
  UPDATE crm_connections SET status = 'disconnected', disconnected_at = now() WHERE id = c2.id;
  UPDATE contacts SET do_not_contact = true WHERE organization_id = a AND name = 'Merge p1';
  PERFORM crm_carry_opt_out_note(id) FROM crm_opt_out_notes WHERE done_at IS NULL ORDER BY id;
  SELECT count(*) INTO m FROM contacts WHERE organization_id = a AND name LIKE 'Merge p%' AND do_not_contact;
  SELECT count(*) INTO n FROM crm_opt_out_notes WHERE missed = ARRAY[v_contact] AND result = 'carried';
  IF m <> 5 OR n <> 1 OR (SELECT do_not_contact FROM contacts WHERE id = v_contact) THEN RAISE EXCEPTION 'half disconnected: % %', m, n; END IF;
  UPDATE contacts SET do_not_contact = true WHERE id = v_contact;
  PERFORM crm_carry_opt_out_note(id) FROM crm_opt_out_notes WHERE done_at IS NULL ORDER BY id;
  IF (SELECT result FROM crm_opt_out_notes ORDER BY id DESC LIMIT 1) <> 'disconnected' THEN RAISE EXCEPTION 'all disconnected'; END IF;
  UPDATE contacts SET do_not_contact = false WHERE id IN (v_contact) OR (organization_id = a AND name = 'Merge p2');
  c2 := crm_connect(a, 'wh_second', '900', 'api_token', '{}', 'wh-u');
  PERFORM crm_look_for_opt_outs();   -- 508: the minute's look reopens them; what was taken off by hand meanwhile stays off (G4)
  PERFORM crm_carry_opt_out_note(id) FROM crm_opt_out_notes WHERE done_at IS NULL ORDER BY id;
  IF (SELECT do_not_contact FROM contacts WHERE id = v_contact) OR (SELECT do_not_contact FROM contacts WHERE organization_id = a AND name = 'Merge p2')
     OR EXISTS (SELECT 1 FROM crm_opt_out_notes WHERE missed IS NOT NULL OR done_at IS NULL) THEN RAISE EXCEPTION 'connected again'; END IF;
  PERFORM crm_connect(a, 'wh_second', '900', 'api_token', '{}', 'wh-u'); PERFORM crm_look_for_opt_outs();   -- again: nothing is opened a second time
  IF EXISTS (SELECT 1 FROM crm_opt_out_notes WHERE done_at IS NULL) THEN RAISE EXCEPTION 'opened twice'; END IF;
  DELETE FROM crm_external_ids WHERE connection_id = c2.id;
  DELETE FROM crm_external_ids WHERE connection_id = c.id AND remote_id IN ('p9', 'p10', 'p5');
  -- one that is gone, one of another workspace, one that another rule refuses: the note waits for that one alone, the own write
  -- always stands, the fifth time it is listed, and it never ends by itself
  UPDATE contacts SET do_not_contact = false WHERE organization_id = a;
  DELETE FROM crm_opt_out_notes;
  INSERT INTO contacts (organization_id, name) VALUES (b, 'Elsewhere') RETURNING id INTO v_second;
  INSERT INTO crm_external_ids (organization_id, connection_id, object, sellton_id, remote_id, merged_into_remote_id, remote_deleted_at) VALUES
    (a, c.id, 'person', v_second, 'px', 'p3', now());
  ALTER TABLE contacts ADD CONSTRAINT wh_twin CHECK (name <> 'Merge p3' OR NOT do_not_contact);
  UPDATE contacts SET do_not_contact = true WHERE organization_id = a AND name = 'Merge p2';
  t := crm_carry_opt_out_note((SELECT id FROM crm_opt_out_notes WHERE done_at IS NULL));
  SELECT count(*) INTO n FROM crm_opt_out_notes WHERE done_at IS NULL AND tries = 1 AND error_code = '23514' AND run_after > now() AND cardinality(targets) = 1;
  IF t <> 'waits' OR n <> 1 OR (SELECT do_not_contact FROM contacts WHERE id = v_second) OR NOT (SELECT do_not_contact FROM contacts WHERE organization_id = a AND name = 'Merge p1')
     OR NOT (SELECT do_not_contact FROM contacts WHERE organization_id = a AND name = 'Merge p2') THEN RAISE EXCEPTION 'refused: % %', t, n; END IF;
  UPDATE contacts SET do_not_contact = false WHERE organization_id = a AND name = 'Merge p1';   -- cleared while the note waits for p3
  FOR i IN 1..30 LOOP PERFORM crm_carry_opt_out_note((SELECT id FROM crm_opt_out_notes WHERE done_at IS NULL)); END LOOP;
  SELECT count(*) INTO n FROM crm_sync_issues WHERE connection_id = c.id AND reason LIKE 'opt_out_not_shared:%' AND kind = 'skipped' AND remote_id = 'p2';
  IF n <> 1 OR (SELECT run_after - now() FROM crm_opt_out_notes WHERE done_at IS NULL) <> interval '1 hour' THEN RAISE EXCEPTION 'listed: %', n; END IF;
  ALTER TABLE contacts DROP CONSTRAINT wh_twin;
  t := crm_carry_opt_out_note((SELECT id FROM crm_opt_out_notes WHERE done_at IS NULL));
  IF t <> 'carried' OR NOT (SELECT do_not_contact FROM contacts WHERE organization_id = a AND name = 'Merge p3')
     OR (SELECT do_not_contact FROM contacts WHERE organization_id = a AND name = 'Merge p1') THEN RAISE EXCEPTION 'carried later: %', t; END IF;
  UPDATE contacts SET do_not_contact = true WHERE organization_id = a AND name = 'Merge p1';
  DELETE FROM contacts WHERE organization_id = a AND name = 'Merge p1';
  t := crm_carry_opt_out_note((SELECT id FROM crm_opt_out_notes WHERE done_at IS NULL));
  IF t <> 'carried' THEN RAISE EXCEPTION 'gone: %', t; END IF;   -- 508 (G3): what was set goes to the others all the same
  -- a note that cannot be written costs the write nothing; whose links are gone meanwhile shares nothing
  UPDATE contacts SET do_not_contact = false WHERE organization_id = a;
  DELETE FROM crm_opt_out_notes;
  ALTER TABLE crm_opt_out_notes ADD CONSTRAINT wh_never CHECK (organization_id <> 'crm-wh-a');
  UPDATE contacts SET do_not_contact = true WHERE organization_id = a AND name = 'Merge p2';
  ALTER TABLE crm_opt_out_notes DROP CONSTRAINT wh_never;
  IF NOT (SELECT do_not_contact FROM contacts WHERE organization_id = a AND name = 'Merge p2') THEN RAISE EXCEPTION 'the write went with its note'; END IF;
  UPDATE contacts SET do_not_contact = false WHERE organization_id = a;
  UPDATE contacts SET do_not_contact = true WHERE organization_id = a AND name = 'Merge p2';
  DELETE FROM crm_external_ids WHERE connection_id = c.id AND remote_id = 'p2';
  t := crm_carry_opt_out_note((SELECT id FROM crm_opt_out_notes WHERE done_at IS NULL));
  IF t <> 'not_merged' OR (SELECT do_not_contact FROM contacts WHERE organization_id = a AND name = 'Merge p3') THEN RAISE EXCEPTION 'not merged: %', t; END IF;
  -- nobody but the service may run it
  IF has_function_privilege('public', 'public.crm_carry_opt_outs(integer, numeric)', 'EXECUTE') OR has_function_privilege('anon', 'public.crm_carry_opt_outs(integer, numeric)', 'EXECUTE')
     OR has_function_privilege('authenticated', 'public.crm_carry_opt_outs(integer, numeric)', 'EXECUTE') OR NOT has_function_privilege('service_role', 'public.crm_carry_opt_outs(integer, numeric)', 'EXECUTE')
     THEN RAISE EXCEPTION 'the carrying is open'; END IF;
  -- deleted or not must be said (second review 13)
  BEGIN
    PERFORM crm_set_links_deleted(a, c.id, v_run, 'deal', ARRAY['m1'], NULL);
    RAISE EXCEPTION 'no answer was taken as restore';
  EXCEPTION WHEN invalid_parameter_value THEN NULL;
  END;
  -- a job that cannot be queued does not take the delivery with it (second review 2)
  INSERT INTO crm_jobs (organization_id, kind, payload, dedupe_key) SELECT b, 'webhook_process', '{}', 'webhook_process:' || c.id
    WHERE NOT EXISTS (SELECT 1 FROM crm_jobs WHERE dedupe_key = 'webhook_process:' || c.id AND status IN ('waiting', 'running'));
  UPDATE crm_jobs SET organization_id = b WHERE dedupe_key = 'webhook_process:' || c.id AND status IN ('waiting', 'running');
  v := crm_store_webhook_events(a, c.id, '[{"raw":"{\"kept\":1}"}]');
  IF (v->>'stored')::int <> 1 OR (v->>'job_queued')::boolean THEN RAISE EXCEPTION 'a queue fault: %', v; END IF;
  DELETE FROM crm_jobs WHERE dedupe_key = 'webhook_process:' || c.id;
  -- an event that killed five workers is given out alone, after the others (second review 11)
  UPDATE crm_webhook_events SET processed_at = now(), outcome = 'ignored' WHERE connection_id = c.id AND processed_at IS NULL;
  PERFORM crm_store_webhook_events(a, c.id, (SELECT jsonb_agg(jsonb_build_object('event_id', 'w' || g, 'object', 'deal', 'action', 'change', 'remote_id', 'w' || g)) FROM generate_series(1, 4) g));
  UPDATE crm_webhook_events SET attempts = 5 WHERE connection_id = c.id AND event_id IN ('w1', 'w2');
  SELECT array_to_string(array_agg(q.event_id ORDER BY q.event_id), ',') INTO t FROM crm_claim_webhook_events(a, c.id, 100) q;
  IF t <> 'w3,w4' THEN RAISE EXCEPTION 'claimed with the worn ones: %', t; END IF;
  SELECT array_to_string(array_agg(q.event_id), ',') INTO t FROM crm_claim_webhook_events(a, c.id, 100) q;
  IF t <> 'w1' THEN RAISE EXCEPTION 'not alone: %', t; END IF;
  UPDATE crm_webhook_events SET processed_at = now(), outcome = 'ignored' WHERE connection_id = c.id AND processed_at IS NULL;
  -- the address of the receiver
  PERFORM crm_set_webhook_url(a, c.id, 'https://x.example.com/hook?connection=1');
  SELECT settings->>'webhook_url' INTO t FROM crm_connections WHERE id = c.id;
  IF t <> 'https://x.example.com/hook?connection=1' THEN RAISE EXCEPTION 'url: %', t; END IF;
  PERFORM crm_set_webhook_url(a, c.id, NULL);
  IF EXISTS (SELECT 1 FROM crm_connections WHERE id = c.id AND settings ? 'webhook_url') THEN RAISE EXCEPTION 'url stayed'; END IF;
  BEGIN
    PERFORM crm_set_webhook_url(a, c.id, 'http://x');
    RAISE EXCEPTION 'an address without https';
  EXCEPTION WHEN invalid_parameter_value THEN NULL;
  END;
  BEGIN
    PERFORM crm_move_link(a, c.id, v_run, 'deal', 'r9', 'r9');
    RAISE EXCEPTION 'merged into itself';
  EXCEPTION WHEN invalid_parameter_value THEN NULL;
  END;

  -- 5. the sealed password: only sealed, and it goes with the token
  BEGIN
    PERFORM crm_set_webhook_secret(a, c.id, 'plain');
    RAISE EXCEPTION 'an unsealed password was stored';
  EXCEPTION WHEN check_violation THEN NULL;
  END;
  PERFORM crm_set_webhook_secret(a, c.id, 'v1:a:b');
  PERFORM crm_disconnect(a, c.id, 'wh-u1');
  PERFORM crm_clear_connection_secret(a, c.id);
  SELECT count(*) INTO n FROM crm_connections WHERE id = c.id AND webhook_secret_ciphertext IS NULL AND secret_ciphertext IS NULL;
  IF n <> 1 THEN RAISE EXCEPTION 'the password stayed'; END IF;
  -- of a disconnected connection it is only taken away (second review 7)
  PERFORM crm_set_webhook_secret(a, c.id, 'v1:c:d');
  IF EXISTS (SELECT 1 FROM crm_connections WHERE id = c.id AND webhook_secret_ciphertext IS NOT NULL) THEN
    RAISE EXCEPTION 'a disconnected connection took a password'; END IF;
  v := crm_store_webhook_events(a, c.id, '[{"raw":"late"}]');
  IF (v->>'stored')::int <> 0 OR (v->>'dropped')::int <> 1 OR crm_webhook_queue_jobs() <> 0 THEN RAISE EXCEPTION 'disconnected: %', v; END IF;

  -- 6. retention: a read delivery has no text already; an unreadable one keeps it 3 days; the row goes after 14
  UPDATE crm_webhook_events SET processed_at = now() - interval '2 days' WHERE raw = 'z';
  v := purge_crm_sync(a, now(), 1000);
  IF (v->>'raw_cut')::int <> 0 THEN RAISE EXCEPTION 'cut early: %', v; END IF;
  UPDATE crm_webhook_events SET processed_at = now() - interval '4 days' WHERE raw = 'z';
  v := purge_crm_sync(a, now(), 1000);
  SELECT count(*) INTO n FROM crm_webhook_events WHERE error_code = 'bad_payload' AND raw IS NULL;
  IF (v->>'raw_cut')::int <> 1 OR n <> 1 THEN RAISE EXCEPTION 'cut: % %', v, n; END IF;
  -- a paused connection's unread event is kept 30 days
  UPDATE crm_webhook_events SET processed_at = NULL, outcome = NULL, raw = NULL WHERE connection_id = c.id AND event_id IN ('w1', 'w2');
  UPDATE crm_webhook_events SET received_at = now() - interval '15 days' WHERE connection_id = c.id AND processed_at IS NULL;
  SELECT count(*) INTO m FROM crm_webhook_events WHERE connection_id = c.id AND processed_at IS NULL;
  v := purge_crm_sync(a, now(), 1000);
  IF m = 0 OR (v->>'webhook_events')::int <> 0 THEN RAISE EXCEPTION 'an unread event went after 15 days: % %', v, m; END IF;
  UPDATE crm_webhook_events SET received_at = now() - interval '31 days' WHERE connection_id = c.id AND processed_at IS NULL;
  v := purge_crm_sync(a, now(), 1000);
  IF (v->>'webhook_events')::int <> m THEN RAISE EXCEPTION 'an unread delivery stays for ever: % %', v, m; END IF;

  -- what has ended goes after 30 days, nothing open and no audit row (second review 12)
  DELETE FROM crm_jobs WHERE organization_id = a;
  INSERT INTO crm_jobs (organization_id, kind, payload, dedupe_key, status, finished_at)
  SELECT a, 'sync_run', '{}', 'pg' || g, CASE WHEN g % 2 = 0 THEN 'done' ELSE 'failed' END, now() - interval '31 days' FROM generate_series(1, 6) g;
  INSERT INTO crm_jobs (organization_id, kind, payload, dedupe_key, status, finished_at) VALUES
    (a, 'sync_run', '{}', 'pg-young', 'done', now() - interval '29 days'), (a, 'sync_run', '{}', 'pg-wait', 'waiting', now() - interval '99 days'),
    (a, 'sync_run', '{}', 'pg-run', 'running', now() - interval '99 days');
  INSERT INTO crm_sync_runs (organization_id, connection_id, mode, objects, status, finished_at) VALUES
    (a, c.id, 'webhook', '{deal}', 'done', now() - interval '31 days') RETURNING id INTO v_run;
  PERFORM crm_stage_records(a, c.id, v_run, 'deal', '[{"remote_id":"old1","raw_hash":"h","payload":{}},{"remote_id":"old2","raw_hash":"h","payload":{}}]');
  UPDATE crm_sync_records SET resolved_at = now(), outcome = 'unchanged' WHERE run_id = v_run;
  INSERT INTO crm_sync_runs (organization_id, connection_id, mode, objects, status, finished_at) VALUES
    (a, c.id, 'webhook', '{deal}', 'done', now() - interval '29 days'), (a, c.id, 'poll', '{deal}', 'done', now() - interval '99 days'),
    (a, c.id, 'webhook', '{deal}', 'running', now() - interval '99 days'), (a, c.id, 'webhook', '{company}', 'done', now() - interval '99 days');
  PERFORM crm_stage_records(a, c.id, (SELECT id FROM crm_sync_runs WHERE connection_id = c.id AND objects = '{company}' AND mode = 'webhook'), 'deal', '[{"remote_id":"open1","raw_hash":"h","payload":{}}]');
  INSERT INTO crm_sync_runs (organization_id, connection_id, mode, objects, status, finished_at) VALUES
    (a, c.id, 'webhook', '{person}', 'done', now() - interval '99 days') RETURNING id INTO v_run2;
  INSERT INTO crm_sync_audit (organization_id, connection_id, run_id, object, field, direction) VALUES (a, c.id, v_run2, 'deal', 'amount', 'push');
  SELECT count(*) INTO m FROM crm_sync_audit;
  v := purge_crm_ended(a, now(), 4);
  IF v <> '{"jobs": 4, "webhook_staged": 2, "webhook_runs": 1, "skips": 0, "create_attempts": 0}'::jsonb THEN RAISE EXCEPTION 'purge: %', v; END IF;
  v := purge_crm_ended(a, now(), 4);
  IF v <> '{"jobs": 2, "webhook_staged": 0, "webhook_runs": 0, "skips": 0, "create_attempts": 0}'::jsonb THEN RAISE EXCEPTION 'purge 2: %', v; END IF;
  SELECT count(*) INTO n FROM crm_jobs WHERE organization_id = a;
  IF n <> 3 THEN RAISE EXCEPTION 'an open or young job went: %', n; END IF;
  SELECT count(*) INTO n FROM crm_sync_audit WHERE run_id IS NOT NULL;
  IF n <> m THEN RAISE EXCEPTION 'an audit row went or lost its run: % %', n, m; END IF;
  IF EXISTS (SELECT 1 FROM crm_sync_runs WHERE id = v_run) OR NOT EXISTS (SELECT 1 FROM crm_sync_records WHERE remote_id = 'open1')
     THEN RAISE EXCEPTION 'runs'; END IF;
  UPDATE crm_jobs SET finished_at = now() - interval '31 days' WHERE dedupe_key = 'pg-young';
  n := purge_crm_ended_all();
  IF n < 1 OR EXISTS (SELECT 1 FROM crm_jobs WHERE dedupe_key = 'pg-young') THEN RAISE EXCEPTION 'purge all'; END IF;
  -- batch after batch until nothing is left (recheck N5); with no time, one batch and the next run goes on
  INSERT INTO crm_jobs (organization_id, kind, payload, dedupe_key, status, finished_at)
  SELECT a, 'sync_run', '{}', 'pgb' || g, 'done', now() - interval '31 days' FROM generate_series(1, 50) g;
  PERFORM purge_crm_ended_all(7, 0);
  SELECT count(*) INTO n FROM crm_jobs WHERE dedupe_key LIKE 'pgb%';
  IF n <> 43 THEN RAISE EXCEPTION 'one batch without time: %', n; END IF;
  PERFORM purge_crm_ended_all(7, 30);
  SELECT count(*) INTO n FROM crm_jobs WHERE dedupe_key LIKE 'pgb%';
  IF n <> 0 THEN RAISE EXCEPTION 'batches left %', n; END IF;
  FOREACH t IN ARRAY ARRAY['idx_crm_imports_job', 'idx_crm_imports_run', 'idx_crm_sync_cursors_run'] LOOP
    IF to_regclass('public.' || t) IS NULL THEN RAISE EXCEPTION 'no index %', t; END IF;
  END LOOP;
  -- a row that came after a skipped one of its record stays: else the old skip would be the newest again (N6)
  INSERT INTO crm_sync_runs (organization_id, connection_id, mode, objects, status, finished_at) VALUES
    (a, c.id, 'poll', '{deal}', 'done', now() - interval '99 days') RETURNING id INTO v_run;
  PERFORM crm_stage_records(a, c.id, v_run, 'deal', '[{"remote_id":"n6","raw_hash":"h","payload":{}}]');
  UPDATE crm_sync_records SET resolved_at = now(), outcome = 'skipped', skip_reason = 'company_not_found' WHERE run_id = v_run;
  INSERT INTO crm_sync_runs (organization_id, connection_id, mode, objects, status, finished_at) VALUES
    (a, c.id, 'webhook', '{offer}', 'done', now() - interval '31 days') RETURNING id INTO v_run;
  PERFORM crm_stage_records(a, c.id, v_run, 'deal', '[{"remote_id":"n6","raw_hash":"h2","payload":{}},{"remote_id":"n6-other","raw_hash":"h","payload":{"skip_tries":4}}]');
  SELECT skip_tries INTO n FROM crm_sync_records WHERE run_id = v_run AND remote_id = 'n6-other';
  IF n IS DISTINCT FROM 4 THEN RAISE EXCEPTION 'the tries are not kept beside the payload: %', n; END IF;
  UPDATE crm_sync_records SET resolved_at = now(), outcome = 'updated' WHERE run_id = v_run;
  v := purge_crm_ended(a, now(), 100);
  SELECT count(*) INTO n FROM crm_sync_records WHERE run_id = v_run AND remote_id = 'n6';
  IF n <> 1 OR EXISTS (SELECT 1 FROM crm_sync_records WHERE remote_id = 'n6-other') THEN RAISE EXCEPTION 'the old skip is back: % %', v, n; END IF;
  -- of the skips of one state only the newest stays (K1)
  INSERT INTO crm_sync_runs (organization_id, connection_id, mode, objects, status, finished_at) VALUES (a, c.id, 'poll', '{deal}', 'done', now()) RETURNING id INTO v_run2;
  INSERT INTO crm_sync_records (organization_id, connection_id, run_id, object, remote_id, raw_hash, skip_tries, resolved_at, outcome, skip_reason)
  SELECT a, c.id, v_run2, 'deal', 'k1', CASE WHEN g < 4 THEN 'h1' ELSE 'h2' END, g, now() - interval '2 days', 'skipped', 'company_not_found' FROM generate_series(1, 9) g;
  PERFORM purge_crm_ended(a, now(), 1000);
  SELECT array_agg(raw_hash || skip_tries ORDER BY id)::text INTO t FROM crm_sync_records WHERE remote_id = 'k1';
  IF t IS DISTINCT FROM '{h13,h29}' THEN RAISE EXCEPTION 'skips of one state: %', t; END IF;
  BEGIN
    PERFORM purge_crm_ended(a, now() + interval '90 days', 10);
    RAISE EXCEPTION 'a time ahead was taken';
  EXCEPTION WHEN invalid_parameter_value THEN NULL;
  END;

  -- rights
  FOREACH t IN ARRAY ARRAY['crm_webhook_safe_headers(text, jsonb)', 'crm_store_webhook_events(text, uuid, jsonb)',
      'crm_claim_webhook_events(text, uuid, integer)', 'crm_finish_webhook_events(text, uuid, jsonb)', 'crm_webhook_queue_jobs()',
      'crm_stage_records(text, uuid, uuid, text, jsonb)', 'crm_set_links_deleted(text, uuid, uuid, text, text[], boolean)',
      'crm_move_link(text, uuid, uuid, text, text, text)', 'crm_set_webhook_secret(text, uuid, text)',
      'crm_clear_connection_secret(text, uuid)', 'purge_crm_sync(text, timestamptz, integer)',
      'crm_opt_out_group(text, uuid, boolean)', 'crm_opt_out_note_failed(bigint, text)', 'crm_look_for_opt_outs(timestamptz)', 'crm_carry_opt_out_note(bigint, timestamptz, integer)', 'crm_carry_opt_outs(integer, numeric)', 'crm_set_webhook_url(text, uuid, text)', 'purge_crm_ended(text, timestamptz, integer)',
      'purge_crm_ended_all(integer, numeric)', 'crm_note_opt_out()', 'crm_deal_is_synced(text, uuid)',
      'crm_aged_open_deals(text[], timestamptz, integer, uuid, boolean)'] LOOP
    IF has_function_privilege('anon', 'public.' || t, 'EXECUTE') OR has_function_privilege('authenticated', 'public.' || t, 'EXECUTE')
       OR NOT has_function_privilege('service_role', 'public.' || t, 'EXECUTE') THEN RAISE EXCEPTION 'rights of %', t; END IF;
    SELECT count(*) INTO n FROM pg_proc p WHERE p.oid = to_regprocedure('public.' || t) AND p.prosecdef
       AND p.proconfig @> ARRAY['search_path=public, pg_temp'];
    IF n <> 1 THEN RAISE EXCEPTION 'security of %', t; END IF;
  END LOOP;
  RAISE NOTICE '506 contract passed';
END $$;
ROLLBACK;
