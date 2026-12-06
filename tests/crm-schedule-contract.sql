-- Disposable database only, after 480 to 482, 501 to 505 and 511. Rolled back. Never together with 514: its cron would queue what
-- this suite counts.
-- docs/CONTRACT_CRM.md 9.18 (511): crm_schedule_due and the id list of a reconcile.
BEGIN;
SET LOCAL TIME ZONE 'UTC';
INSERT INTO organization(id) VALUES ('sc-a'), ('sc-b') ON CONFLICT DO NOTHING;
INSERT INTO crm_providers (provider, display_name, is_crm) VALUES ('acme_crm', 'Acme CRM', true), ('zed_crm', 'Zed CRM', true),
  ('yot_crm', 'Yot CRM', true);

CREATE FUNCTION pg_temp.conn(p_org text, p_provider text, p_imported boolean DEFAULT true) RETURNS uuid LANGUAGE plpgsql AS $$
DECLARE v uuid;
BEGIN
  INSERT INTO crm_connections (organization_id, provider, status, auth_type) VALUES (p_org, p_provider, 'active', 'api_token') RETURNING id INTO v;
  INSERT INTO crm_sync_runs (organization_id, connection_id, mode, objects, status)
  VALUES (p_org, v, 'first_import', ARRAY['company', 'person'], CASE WHEN p_imported THEN 'done' ELSE 'running' END);
  RETURN v;
END $$;
CREATE FUNCTION pg_temp.jobs(p uuid, p_mode text DEFAULT 'poll') RETURNS bigint LANGUAGE sql AS $$
  SELECT count(*) FROM crm_jobs j WHERE j.payload->>'connection_id' = p::text AND j.payload->>'mode' = p_mode $$;
CREATE FUNCTION pg_temp.eq(p_what text, p_a anyelement, p_b anyelement) RETURNS void LANGUAGE plpgsql AS $$
BEGIN IF p_a IS DISTINCT FROM p_b THEN RAISE EXCEPTION '%: % is not %', p_what, p_a, p_b; END IF; END $$;
-- a job at its end, as a worker leaves it
CREATE FUNCTION pg_temp.ends(p uuid, p_status text, p_code text DEFAULT NULL, p_text text DEFAULT NULL) RETURNS void LANGUAGE sql AS $$
  UPDATE crm_jobs SET status = p_status, started_at = now(), finished_at = now(), error_code = p_code, error_text = p_text
   WHERE payload->>'connection_id' = p::text AND status IN ('waiting', 'running') $$;

-- 511 alone starts nothing: the cron of the schedule is 514's, after the code that can run its jobs
DO $$
BEGIN
  IF to_regclass('cron.job') IS NOT NULL THEN
    EXECUTE $q$DO $i$ BEGIN IF EXISTS (SELECT 1 FROM cron.job WHERE jobname = 'sellton-crm-sync-schedule') THEN RAISE EXCEPTION 'the schedule started'; END IF; END $i$ $q$;
  END IF;
END $$;

DO $$
DECLARE
  c uuid := pg_temp.conn('sc-a', 'acme_crm'); d uuid; t0 timestamptz := '2026-12-07 10:00:00+00'; slot timestamptz; s crm_sync_schedule;
  a jsonb; n integer; e text; t timestamptz; j crm_jobs;
