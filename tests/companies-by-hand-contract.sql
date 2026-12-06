\set ON_ERROR_STOP on

-- 520 (PLAN_COMPANIES_ADDED_BY_HAND F2 to F4). Run with tests/run-companies-by-hand-contract.sh. Everything rolls back.
BEGIN;
SET LOCAL TIME ZONE 'UTC';
INSERT INTO organization (id, name) VALUES ('cbh-a', 'A'), ('cbh-b', 'B');

CREATE FUNCTION pg_temp.ok(p_what text, p_got boolean) RETURNS void LANGUAGE plpgsql AS $$
BEGIN IF p_got IS NOT TRUE THEN RAISE EXCEPTION '%', p_what; END IF; END $$;
CREATE FUNCTION pg_temp.co(p_name text, p_org text DEFAULT 'cbh-a', p_list uuid DEFAULT NULL, p_domain text DEFAULT 'x.example') RETURNS uuid LANGUAGE sql AS $$
  INSERT INTO companies (organization_id, name, website, crm_list_id, processing_status)
  VALUES (p_org, p_name, p_domain, p_list::text, 'imported') RETURNING id $$;
CREATE FUNCTION pg_temp.due(p_id uuid) RETURNS void LANGUAGE sql AS $$
  UPDATE company_work_queue SET next_attempt_at = now() - interval '1 second' WHERE id = p_id $$;

DO $$
DECLARE
  a uuid; b uuid; c uuid; d uuid; e uuid; other uuid; lst uuid; job uuid; job2 uuid; r record; q company_work_queue; q2 company_work_queue;
  n int; t text; play uuid; done uuid; marked uuid := gen_random_uuid();
