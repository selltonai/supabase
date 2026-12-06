-- Disposable database only, after 511. Rolled back. The kept fields of a million records are gone within 30 days of the disconnect:
-- a call every ten minutes from the 29th day, each short.
BEGIN;
INSERT INTO organization(id) VALUES ('ts-a');
INSERT INTO crm_providers (provider, display_name, is_crm) VALUES ('acme_crm', 'Acme CRM', true);
INSERT INTO crm_connections (organization_id, provider, status, auth_type, disconnected_at) VALUES ('ts-a', 'acme_crm', 'disconnected', 'api_token', now());
INSERT INTO crm_external_ids (organization_id, connection_id, object, sellton_id, remote_id, remote_fields)
SELECT 'ts-a', c.id, 'person', gen_random_uuid(), i::text, jsonb_build_object('k', i, 'v', repeat('x', 200)) FROM crm_connections c, generate_series(1, 1000000) i;
ANALYZE crm_external_ids;
DO $$
DECLARE
  t timestamptz := now() + interval '29 days'; n integer; calls integer := 0; b timestamptz; ms numeric; worst numeric := 0; left_over bigint;
BEGIN
  IF purge_crm_remote_fields(t - interval '1 minute') <> 0 THEN RAISE EXCEPTION 'too early'; END IF;
  LOOP
    t := t + interval '10 minutes'; b := clock_timestamp();
    n := purge_crm_remote_fields(t);
    ms := extract(epoch FROM clock_timestamp() - b) * 1000; worst := GREATEST(worst, ms); calls := calls + 1;
    EXIT WHEN n = 0 OR t > now() + interval '30 days';
  END LOOP;
  SELECT count(*) INTO left_over FROM crm_external_ids WHERE remote_fields IS NOT NULL;
  RAISE NOTICE '1000000 records: % calls, worst % ms, % left at %', calls, round(worst), left_over, t - now();
  IF left_over > 0 OR t > now() + interval '30 days' THEN RAISE EXCEPTION '% left after 30 days', left_over; END IF;
  IF worst > 20000 THEN RAISE EXCEPTION 'a call takes % ms', worst; END IF;
END $$;
ROLLBACK;