BEGIN
  -- the connection's own second of the hour, always after the time asked
  FOR n IN 0..200 LOOP
    t := t0 + make_interval(secs => n * 97.5);
    slot := crm_poll_slot(c, t);
    IF slot <= t OR slot > t + interval '1 hour' OR slot <> crm_poll_slot(c, slot - interval '1 second')
       OR crm_poll_slot(c, slot) <> slot + interval '1 hour' THEN RAISE EXCEPTION 'slot of %: %', t, slot; END IF;
    slot := crm_reconcile_slot(c, t);
    IF slot <= t OR slot > t + interval '7 days' OR extract(dow FROM slot) <> 0 OR extract(hour FROM slot) NOT BETWEEN 1 AND 3
       THEN RAISE EXCEPTION 'reconcile slot of %: %', t, slot; END IF;
  END LOOP;

  -- a new one gets its schedule, no job yet
  a := crm_schedule_due(t0);
  PERFORM pg_temp.eq('made', (a->>'made')::int, 1);
  PERFORM pg_temp.eq('no job yet', pg_temp.jobs(c), 0::bigint);
  SELECT * INTO s FROM crm_sync_schedule WHERE connection_id = c;
  slot := s.next_poll_at;
  PERFORM pg_temp.eq('the slot', slot, crm_poll_slot(c, t0));
  PERFORM crm_schedule_due(slot - interval '1 second');
  PERFORM pg_temp.eq('a second early', pg_temp.jobs(c), 0::bigint);
  -- at its time: one job, queued for now, with the key the connect screen uses
  a := crm_schedule_due(slot);
  PERFORM pg_temp.eq('one poll', (a->>'polls')::int, 1);
  SELECT * INTO j FROM crm_jobs WHERE payload->>'connection_id' = c::text;
  IF j.kind <> 'sync_run' OR j.dedupe_key <> 'sync_run:' || c OR j.run_after <> slot OR j.status <> 'waiting'
     OR j.payload <> jsonb_build_object('workspace_id', 'sc-a', 'connection_id', c, 'mode', 'poll', 'scheduled', true)
     THEN RAISE EXCEPTION 'the job: %', to_jsonb(j); END IF;
  PERFORM crm_schedule_due(slot + interval '1 minute');
  PERFORM pg_temp.eq('once an hour', pg_temp.jobs(c), 1::bigint);
  -- a job that was never begun stands for the next poll too
  a := crm_schedule_due(slot + interval '1 hour');
  PERFORM pg_temp.eq('it stands for it', pg_temp.jobs(c), 1::bigint);
  SELECT * INTO s FROM crm_sync_schedule WHERE connection_id = c;
  PERFORM pg_temp.eq('and the hour goes on', s.next_poll_at, slot + interval '2 hours');
  -- one that has begun does not: the poll stays due and comes when it ended
  UPDATE crm_jobs SET status = 'running', started_at = now(), locked_until = now() + interval '10 minutes' WHERE id = j.id;
  a := crm_schedule_due(slot + interval '2 hours');
  PERFORM pg_temp.eq('held', pg_temp.jobs(c), 1::bigint);
  UPDATE crm_jobs SET status = 'waiting', run_after = now() + interval '1 minute' WHERE id = j.id;
  a := crm_schedule_due(slot + interval '2 hours 1 minute');
  PERFORM pg_temp.eq('also between two calls of the chain', pg_temp.jobs(c), 1::bigint);
  PERFORM pg_temp.ends(c, 'done');
  a := crm_schedule_due(slot + interval '2 hours 2 minutes');
  PERFORM pg_temp.eq('then it comes', pg_temp.jobs(c), 2::bigint);
  SELECT * INTO s FROM crm_sync_schedule WHERE connection_id = c;
  PERFORM pg_temp.eq('its own minute again', s.next_poll_at, slot + interval '3 hours');
  PERFORM pg_temp.ends(c, 'done');

  -- five hours missed are made up once; one that comes late is not repeated a minute later
  a := crm_schedule_due(slot + interval '8 hours 55 minutes');
  PERFORM pg_temp.eq('made up', pg_temp.jobs(c), 3::bigint);
  PERFORM pg_temp.ends(c, 'done');
  FOR n IN 0..30 LOOP PERFORM crm_schedule_due(slot + interval '8 hours 55 minutes' + make_interval(mins => n)); END LOOP;
  PERFORM pg_temp.eq('once', pg_temp.jobs(c), 3::bigint);
  PERFORM crm_schedule_due(slot + interval '10 hours');
  PERFORM pg_temp.eq('then hourly', pg_temp.jobs(c), 4::bigint);

  -- back-off and what is shown: 1, 2, 4, 8, 16, 24, 24 hours after a poll that failed
  t := slot + interval '10 hours';
  FOREACH n IN ARRAY ARRAY[1, 2, 4, 8, 16, 24, 24] LOOP
    PERFORM pg_temp.ends(c, 'failed', 'handler_error', 'TransportFailed: down');
    PERFORM crm_schedule_due(t + interval '1 minute');
    SELECT last_error INTO e FROM crm_connections WHERE id = c;
    PERFORM pg_temp.eq('shown', e, 'poll_failed: handler_error: TransportFailed: down');
    SELECT * INTO s FROM crm_sync_schedule WHERE connection_id = c;
    PERFORM pg_temp.eq('back-off ' || n, s.next_poll_at, t + make_interval(hours => n));
    PERFORM crm_schedule_due(s.next_poll_at - interval '1 second');
    PERFORM pg_temp.eq('not before', (SELECT count(*) FROM crm_jobs j2 WHERE j2.payload->>'connection_id' = c::text AND j2.status = 'waiting'), 0::bigint);
    t := s.next_poll_at;
    PERFORM crm_schedule_due(t);
    PERFORM pg_temp.eq('then', (SELECT count(*) FROM crm_jobs j2 WHERE j2.payload->>'connection_id' = c::text AND j2.status = 'waiting'), 1::bigint);
  END LOOP;
  PERFORM pg_temp.ends(c, 'done');
  PERFORM crm_schedule_due(t + interval '1 minute');
  SELECT * INTO s FROM crm_sync_schedule WHERE connection_id = c;
  IF s.poll_failures <> 0 OR s.poll_job_id IS NOT NULL OR s.next_poll_at <> t + interval '1 hour'
     OR (SELECT last_error FROM crm_connections WHERE id = c) IS NOT NULL THEN RAISE EXCEPTION 'well again: %', to_jsonb(s); END IF;

  -- another reason that is shown is the cause: neither written over nor taken away
  UPDATE crm_connections SET last_error = 'visibility_unknown: who may see it' WHERE id = c;
  PERFORM crm_schedule_due(t + interval '1 hour');
  PERFORM pg_temp.ends(c, 'failed', 'auth_failed', 'no');
  PERFORM crm_schedule_due(t + interval '1 hour 1 minute');
  PERFORM pg_temp.eq('kept', (SELECT last_error FROM crm_connections WHERE id = c), 'visibility_unknown: who may see it');
  t := (SELECT next_poll_at FROM crm_sync_schedule WHERE connection_id = c);
  PERFORM crm_schedule_due(t);
  PERFORM pg_temp.ends(c, 'done');
  PERFORM crm_schedule_due(t + interval '1 minute');
  PERFORM pg_temp.eq('still kept', (SELECT last_error FROM crm_connections WHERE id = c), 'visibility_unknown: who may see it');
  -- a job the disconnect ended is no failure; one that is gone (purged) neither
  t := t + interval '1 hour';
  PERFORM crm_schedule_due(t);
  PERFORM pg_temp.ends(c, 'failed', 'disconnected', 'x');
  PERFORM crm_schedule_due(t + interval '1 minute');
  PERFORM pg_temp.eq('no failure', (SELECT poll_failures FROM crm_sync_schedule WHERE connection_id = c), 0);
  PERFORM crm_schedule_due(t + interval '1 hour');
  DELETE FROM crm_jobs WHERE payload->>'connection_id' = c::text;
  PERFORM crm_schedule_due(t + interval '1 hour 1 minute');
  IF EXISTS (SELECT 1 FROM crm_sync_schedule WHERE connection_id = c AND (poll_job_id IS NOT NULL OR poll_failures > 0))
     THEN RAISE EXCEPTION 'a purged job'; END IF;
