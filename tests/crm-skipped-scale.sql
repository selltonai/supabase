-- Disposable database only, after migration 507. Everything is rolled back. The numbers of the third check (K1):
-- crm_skipped_to_retry with 200, 1,000 and 5,000 skipped records of 30 tries each, each under a second, beside 200,000 rows that
-- were never skipped.
BEGIN;
INSERT INTO organization(id) VALUES ('sk-a') ON CONFLICT DO NOTHING;
INSERT INTO crm_providers(provider, display_name, is_crm) VALUES ('scale_crm', 'Scale CRM', true);
DO $$
DECLARE
  c crm_connections; v_run uuid; t0 timestamptz; ms numeric; n integer; v_size integer; v_object text;
BEGIN
  c := crm_connect('sk-a', 'scale_crm', '1', 'api_token', '{}', 'u');
  INSERT INTO crm_sync_runs (organization_id, connection_id, mode, objects) VALUES ('sk-a', c.id, 'poll', '{deal}') RETURNING id INTO v_run;
  INSERT INTO crm_sync_records (organization_id, connection_id, run_id, object, remote_id, raw_hash, payload, resolved_at, outcome)
  SELECT 'sk-a', c.id, v_run, 'person', 'f' || g, 'h', '{}', now(), 'unchanged' FROM generate_series(1, 200000) g;
  FOREACH v_size IN ARRAY ARRAY[200, 1000, 5000] LOOP
    v_object := CASE v_size WHEN 200 THEN 'offer' WHEN 1000 THEN 'company' ELSE 'person' END;
    INSERT INTO crm_sync_records (organization_id, connection_id, run_id, object, remote_id, raw_hash, skip_tries, payload, resolved_at, outcome, skip_reason, created_at)
    SELECT 'sk-a', c.id, v_run, v_object, 's' || r, 'h', t, '{"deal_remote_id":"1"}', now(), 'skipped', 'company_not_found', now() - interval '40 days' + make_interval(days => t)
      FROM generate_series(0, 29) t, generate_series(1, v_size) r;
    ANALYZE crm_sync_records;
    t0 := clock_timestamp();
    SELECT count(*) INTO n FROM crm_skipped_to_retry('sk-a', c.id, v_object, 1000);
    ms := extract(epoch FROM clock_timestamp() - t0) * 1000;
    RAISE NOTICE 'K1: % records x 30 tries: % due in % ms', v_size, n, round(ms);
    IF n <> LEAST(v_size, 1000) OR ms > 1000 THEN RAISE EXCEPTION 'K1: % x 30: % rows in % ms', v_size, n, ms; END IF;
  END LOOP;
END $$;
ROLLBACK;
