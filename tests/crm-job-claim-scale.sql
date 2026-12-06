-- Disposable database only, after migration 507. Everything is rolled back.
-- 100,000 waiting jobs of 2,000 workspaces, 60,000 of them one workspace's one kind and older than all others: the claim
-- reads the index of the workspaces and kinds, not the jobs.
BEGIN;
SET LOCAL TIME ZONE 'UTC';
INSERT INTO organization(id) SELECT 'cs-' || lpad(i::text, 4, '0') FROM generate_series(1, 2000) i ON CONFLICT DO NOTHING;
INSERT INTO crm_jobs(organization_id, kind, dedupe_key, run_after)
SELECT 'cs-0001', 'csv_import', 'cs:big:' || i, '2026-12-01T00:00:00Z'::timestamptz + make_interval(secs => i)
  FROM generate_series(1, 60000) i;
INSERT INTO crm_jobs(organization_id, kind, dedupe_key, run_after)
SELECT 'cs-' || lpad((1 + i % 2000)::text, 4, '0'), (ARRAY['sync_run', 'sync_push', 'webhook_process', 'purge'])[1 + (i / 2000) % 4],
       'cs:' || i, '2026-12-01T18:00:00Z'::timestamptz + make_interval(secs => i)
  FROM generate_series(1, 40000) i;
ANALYZE crm_jobs;

DO $$
DECLARE
  t0 timestamptz := '2026-12-02T12:00:00Z'; t timestamptz; ms numeric; n integer; orgs integer; r record;
BEGIN
  t := clock_timestamp();
  SELECT count(*), count(DISTINCT organization_id) INTO n, orgs FROM crm_claim_jobs(t0, 600, 10, NULL);
  ms := extract(epoch FROM clock_timestamp() - t) * 1000;
  RAISE NOTICE 'first claim of 100,000 waiting: % jobs of % workspaces in % ms', n, orgs, round(ms, 1);
  IF n <> 10 OR orgs < 5 THEN RAISE EXCEPTION 'a claim of % jobs of % workspaces', n, orgs; END IF;
  IF ms > 2000 THEN RAISE EXCEPTION 'the claim took % ms', ms; END IF;
  t := clock_timestamp();
  FOR i IN 1..10 LOOP PERFORM crm_claim_jobs(t0, 600, 10, NULL, 2); END LOOP;
  RAISE NOTICE 'ten more: % ms each', round(extract(epoch FROM clock_timestamp() - t) * 100, 1);
  SELECT max(c) INTO n FROM (SELECT count(*) AS c FROM crm_jobs WHERE status = 'running' GROUP BY organization_id) x;
  IF n > 2 THEN RAISE EXCEPTION 'a workspace has % running', n; END IF;
END $$;

ROLLBACK;