BEGIN
  -- 1. Watching: off for everyone; the scope of every company nobody switched on is what it was
  INSERT INTO organization_settings (organization_id, general_settings)
  VALUES ('cbh-a', jsonb_build_object('signals', jsonb_build_object('list_ids', jsonb_build_array(marked))))
  ON CONFLICT (organization_id) DO UPDATE SET general_settings = EXCLUDED.general_settings;
  INSERT INTO campaigns (organization_id, name, status) VALUES ('cbh-a', 'Active', 'active') RETURNING id INTO play;
  INSERT INTO campaigns (organization_id, name, status) VALUES ('cbh-a', 'Done', 'paused') RETURNING id INTO done;
  INSERT INTO brain_signal_cursor (environment, next_after) VALUES ('finished_plays:cbh-a', 'x');
  INSERT INTO campaign_companies (organization_id, campaign_id, company_id) VALUES
    ('cbh-a', play, pg_temp.co('in_play')), ('cbh-a', done, pg_temp.co('in_done'));
  INSERT INTO crm_list_members (organization_id, list_id, company_id) VALUES ('cbh-a', marked, pg_temp.co('in_list'));
  a := pg_temp.co('by_hand'); b := pg_temp.co('no_site', 'cbh-a', NULL, NULL); other := pg_temp.co('other', 'cbh-b');
  PERFORM pg_temp.ok('nothing is watched by itself', NOT EXISTS (SELECT 1 FROM companies WHERE signals_watch));
  PERFORM pg_temp.ok('three companies watched as before', (SELECT count(*) = 3 FROM signal_scope_companies('cbh-a')));
  FOR t IN SELECT unnest(ARRAY['cbh-a', 'cbh-b']) LOOP
    PERFORM pg_temp.ok('same rows with the flag off ' || t, NOT EXISTS (
      (SELECT * FROM signal_scope_companies(t, true) EXCEPT SELECT * FROM signal_scope_before_520(t, true))
      UNION ALL (SELECT * FROM signal_scope_before_520(t, true) EXCEPT SELECT * FROM signal_scope_companies(t, true))));
  END LOOP;
  UPDATE companies SET signals_watch = true WHERE id IN (a, b);
  PERFORM pg_temp.ok('exactly the switched company is added', (SELECT array_agg(company_id) = ARRAY[a] FROM (
    SELECT * FROM signal_scope_companies('cbh-a') EXCEPT SELECT * FROM signal_scope_before_520('cbh-a')) x));
  PERFORM pg_temp.ok('a company without a website is not read', (SELECT count(*) = 2 FROM (
    SELECT * FROM signal_scope_companies('cbh-a', true) EXCEPT SELECT * FROM signal_scope_before_520('cbh-a', true)) x));
  PERFORM pg_temp.ok('another workspace sees nothing of it', NOT EXISTS (SELECT 1 FROM signal_scope_companies('cbh-b', true)));
  UPDATE companies SET signals_watch = true WHERE name = 'in_play';
  PERFORM pg_temp.ok('one row for a company watched twice over', (SELECT count(*) = 4 AND count(DISTINCT company_id) = 4 FROM signal_scope_companies('cbh-a')));
  UPDATE companies SET signals_watch = false;

  -- 2. Research cannot be queued without the tick of an upload
  BEGIN
    INSERT INTO company_work_queue (organization_id, company_id, kind, source, requested_by) VALUES ('cbh-a', a, 'research', 'list_upload', 'u');
    RAISE EXCEPTION 'research without a tick was accepted';
  EXCEPTION WHEN check_violation THEN NULL; END;
  BEGIN
    INSERT INTO company_work_queue (organization_id, company_id, kind, source, requested_by, research_ticked) VALUES ('cbh-a', a, 'research', 'added_by_hand', 'u', true);
    RAISE EXCEPTION 'research by hand was accepted';
  EXCEPTION WHEN check_violation THEN NULL; END;

  -- 3. An upload nobody asked for, an unticked one, a ticked one
  INSERT INTO crm_lists (organization_id, name) VALUES ('cbh-a', 'L') RETURNING id INTO lst;
  INSERT INTO crm_import_jobs (organization_id, list_id, created_at) VALUES ('cbh-a', lst, now() - interval '1 minute') RETURNING id INTO job;
  c := pg_temp.co('new_1', 'cbh-a', lst); d := pg_temp.co('new_2', 'cbh-a', lst, NULL); e := pg_temp.co('old_1');
  INSERT INTO crm_raw_records (organization_id, list_id, extracted_company_id) VALUES ('cbh-a', lst, c), ('cbh-a', lst, d), ('cbh-a', lst, e), ('cbh-a', lst, e);
  PERFORM pg_temp.ok('no ask, nothing to take', NOT company_work_take_upload('cbh-a', lst, job));
  SELECT * INTO r FROM company_work_queue_upload('cbh-a', job);
  PERFORM pg_temp.ok('no ask, no rows', r.details = 0 AND r.research = 0 AND NOT EXISTS (SELECT 1 FROM company_work_queue));
  PERFORM pg_temp.ok('another workspace cannot ask', NOT company_work_ask_upload('cbh-b', lst, 'u', true));
  PERFORM pg_temp.ok('asked, unticked', company_work_ask_upload('cbh-a', lst, 'u'));
  PERFORM pg_temp.ok('another workspace cannot take it', NOT company_work_take_upload('cbh-b', lst, job));
  PERFORM pg_temp.ok('taken', company_work_take_upload('cbh-a', lst, job));
  PERFORM pg_temp.ok('taken once', NOT company_work_take_upload('cbh-a', lst, job));
  SELECT * INTO r FROM company_work_queue_upload('cbh-b', job);
  PERFORM pg_temp.ok('another workspace queues nothing', r.details = 0);
  SELECT * INTO r FROM company_work_queue_upload('cbh-a', job);
  PERFORM pg_temp.ok('unticked: the two new companies, no research', r.details = 2 AND r.research = 0);
  SELECT * INTO r FROM company_work_queue_upload('cbh-a', job);
  PERFORM pg_temp.ok('a second run adds nothing', r.details = 0 AND r.research = 0);
  PERFORM pg_temp.ok('no research row at all', NOT EXISTS (SELECT 1 FROM company_work_queue WHERE kind = 'research'));

  PERFORM company_work_ask_upload('cbh-a', lst, 'u', true);
  UPDATE crm_lists SET upload_asked_at = now() - interval '2 hours' WHERE id = lst;
  INSERT INTO crm_import_jobs (organization_id, list_id, created_at) VALUES ('cbh-a', lst, now() - interval '1 minute') RETURNING id INTO job2;
  PERFORM pg_temp.ok('an old ask is dropped', NOT company_work_take_upload('cbh-a', lst, job2));
  PERFORM pg_temp.ok('and gone', (SELECT NOT upload_research AND upload_asked_at IS NULL FROM crm_lists WHERE id = lst));
  PERFORM company_work_ask_upload('cbh-a', lst, 'u', true);
  PERFORM company_work_take_upload('cbh-a', lst, job2);
  UPDATE companies SET deep_research = '{"a": 1}' WHERE id = e;
  SELECT * INTO r FROM company_work_queue_upload('cbh-a', job2);
  PERFORM pg_temp.ok('ticked: not the one without a website, not the researched one', r.research = 1
    AND (SELECT array_agg(company_id) = ARRAY[c] FROM company_work_queue WHERE kind = 'research'));
  UPDATE companies SET deep_research = '{"research_metadata": {"availability": {"status": "unavailable"}}}' WHERE id = e;
  SELECT * INTO r FROM company_work_queue_upload('cbh-a', job2);
  PERFORM pg_temp.ok('an unavailable mark is not research', r.research = 1);
  PERFORM pg_temp.ok('usable research', company_has_usable_research('{"a":1}') AND company_has_usable_research('"text"')
    AND NOT company_has_usable_research(NULL) AND NOT company_has_usable_research('{}') AND NOT company_has_usable_research('[]') AND NOT company_has_usable_research('null'));

  -- 4. Claiming: one row, one worker; a paid run starts once
  SELECT * INTO q FROM company_work_claim('research');
  SELECT * INTO q2 FROM company_work_claim('research');
  PERFORM pg_temp.ok('two claims, two rows', q.id IS NOT NULL AND q2.id IS NOT NULL AND q.id <> q2.id);
  PERFORM pg_temp.ok('no third', NOT EXISTS (SELECT 1 FROM company_work_claim('research')));
  PERFORM pg_temp.ok('another token cannot start it', NOT company_work_start_paid(q.id, q2.claim_token));
  PERFORM pg_temp.ok('it starts', company_work_start_paid(q.id, q.claim_token));
  PERFORM pg_temp.ok('once', NOT company_work_start_paid(q.id, q.claim_token));
  PERFORM pg_temp.ok('a started run is not retried', company_work_finish(q.id, q.claim_token, 'retry', 'x') = 'failed');
  PERFORM pg_temp.ok('a finished row is nobody''s', company_work_finish(q.id, q.claim_token, 'done') IS NULL);
  PERFORM company_work_start_paid(q2.id, q2.claim_token);
  PERFORM pg_temp.ok('certain to have cost nothing: retried', company_work_finish(q2.id, q2.claim_token, 'retry', 'provider_unavailable', true) = 'waiting');
  PERFORM pg_temp.ok('in 5 minutes, the mark cleared', (SELECT next_attempt_at = now() + interval '5 minutes' AND paid_started_at IS NULL AND attempts = 1 FROM company_work_queue WHERE id = q2.id));
  PERFORM pg_temp.due(q2.id);
  SELECT * INTO q2 FROM company_work_claim('research');
  PERFORM company_work_start_paid(q2.id, q2.claim_token);
  UPDATE company_work_queue SET lease_until = now() - interval '1 second' WHERE id = q2.id;
  PERFORM pg_temp.ok('a worker that went away after the start: never again', NOT EXISTS (SELECT 1 FROM company_work_claim('research')));
  PERFORM pg_temp.ok('its outcome is unknown', (SELECT status = 'failed' AND last_reason = 'unknown_outcome' FROM company_work_queue WHERE id = q2.id));
  SELECT * INTO r FROM company_work_queue_upload('cbh-a', job2);
  PERFORM pg_temp.ok('the same upload makes no second paid row', r.research = 0);

  -- 5. The waits: 5, 15, 60 minutes, 6 and 24 hours, then failed
  DELETE FROM company_work_queue;
  PERFORM pg_temp.ok('the lookup a person started waits', company_work_retry_details('cbh-a', a, 'u'));
  PERFORM pg_temp.ok('twice is one row', company_work_retry_details('cbh-a', a, 'u') AND (SELECT count(*) = 1 AND min(next_attempt_at) = now() + interval '5 minutes' FROM company_work_queue));
  PERFORM pg_temp.ok('another workspace: nothing', NOT company_work_retry_details('cbh-b', a, 'u'));
  FOR n IN 2..5 LOOP
    PERFORM pg_temp.due(id) FROM company_work_queue;
    SELECT * INTO q FROM company_work_claim('details');
    PERFORM company_work_finish(q.id, q.claim_token, 'retry', 'unavailable');
    PERFORM pg_temp.ok('wait ' || n, (SELECT status = 'waiting' AND attempts = n AND next_attempt_at = now() + company_work_wait(n) FROM company_work_queue));
  END LOOP;
  PERFORM pg_temp.ok('the waits', (SELECT array_agg(company_work_wait(i)) = ARRAY[interval '5 minutes', interval '15 minutes', interval '60 minutes', interval '6 hours', interval '24 hours', NULL] FROM generate_series(1, 6) i));
  PERFORM pg_temp.due(id) FROM company_work_queue;
  SELECT * INTO q FROM company_work_claim('details');
  PERFORM pg_temp.ok('given up', company_work_finish(q.id, q.claim_token, 'retry', 'unavailable') = 'failed');

  -- 6. Blocked: an hour, attempts kept, 7 days
  PERFORM company_work_retry_details('cbh-a', a, 'u');
  PERFORM pg_temp.due(id) FROM company_work_queue WHERE status = 'waiting';
  SELECT * INTO q FROM company_work_claim('details');
  PERFORM pg_temp.ok('blocked waits', company_work_finish(q.id, q.claim_token, 'blocked', 'spend_limit_reached') = 'waiting');
  PERFORM pg_temp.ok('an hour, attempts kept', (SELECT attempts = 1 AND next_attempt_at = now() + interval '60 minutes' FROM company_work_queue WHERE id = q.id));
  UPDATE company_work_queue SET blocked_since = now() - interval '7 days' WHERE id = q.id;
  PERFORM pg_temp.due(q.id);
  SELECT * INTO q FROM company_work_claim('details');
  PERFORM pg_temp.ok('seven days', company_work_finish(q.id, q.claim_token, 'blocked', 'spend_limit_reached') = 'failed');

  -- 7. A lookup whose worker went away is tried again later
  PERFORM company_work_retry_details('cbh-a', a, 'u');
  PERFORM pg_temp.due(id) FROM company_work_queue WHERE status = 'waiting';
  SELECT * INTO q FROM company_work_claim('details');
  UPDATE company_work_queue SET lease_until = now() - interval '1 second' WHERE id = q.id;
  PERFORM pg_temp.ok('not at once', NOT EXISTS (SELECT 1 FROM company_work_claim('details')));
  PERFORM pg_temp.ok('later', (SELECT status = 'waiting' AND attempts = 2 FROM company_work_queue WHERE id = q.id));

  -- 8. Workspaces take turns; a deleted company ends its row
  DELETE FROM company_work_queue;
  FOR n IN 1..4 LOOP PERFORM company_work_retry_details('cbh-a', pg_temp.co('turn_' || n), 'u'); END LOOP;
  PERFORM company_work_retry_details('cbh-b', other, 'u');
  UPDATE company_work_queue SET next_attempt_at = now() - interval '1 hour' WHERE organization_id = 'cbh-a';
  UPDATE company_work_queue SET next_attempt_at = now() - interval '1 second' WHERE organization_id = 'cbh-b';
  SELECT * INTO q FROM company_work_claim('details');
  UPDATE company_work_queue SET claimed_at = clock_timestamp() - interval '1 second' WHERE id = q.id;
  SELECT * INTO q2 FROM company_work_claim('details');
  PERFORM pg_temp.ok('turns', q.organization_id <> q2.organization_id);
  DELETE FROM companies WHERE id = q.company_id;
  PERFORM pg_temp.ok('a deleted company', NOT EXISTS (SELECT 1 FROM company_work_queue WHERE id = q.id));

  -- 9. Nobody but the service role; no stored status was touched
  PERFORM pg_temp.ok('RLS', (SELECT relrowsecurity FROM pg_class WHERE oid = 'public.company_work_queue'::regclass));
  FOR t IN SELECT unnest(ARRAY['anon', 'authenticated']) LOOP
    PERFORM pg_temp.ok('table ' || t, NOT has_table_privilege(t, 'public.company_work_queue', 'SELECT,INSERT,UPDATE,DELETE'));
    PERFORM pg_temp.ok('functions ' || t, NOT EXISTS (SELECT 1 FROM pg_proc p JOIN pg_namespace s ON s.oid = p.pronamespace
      WHERE s.nspname = 'public' AND (p.proname LIKE 'company\_work\_%' OR p.proname IN ('company_has_usable_research', 'signal_scope_companies')) AND has_function_privilege(t, p.oid, 'EXECUTE')));
  END LOOP;
  PERFORM pg_temp.ok('service role', has_table_privilege('service_role', 'public.company_work_queue', 'SELECT') AND has_function_privilege('service_role', 'public.company_work_claim(text, integer)', 'EXECUTE'));
  PERFORM pg_temp.ok('statuses', NOT EXISTS (SELECT 1 FROM companies WHERE organization_id LIKE 'cbh-%' AND processing_status <> 'imported'));
END;
$$;
ROLLBACK;
\echo 'companies by hand: ok'