END $$;

-- who is left alone, and who comes when that ends
DO $$
DECLARE
  c uuid := (SELECT connection_id FROM crm_sync_schedule); t timestamptz; w text; k uuid; j uuid; n bigint;
BEGIN
  DELETE FROM crm_jobs;
  t := (SELECT next_poll_at FROM crm_sync_schedule WHERE connection_id = c);
  FOREACH w IN ARRAY ARRAY['paused', 'needs_reconnect', 'disconnected', 'unregister', 'budget_push', 'budget_run', 'budget_other_org',
                           'first_import', 'other_mode'] LOOP
    DELETE FROM crm_jobs;
    UPDATE crm_sync_schedule SET poll_job_id = NULL, next_poll_at = t WHERE connection_id = c;
    UPDATE crm_connections SET status = 'active', paused = false, disconnected_at = NULL WHERE id = c;
    IF w = 'paused' THEN UPDATE crm_connections SET paused = true WHERE id = c;
    ELSIF w IN ('needs_reconnect', 'disconnected') THEN UPDATE crm_connections SET status = w WHERE id = c;
    ELSIF w = 'unregister' THEN
      PERFORM crm_enqueue_job('sc-a', 'webhook_process', jsonb_build_object('connection_id', c, 'source', 'crm_connect', 'action', 'unregister'), 'webhook_process:u', t + interval '1 hour');
    ELSIF w = 'budget_push' THEN
      PERFORM crm_enqueue_job('sc-a', 'sync_push', jsonb_build_object('connection_id', c), 'sync_push:' || c, t + interval '9 hours');
      UPDATE crm_jobs SET result = '{"waiting_for": "budget"}';
    ELSIF w = 'budget_run' THEN
      PERFORM crm_enqueue_job('sc-a', 'sync_run', jsonb_build_object('connection_id', c, 'mode', 'poll'), 'sync_run:' || c, t + interval '9 hours');
      UPDATE crm_jobs SET result = '{"waiting_for": "budget"}', started_at = now();
    ELSIF w = 'budget_other_org' THEN   -- another workspace's budget is not ours
      PERFORM crm_enqueue_job('sc-b', 'sync_push', jsonb_build_object('connection_id', gen_random_uuid()), 'sync_push:other', t + interval '9 hours');
      UPDATE crm_jobs SET result = '{"waiting_for": "budget"}';
    ELSIF w = 'first_import' THEN       -- an import of the admin's that waits reads all: it stands for the poll
      PERFORM crm_enqueue_job('sc-a', 'sync_run', jsonb_build_object('connection_id', c, 'mode', 'first_import'), 'sync_run:' || c, t);
    ELSE                                -- a full read somebody queued under the poll's key does not
      PERFORM crm_enqueue_job('sc-a', 'sync_run', jsonb_build_object('connection_id', c, 'mode', 'reconcile', 'objects', '["deal"]'::jsonb), 'sync_run:' || c, t);
    END IF;
    PERFORM crm_schedule_due(t + interval '1 minute');
    n := (SELECT count(*) FROM crm_jobs WHERE kind = 'sync_run' AND payload->>'connection_id' = c::text AND payload ? 'scheduled');
    IF w = 'budget_other_org' THEN
      PERFORM pg_temp.eq(w, n, 1::bigint);
    ELSE
      PERFORM pg_temp.eq(w, n, 0::bigint);
      PERFORM pg_temp.eq(w || ': its time', (SELECT next_poll_at FROM crm_sync_schedule WHERE connection_id = c) > t + interval '1 minute', w = 'first_import');
      -- the cause ends (a budget raised by the admin wakes the job: its time is now): the poll comes the next minute
      UPDATE crm_connections SET status = 'active', paused = false, disconnected_at = NULL WHERE id = c;
      IF w = 'budget_push' THEN UPDATE crm_jobs SET run_after = t; ELSE UPDATE crm_jobs SET status = 'done', finished_at = now(); END IF;
      PERFORM crm_schedule_due(t + interval '2 minutes');
      n := (SELECT count(*) FROM crm_jobs WHERE kind = 'sync_run' AND payload->>'connection_id' = c::text AND payload ? 'scheduled');
      PERFORM pg_temp.eq(w || ': afterwards', n, CASE WHEN w = 'first_import' THEN 0 ELSE 1 END::bigint);
    END IF;
  END LOOP;
  -- not imported, no CRM, another provider
  DELETE FROM crm_jobs;
  k := pg_temp.conn('sc-b', 'acme_crm', false);
  INSERT INTO crm_connections (organization_id, provider, status) VALUES ('sc-b', 'csv', 'active') RETURNING id INTO j;
  INSERT INTO crm_sync_runs (organization_id, connection_id, mode, status) VALUES ('sc-b', j, 'first_import', 'done');
  PERFORM crm_schedule_due(t + interval '3 hours');
  IF EXISTS (SELECT 1 FROM crm_sync_schedule WHERE connection_id IN (j, k)) THEN RAISE EXCEPTION 'a file or an unfinished import is scheduled'; END IF;
  -- one connection's fault stops no other: its key is held by another workspace
  UPDATE crm_sync_runs SET status = 'done' WHERE connection_id = k;
  DELETE FROM crm_jobs;
  PERFORM crm_schedule_due(t + interval '3 hours');
  PERFORM crm_enqueue_job('sc-b', 'sync_push', '{}'::jsonb, 'sync_run:' || c, t);
  UPDATE crm_jobs SET payload = jsonb_build_object('mode', 'poll');
  UPDATE crm_sync_schedule SET next_poll_at = t, poll_job_id = NULL;
  SET LOCAL client_min_messages = error;
  IF (crm_schedule_due(t + interval '1 minute')->>'faults')::int <> 1 THEN RAISE EXCEPTION 'the fault'; END IF;
  RESET client_min_messages;
  PERFORM pg_temp.eq('the other', pg_temp.jobs(k), 1::bigint);
  PERFORM pg_temp.eq('the faulty one stays due', (SELECT next_poll_at FROM crm_sync_schedule WHERE connection_id = c), t);
