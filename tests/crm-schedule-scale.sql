-- Disposable database only, after 511. Rolled back. A thousand connections, a year of polls behind them: a minute's call costs
-- little, and every connection is polled once an hour, spread over it.
BEGIN;
SET LOCAL TIME ZONE 'UTC';
INSERT INTO organization(id) SELECT 'ss-' || i FROM generate_series(1, 1000) i;
INSERT INTO crm_providers (provider, display_name, is_crm) VALUES ('acme_crm', 'Acme CRM', true);
INSERT INTO crm_connections (organization_id, provider, status, auth_type) SELECT 'ss-' || i, 'acme_crm', 'active', 'api_token' FROM generate_series(1, 1000) i;
INSERT INTO crm_sync_runs (organization_id, connection_id, mode, objects, status, started_at)
SELECT c.organization_id, c.id, CASE WHEN n = 0 THEN 'first_import' ELSE 'poll' END, '{company}', 'done', now() - make_interval(hours => 500 - n)
  FROM crm_connections c CROSS JOIN generate_series(0, 200) n;
INSERT INTO crm_jobs (organization_id, kind, payload, status, dedupe_key, finished_at)
SELECT c.organization_id, 'sync_run', jsonb_build_object('connection_id', c.id, 'mode', 'poll'), 'done', 'sync_run:' || c.id, now() - make_interval(hours => n)
  FROM crm_connections c CROSS JOIN generate_series(1, 200) n;
-- every tenth waits for its budget, every fiftieth is paused
INSERT INTO crm_jobs (organization_id, kind, payload, status, dedupe_key, run_after, result)
SELECT c.organization_id, 'sync_push', jsonb_build_object('connection_id', c.id), 'waiting', 'sync_push:' || c.id, now() + interval '10 years', '{"waiting_for": "budget"}'
  FROM (SELECT *, row_number() OVER (ORDER BY organization_id) n FROM crm_connections) c WHERE n % 10 = 0;
UPDATE crm_connections c SET paused = true FROM (SELECT id, row_number() OVER (ORDER BY organization_id) n FROM crm_connections) x WHERE x.id = c.id AND x.n % 50 = 1;
ANALYZE crm_jobs; ANALYZE crm_sync_runs; ANALYZE crm_connections;

DO $$
DECLARE
  t timestamptz := '2026-12-07 10:00+00'; m integer; a jsonb; b timestamptz; ms numeric; worst numeric := 0; total numeric := 0; n integer; most integer := 0; before integer;
BEGIN
  FOR m IN 1..10 LOOP PERFORM crm_schedule_due(t); END LOOP;   -- 200 a call are met
  PERFORM 1 FROM crm_sync_schedule HAVING count(*) = 980;
  IF NOT FOUND THEN RAISE EXCEPTION 'met: %', (SELECT count(*) FROM crm_sync_schedule); END IF;
  ANALYZE crm_sync_schedule;
  FOR m IN 1..60 LOOP
    before := (SELECT count(*) FROM crm_jobs WHERE payload ? 'scheduled');
    b := clock_timestamp();
    a := crm_schedule_due(t + make_interval(mins => m));
    ms := extract(epoch FROM clock_timestamp() - b) * 1000;
    worst := GREATEST(worst, ms); total := total + ms;
    most := GREATEST(most, (a->>'polls')::int);
    -- the workers are quick
    UPDATE crm_jobs SET status = 'done', started_at = now(), finished_at = now() WHERE payload ? 'scheduled' AND status = 'waiting';
  END LOOP;
  SELECT count(*) INTO n FROM crm_jobs WHERE payload ? 'scheduled';
  RAISE NOTICE '1000 connections, 200000 jobs: % polls in an hour, at most % a minute, worst call % ms, mean % ms', n, most, round(worst), round(total / 60);
  IF n <> (SELECT count(*) FROM crm_connections c WHERE NOT c.paused AND NOT EXISTS (
        SELECT 1 FROM crm_jobs j WHERE j.payload->>'connection_id' = c.id::text AND j.result->>'waiting_for' = 'budget')) THEN RAISE EXCEPTION 'polls: %', n; END IF;
  IF EXISTS (SELECT 1 FROM crm_jobs WHERE payload ? 'scheduled' GROUP BY payload->>'connection_id' HAVING count(*) > 1) THEN RAISE EXCEPTION 'twice in an hour'; END IF;
  IF most > 45 THEN RAISE EXCEPTION 'not spread: % in one minute', most; END IF;
  IF worst > 1500 OR total / 60 > 250 THEN RAISE EXCEPTION 'too slow: worst % ms, mean % ms', worst, total / 60; END IF;
END $$;
ROLLBACK;
