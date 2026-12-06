-- Disposable database only, after 511. Rolled back. Ten runs of two days of crm_schedule_due, a call a minute: workers that begin
-- late, end well, fail, die or wait for the budget; pauses, a sign-in that is needed, disconnects and reconnects, imports that
-- somebody starts by hand, webhooks that are taken away, a cron that stands still. Always: one open job a key, no job for a connection
-- that is not to be read. In peace afterwards: every connection is polled again within its hour and its back-off.
BEGIN;
SET LOCAL TIME ZONE 'UTC';
SET LOCAL client_min_messages = notice;
INSERT INTO organization(id) SELECT 'sr-' || i FROM generate_series(1, 4) i;
INSERT INTO crm_providers (provider, display_name, is_crm) VALUES ('acme_crm', 'Acme CRM', true), ('zed_crm', 'Zed CRM', true);

DO $$
DECLARE
  seed integer; t timestamptz; m integer; c record; j record; a jsonb; before bigint; n bigint; polls bigint := 0; gap integer; last_at timestamptz;
BEGIN
  FOR seed IN 1..10 LOOP
    PERFORM setseed(seed / 100.0);
    DELETE FROM crm_jobs; DELETE FROM crm_connections;
    INSERT INTO crm_connections (organization_id, provider, status, auth_type)
    SELECT 'sr-' || i, p, 'active', 'api_token' FROM generate_series(1, 4) i, unnest(ARRAY['acme_crm', 'zed_crm']) p;
    INSERT INTO crm_sync_runs (organization_id, connection_id, mode, status) SELECT organization_id, id, 'first_import', 'done' FROM crm_connections;
    t := '2026-12-04 00:00+00'; gap := 0;
    FOR m IN 1..2880 LOOP
      t := t + interval '1 minute';
      IF gap > 0 THEN gap := gap - 1; CONTINUE; END IF;
      IF random() < 0.001 THEN gap := (random() * 400)::integer; END IF;
      a := crm_schedule_due(t);
      IF (a->>'faults')::int > 0 THEN RAISE EXCEPTION 'seed % at %: %', seed, t, a; END IF;
      -- what was queued this minute is for a connection that may be read
      IF EXISTS (SELECT 1 FROM crm_jobs x JOIN crm_connections y ON y.id::text = x.payload->>'connection_id'
                  WHERE x.payload ? 'scheduled' AND x.run_after = t AND x.started_at IS NULL AND (y.status <> 'active' OR y.paused)) THEN RAISE EXCEPTION 'seed % at %', seed, t; END IF;
      IF random() > 0.15 THEN CONTINUE; END IF;
      -- the workers
      FOR j IN SELECT * FROM crm_jobs WHERE status IN ('waiting', 'running') AND kind = 'sync_run' ORDER BY id LOOP
        IF random() < 0.5 THEN CONTINUE; END IF;
        IF j.status = 'waiting' AND j.run_after <= t THEN
          UPDATE crm_jobs SET status = 'running', started_at = COALESCE(started_at, t), result = '{}' WHERE id = j.id;
        ELSIF j.status = 'running' THEN
          UPDATE crm_jobs SET status = CASE WHEN q.r < 0.6 THEN 'done' WHEN q.r < 0.75 THEN 'failed' ELSE 'waiting' END,
                 error_code = CASE WHEN q.r < 0.75 AND q.r >= 0.6 THEN 'handler_error' END,
                 run_after = CASE WHEN q.r >= 0.9 THEN t + interval '7 hours' ELSE t + interval '2 minutes' END,
                 result = CASE WHEN q.r >= 0.9 THEN '{"waiting_for": "budget"}'::jsonb ELSE '{}'::jsonb END, finished_at = CASE WHEN q.r < 0.75 THEN t END
            FROM (SELECT random() AS r) q WHERE id = j.id;
        END IF;
      END LOOP;
      UPDATE crm_jobs SET status = 'done', finished_at = t WHERE kind = 'webhook_process' AND random() < 0.3;
      -- the people
      FOR c IN SELECT * FROM crm_connections ORDER BY id LOOP
        IF random() < 0.97 THEN CONTINUE; END IF;
        CASE (random() * 5)::integer
          WHEN 0 THEN UPDATE crm_connections SET paused = NOT paused WHERE id = c.id;
          WHEN 1 THEN UPDATE crm_connections SET status = CASE c.status WHEN 'active' THEN 'needs_reconnect' ELSE 'active' END, disconnected_at = NULL WHERE id = c.id;
          WHEN 2 THEN
            UPDATE crm_connections SET status = 'disconnected', disconnected_at = t WHERE id = c.id;
            UPDATE crm_jobs SET status = 'failed', error_code = 'disconnected', finished_at = t WHERE payload->>'connection_id' = c.id::text AND status = 'waiting';
          WHEN 3 THEN PERFORM crm_enqueue_job(c.organization_id, 'sync_run', jsonb_build_object('connection_id', c.id, 'mode', 'first_import'), 'sync_run:' || c.id, t);
          WHEN 4 THEN PERFORM crm_enqueue_job(c.organization_id, 'webhook_process', jsonb_build_object('connection_id', c.id, 'action', 'unregister'), 'webhook_process:' || c.id, t);
          ELSE DELETE FROM crm_jobs WHERE payload->>'connection_id' = c.id::text AND status IN ('done', 'failed');
        END CASE;
      END LOOP;
    END LOOP;
    -- no job was queued for a connection that was not to be read at that moment: the next call proves it for each state there is now
    DELETE FROM crm_jobs WHERE status IN ('done', 'failed');
    n := (SELECT count(*) FROM crm_jobs);
    UPDATE crm_sync_schedule SET next_poll_at = t;
    a := crm_schedule_due(t, 1000, 1000);
    IF EXISTS (SELECT 1 FROM crm_jobs x JOIN crm_connections y ON y.id::text = x.payload->>'connection_id'
                WHERE x.payload ? 'scheduled' AND x.run_after = t AND x.started_at IS NULL AND x.payload->>'mode' = 'poll' AND (y.status <> 'active' OR y.paused))
       THEN RAISE EXCEPTION 'seed %: one that is not to be read', seed; END IF;
    IF (SELECT count(*) FROM crm_jobs) > n + (a->>'polls')::int + (a->>'reconciles')::int THEN RAISE EXCEPTION 'seed %: more jobs than polls', seed; END IF;
    -- peace
    UPDATE crm_connections SET status = 'active', paused = false, disconnected_at = NULL;
    UPDATE crm_jobs SET status = 'done', finished_at = t WHERE status IN ('waiting', 'running');
    UPDATE crm_sync_schedule SET poll_failures = 0, next_poll_at = LEAST(next_poll_at, crm_poll_slot(connection_id, t));
    DELETE FROM crm_jobs WHERE kind <> 'sync_run';
    PERFORM crm_schedule_due(t);   -- takes the ends
    UPDATE crm_jobs SET status = 'done', finished_at = t WHERE status IN ('waiting', 'running');
    DELETE FROM crm_jobs;
    UPDATE crm_sync_schedule SET poll_job_id = NULL, reconcile_job_id = NULL, next_poll_at = crm_poll_slot(connection_id, t);
    FOR m IN 1..180 LOOP
      PERFORM crm_schedule_due(t + make_interval(mins => m));
      UPDATE crm_jobs SET status = 'done', started_at = t, finished_at = t WHERE status = 'waiting';
    END LOOP;
    SELECT count(*), min(x) INTO n, before FROM (SELECT count(*) AS x FROM crm_jobs WHERE payload->>'mode' = 'poll' GROUP BY payload->>'connection_id') q;
    IF n <> 8 OR before <> 3 OR (SELECT count(*) FROM crm_jobs WHERE payload->>'mode' = 'poll') <> 24 THEN RAISE EXCEPTION 'seed %: in peace % connections, % polls', seed, n, before; END IF;
    polls := polls + 24;
  END LOOP;
  RAISE NOTICE '10 runs, % polls in peace', polls;
END $$;
ROLLBACK;