END $$;

-- fairness: a workspace gets p_max_per_org a call; the limit takes the one that waits longest
DO $$
DECLARE
  t timestamptz := '2026-12-08 10:00+00'; n integer;
BEGIN
  DELETE FROM crm_jobs; DELETE FROM crm_connections;
  PERFORM pg_temp.conn('sc-a', p) FROM unnest(ARRAY['acme_crm', 'zed_crm', 'yot_crm']) p;
  PERFORM pg_temp.conn('sc-b', 'acme_crm');
  PERFORM crm_schedule_due(t);
  UPDATE crm_sync_schedule SET next_poll_at = t - interval '1 hour';
  UPDATE crm_sync_schedule SET next_poll_at = t - interval '1 minute' WHERE organization_id = 'sc-b';
  PERFORM crm_schedule_due(t, 200, 2);
  SELECT count(*) INTO n FROM crm_jobs WHERE organization_id = 'sc-a';
  PERFORM pg_temp.eq('of one workspace', n, 2);
  PERFORM pg_temp.eq('the other', (SELECT count(*) FROM crm_jobs WHERE organization_id = 'sc-b'), 1::bigint);
  PERFORM crm_schedule_due(t + interval '1 minute', 200, 2);
  PERFORM pg_temp.eq('the third a minute later', (SELECT count(*) FROM crm_jobs WHERE organization_id = 'sc-a'), 3::bigint);
  DELETE FROM crm_jobs;
  UPDATE crm_sync_schedule SET poll_job_id = NULL, next_poll_at = t;
  UPDATE crm_sync_schedule SET next_poll_at = t - interval '2 minutes' WHERE organization_id = 'sc-b';
  PERFORM crm_schedule_due(t, 1);
  PERFORM pg_temp.eq('the limit', (SELECT string_agg(organization_id, ',') FROM crm_jobs), 'sc-b');
END $$;

-- the weekly reconcile: at its own time, in the night, with a key of its own
DO $$
DECLARE
  t timestamptz; c uuid := (SELECT connection_id FROM crm_sync_schedule WHERE organization_id = 'sc-b'); s crm_sync_schedule; a jsonb;
BEGIN
  DELETE FROM crm_jobs;
  t := (SELECT next_reconcile_at FROM crm_sync_schedule WHERE connection_id = c);
  IF extract(dow FROM t) <> 0 OR extract(hour FROM t) NOT BETWEEN 1 AND 3 THEN RAISE EXCEPTION 'not a Sunday night: %', t; END IF;
  UPDATE crm_sync_schedule SET next_poll_at = t - interval '1 minute' WHERE connection_id = c;
  UPDATE crm_sync_schedule SET next_poll_at = t + interval '30 days', next_reconcile_at = t + interval '30 days' WHERE connection_id <> c;
  a := crm_schedule_due(t);
  IF a->>'polls' <> '1' OR a->>'reconciles' <> '1' OR pg_temp.jobs(c, 'reconcile') <> 1 OR pg_temp.jobs(c) <> 1
     THEN RAISE EXCEPTION 'one hides the other: %', a; END IF;
  SELECT * INTO s FROM crm_sync_schedule WHERE connection_id = c;
  PERFORM pg_temp.eq('a week on', s.next_reconcile_at, t + interval '7 days');
  -- it failed: tried the next night, not by day, and shown
  UPDATE crm_jobs SET status = 'failed', started_at = now(), finished_at = now(), error_code = 'handler_error' WHERE payload->>'mode' = 'reconcile';
  UPDATE crm_jobs SET status = 'done', started_at = now(), finished_at = now() WHERE payload->>'mode' = 'poll';
  PERFORM crm_schedule_due(t + interval '1 minute');
  PERFORM pg_temp.eq('shown', (SELECT last_error FROM crm_connections WHERE id = c), 'reconcile_failed: handler_error');
  UPDATE crm_sync_schedule SET next_poll_at = t + interval '30 days' WHERE connection_id = c;
  PERFORM crm_schedule_due(date_trunc('day', t) + interval '1 day 0 hours 59 minutes');
  PERFORM pg_temp.eq('not yet', pg_temp.jobs(c, 'reconcile'), 1::bigint);
  PERFORM crm_schedule_due(date_trunc('day', t) + interval '1 day 4 hours');
  PERFORM pg_temp.eq('the next night', pg_temp.jobs(c, 'reconcile'), 2::bigint);
  UPDATE crm_jobs SET status = 'done', started_at = now(), finished_at = now() WHERE status = 'waiting';
  PERFORM crm_schedule_due(date_trunc('day', t) + interval '1 day 5 hours');
  PERFORM pg_temp.eq('well', (SELECT last_error FROM crm_connections WHERE id = c), NULL::text);
  UPDATE crm_sync_schedule SET next_reconcile_at = t + interval '1 day 10 hours' WHERE connection_id = c;
  PERFORM crm_schedule_due(date_trunc('day', t) + interval '1 day 14 hours');
  PERFORM pg_temp.eq('never by day', pg_temp.jobs(c, 'reconcile'), 2::bigint);
END $$;

-- the id list of a reconcile
DO $$
DECLARE
  o text := 'sc-b'; c uuid := (SELECT connection_id FROM crm_sync_schedule WHERE organization_id = 'sc-b'); run uuid; a jsonb; n integer; nth integer := 0;
BEGIN
  INSERT INTO crm_external_ids (organization_id, connection_id, object, sellton_id, remote_id, created_at)
  SELECT o, c, 'person', gen_random_uuid(), 'p' || i, now() - interval '1 day' FROM generate_series(1, 100) i;
  INSERT INTO crm_sync_runs (organization_id, connection_id, mode, objects, started_at) VALUES (o, c, 'reconcile', '{person}', now() - interval '1 hour') RETURNING id INTO run;
  PERFORM pg_temp.eq('seen', crm_reconcile_page(o, c, run, 'person', ARRAY(SELECT 'p' || i FROM generate_series(1, 60) i)), 60);
  PERFORM pg_temp.eq('a page read twice', crm_reconcile_page(o, c, run, 'person', ARRAY(SELECT 'p' || i FROM generate_series(50, 98) i)), 38);
  IF EXISTS (SELECT 1 FROM crm_sync_records WHERE run_id = run) THEN RAISE EXCEPTION 'staged'; END IF;
  -- p99 was read by a poll since the run began; p100 is gone
  UPDATE crm_external_ids SET remote_read_at = now() WHERE connection_id = c AND remote_id = 'p99';
  a := crm_reconcile_end(o, c, run, 'person', 0.02);
  PERFORM pg_temp.eq('gone', a, '{"linked": 100, "missing": 1, "marked": 1, "stopped": false, "remote_ids": [], "more": false}'::jsonb);
  PERFORM pg_temp.eq('the one', (SELECT string_agg(remote_id, ',') FROM crm_external_ids WHERE connection_id = c AND remote_deleted_at IS NOT NULL), 'p100');
  PERFORM pg_temp.eq('listed', (SELECT count(*) FROM crm_sync_issues WHERE connection_id = c AND kind = 'remote_deleted'), 1::bigint);
  -- a worker that died after the end asks again, with its last page only: the list is still whole
  PERFORM crm_reconcile_page(o, c, run, 'person', ARRAY['p98']);
  PERFORM pg_temp.eq('the same end again', crm_reconcile_end(o, c, run, 'person', 0.02)->>'missing', '0');
  -- it goes with its run, a day after that ended
  PERFORM purge_crm_remote_fields(now() + interval '2 days');
  IF NOT EXISTS (SELECT 1 FROM crm_reconcile_seen) THEN RAISE EXCEPTION 'the list of a run that goes on'; END IF;
  -- private there now: the sign-in may not be shown it, so its absence says nothing (and it is no part of the 2%)
  UPDATE crm_external_ids SET private_remote_at = now() WHERE connection_id = c AND remote_id IN ('p1', 'p2', 'p3', 'p4');
  DELETE FROM crm_reconcile_seen;
  PERFORM crm_reconcile_page(o, c, run, 'person', ARRAY(SELECT 'p' || i FROM generate_series(5, 99) i));
  a := crm_reconcile_end(o, c, run, 'person', 0.02);
  PERFORM pg_temp.eq('private ones are left out', a, '{"linked": 95, "missing": 0, "marked": 0, "stopped": false, "remote_ids": []}'::jsonb);
  UPDATE crm_external_ids SET private_remote_at = NULL WHERE connection_id = c;
  -- more than 2%: nothing is marked; one line, with the newest numbers; an end that is well closes it
  UPDATE crm_external_ids SET remote_read_at = NULL WHERE connection_id = c;
  FOREACH n IN ARRAY ARRAY[90, 95] LOOP
    DELETE FROM crm_reconcile_seen;
    PERFORM crm_reconcile_page(o, c, run, 'person', ARRAY(SELECT 'p' || i FROM generate_series(1, n) i));
    a := crm_reconcile_end(o, c, run, 'person', 0.02);
    IF NOT (a->>'stopped')::boolean OR (a->>'marked')::int <> 0 THEN RAISE EXCEPTION 'not stopped: %', a; END IF;
  END LOOP;
  PERFORM pg_temp.eq('one line', (SELECT string_agg(reason, '|') FROM crm_sync_issues WHERE connection_id = c AND kind = 'reconcile_stopped'), 'missing=4 linked=99');
  PERFORM crm_reconcile_page(o, c, run, 'person', ARRAY(SELECT 'p' || i FROM generate_series(1, 98) i));
  a := crm_reconcile_end(o, c, run, 'person', 0.02);
  PERFORM pg_temp.eq('well', (a->>'marked')::int, 1);
  PERFORM pg_temp.eq('closed', (SELECT count(*) FROM crm_sync_issues WHERE connection_id = c AND kind = 'reconcile_stopped' AND resolved_at IS NULL), 0::bigint);
  -- a list that holds nothing says nothing
  DELETE FROM crm_reconcile_seen;
  a := crm_reconcile_end(o, c, run, 'person', 0.5);
  PERFORM pg_temp.eq('an empty list', (a->>'stopped')::boolean, true);
  -- few links: one that is gone is marked, two are not; an only one with an empty list is not
  INSERT INTO crm_external_ids (organization_id, connection_id, object, sellton_id, remote_id, created_at)
  SELECT o, c, 'deal', gen_random_uuid(), 'd' || i, now() - interval '1 day' FROM generate_series(1, 4) i;
  PERFORM crm_reconcile_page(o, c, run, 'deal', ARRAY['d1', 'd2']);
  PERFORM pg_temp.eq('two of four', (crm_reconcile_end(o, c, run, 'deal')->>'stopped')::boolean, true);
  PERFORM crm_reconcile_page(o, c, run, 'deal', ARRAY['d1', 'd2', 'd3']);
  PERFORM pg_temp.eq('one of four', (crm_reconcile_end(o, c, run, 'deal')->>'marked')::int, 1);
  INSERT INTO crm_external_ids (organization_id, connection_id, object, sellton_id, remote_id, created_at) VALUES (o, c, 'company', gen_random_uuid(), 'k1', now() - interval '1 day');
  PERFORM pg_temp.eq('an only one and an empty list', (crm_reconcile_end(o, c, run, 'company')->>'stopped')::boolean, true);
  -- one that was linked since the run began is no part of it
  INSERT INTO crm_external_ids (organization_id, connection_id, object, sellton_id, remote_id, created_at) VALUES (o, c, 'company', gen_random_uuid(), 'k2', now());
  PERFORM crm_reconcile_page(o, c, run, 'company', ARRAY['k1']);
  PERFORM pg_temp.eq('made since', crm_reconcile_end(o, c, run, 'company')->>'missing', '0');
  -- in parts: each call marks so many and says whether there are more
  INSERT INTO crm_external_ids (organization_id, connection_id, object, sellton_id, remote_id, created_at)
  SELECT o, c, 'company', gen_random_uuid(), 'm' || i, now() - interval '1 day' FROM generate_series(1, 400) i;
  PERFORM crm_reconcile_page(o, c, run, 'company', ARRAY(SELECT 'm' || i FROM generate_series(6, 400) i));
  FOREACH n IN ARRAY ARRAY[2, 2, 1, 0] LOOP
    a := crm_reconcile_end(o, c, run, 'company', 0.02, 1, 2);
    PERFORM pg_temp.eq('a part', (a->>'marked') || COALESCE(a->>'more', 'false'), n || CASE WHEN n = 2 THEN 'true' ELSE 'false' END);
  END LOOP;
  -- notes: named when two lists in a row have missed it, not marked, no line for each; without a floor: one of three stops it
  INSERT INTO crm_external_ids (organization_id, connection_id, object, sellton_id, remote_id, created_at)
  SELECT o, c, 'note', gen_random_uuid(), 'n' || i, now() - interval '1 day' FROM generate_series(1, 3) i;
  PERFORM crm_reconcile_page(o, c, run, 'note', ARRAY['n1', 'n2']);
  PERFORM pg_temp.eq('one of three', (crm_reconcile_end(o, c, run, 'note')->>'stopped')::boolean, true);
  DELETE FROM crm_sync_issues WHERE connection_id = c AND object = 'note';
  INSERT INTO crm_external_ids (organization_id, connection_id, object, sellton_id, remote_id, created_at)
  SELECT o, c, 'note', gen_random_uuid(), 'n' || i, now() - interval '1 day' FROM generate_series(4, 100) i;
  PERFORM crm_reconcile_page(o, c, run, 'note', ARRAY(SELECT 'n' || i FROM generate_series(1, 99) i));
  FOR n IN 1..2 LOOP   -- the same list asked again is one list
    a := crm_reconcile_end(o, c, run, 'note');
    PERFORM pg_temp.eq('missed once', a, '{"linked": 100, "missing": 1, "marked": 0, "stopped": false, "remote_ids": []}'::jsonb);
  END LOOP;
  FOREACH n IN ARRAY ARRAY[100, 99, 99] LOOP   -- held by the next: not missed; then twice in a row
    UPDATE crm_sync_runs SET status = 'done', finished_at = now() WHERE id = run;
    INSERT INTO crm_sync_runs (organization_id, connection_id, mode, objects, started_at) VALUES (o, c, 'reconcile', '{note}', now() - interval '1 hour') RETURNING id INTO run;
    PERFORM crm_reconcile_page(o, c, run, 'note', ARRAY(SELECT 'n' || i FROM generate_series(1, n) i));
    a := crm_reconcile_end(o, c, run, 'note');
    nth := nth + 1;
    PERFORM pg_temp.eq('week ' || nth, a->'remote_ids', CASE WHEN nth = 3 THEN '["n100"]'::jsonb ELSE '[]'::jsonb END);
  END LOOP;
  IF EXISTS (SELECT 1 FROM crm_external_ids WHERE connection_id = c AND object = 'note' AND remote_deleted_at IS NOT NULL)
     OR EXISTS (SELECT 1 FROM crm_sync_issues WHERE connection_id = c AND object = 'note') THEN RAISE EXCEPTION 'marked'; END IF;
  UPDATE crm_sync_runs SET status = 'done', finished_at = now() WHERE id = run;
  PERFORM purge_crm_remote_fields(now() + interval '23 hours');
  IF NOT EXISTS (SELECT 1 FROM crm_reconcile_seen) THEN RAISE EXCEPTION 'too early'; END IF;
  nth := (SELECT count(*) FROM crm_reconcile_seen);
  PERFORM purge_crm_remote_fields(now() + interval '25 hours', 7);
  PERFORM pg_temp.eq('in parts', (SELECT count(*)::int FROM crm_reconcile_seen), nth - 7);
  PERFORM purge_crm_remote_fields(now() + interval '25 hours');
  IF EXISTS (SELECT 1 FROM crm_reconcile_seen) THEN RAISE EXCEPTION 'the list stays'; END IF;
  -- another workspace, another run
  FOREACH n IN ARRAY ARRAY[1, 2] LOOP
    BEGIN
      PERFORM crm_reconcile_page(CASE n WHEN 1 THEN 'sc-a' ELSE o END, c, CASE n WHEN 1 THEN run ELSE gen_random_uuid() END, 'person', ARRAY['x']);
      RAISE EXCEPTION 'taken';
    EXCEPTION WHEN no_data_found THEN NULL; WHEN SQLSTATE 'P0002' THEN NULL;
    END;
  END LOOP;
END $$;
ROLLBACK;
