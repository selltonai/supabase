-- Disposable database only, after migration 508; this suite commits (it uses several sessions, through dblink). What the check on
-- contacts costs, with 100,000 contacts and 50,000 remembered addresses; that a write waits for nobody; the minute's look.
CREATE EXTENSION IF NOT EXISTS dblink;
INSERT INTO organization(id) VALUES ('os-a') ON CONFLICT DO NOTHING;
CREATE TABLE os_ms (what text, without numeric, with_check numeric);
CREATE FUNCTION os_fill(p_prefix text) RETURNS void LANGUAGE sql AS $$
  INSERT INTO contacts (organization_id, name, email) SELECT 'os-a', p_prefix || g, p_prefix || g || '@scale.example' FROM generate_series(1, 100000) g;
$$;
CREATE FUNCTION os_ms(p_sql text) RETURNS numeric LANGUAGE plpgsql AS $$
DECLARE t0 timestamptz := clock_timestamp();
BEGIN
  EXECUTE p_sql;
  RETURN round(extract(epoch FROM clock_timestamp() - t0) * 1000);
END $$;
INSERT INTO crm_opt_out_addresses (organization_id, address_hash, source, at)
SELECT 'os-a', crm_opt_out_hash('os-a', 'listed' || g || '@scale.example'), 'crm', now() - interval '1 day' FROM generate_series(1, 50000) g;
ANALYZE crm_opt_out_addresses;
DO $$
DECLARE
  r record; a numeric; b numeric;
BEGIN
  -- without: no trigger and no index, as before 508
  ALTER TABLE contacts DISABLE TRIGGER trg_crm_opt_out_address_made;
  ALTER TABLE contacts DISABLE TRIGGER trg_crm_opt_out_address;
  DROP INDEX idx_contacts_opt_out_hash;
  INSERT INTO os_ms VALUES ('made', os_ms($q$SELECT os_fill('w')$q$), NULL);
END $$;
VACUUM ANALYZE contacts;
DO $$
DECLARE r record;
BEGIN
  FOR r IN SELECT * FROM (VALUES
    (1, 'another field', $q$UPDATE contacts SET headline = 'x' WHERE organization_id = 'os-a'$q$),
    (2, 'the email written as it was', $q$UPDATE contacts SET email = lower(email), headline = 'y' WHERE organization_id = 'os-a'$q$),
    (3, 'another email, not remembered', $q$UPDATE contacts SET email = 'x' || email WHERE organization_id = 'os-a'$q$),
    (4, 'Do Not Contact set', $q$UPDATE contacts SET do_not_contact = true WHERE organization_id = 'os-a'$q$),
    (5, 'Do Not Contact taken off', $q$UPDATE contacts SET do_not_contact = false WHERE organization_id = 'os-a'$q$)) AS s(n, what, q) ORDER BY n
  LOOP
    INSERT INTO os_ms VALUES (r.what, os_ms(r.q), NULL);
  END LOOP;
  DELETE FROM contacts WHERE organization_id = 'os-a';
END $$;
VACUUM FULL contacts;
CREATE INDEX idx_contacts_opt_out_hash ON contacts (crm_opt_out_hash(organization_id, email)) WHERE email <> '';
ALTER TABLE contacts ENABLE TRIGGER trg_crm_opt_out_address_made;
ALTER TABLE contacts ENABLE TRIGGER trg_crm_opt_out_address;
UPDATE os_ms SET with_check = os_ms($q$SELECT os_fill('w')$q$) WHERE what = 'made';
VACUUM ANALYZE contacts;
DO $$
DECLARE r record; m record;
BEGIN
  FOR r IN SELECT * FROM (VALUES
    (1, 'another field', $q$UPDATE contacts SET headline = 'x' WHERE organization_id = 'os-a'$q$),
    (2, 'the email written as it was', $q$UPDATE contacts SET email = lower(email), headline = 'y' WHERE organization_id = 'os-a'$q$),
    (3, 'another email, not remembered', $q$UPDATE contacts SET email = 'x' || email WHERE organization_id = 'os-a'$q$),
    (4, 'Do Not Contact set', $q$UPDATE contacts SET do_not_contact = true WHERE organization_id = 'os-a'$q$),
    (5, 'Do Not Contact taken off', $q$UPDATE contacts SET do_not_contact = false WHERE organization_id = 'os-a'$q$)) AS s(n, what, q) ORDER BY n
  LOOP
    UPDATE os_ms SET with_check = os_ms(r.q) WHERE what = r.what;
  END LOOP;
  FOR m IN SELECT * FROM os_ms LOOP
    RAISE NOTICE '100,000 contacts, %: % ms without, % ms with the check', m.what, m.without, m.with_check;
    IF m.with_check > 60000 THEN RAISE EXCEPTION 'too slow: %', m; END IF;
  END LOOP;
  -- 100,000 set at once are in the table, and taken off there too
  IF (SELECT count(*) FROM crm_opt_out_addresses WHERE source = 'sellton' AND cleared_at IS NOT NULL) <> 100000 THEN RAISE EXCEPTION 'not all were remembered and taken off'; END IF;
END $$;
DO $$
DECLARE m numeric; n integer;
BEGIN
  -- a page of 1,000 people who opted out there
  UPDATE contacts SET opt_out_cleared_at = NULL WHERE organization_id = 'os-a';
  DELETE FROM crm_opt_out_addresses WHERE source = 'sellton';
  m := os_ms($q$SELECT crm_take_opt_outs('os-a', (SELECT jsonb_agg(jsonb_build_object('emails', jsonb_build_array('xw' || g || '@scale.example'))) FROM generate_series(1, 1000) g))$q$);
  SELECT count(*) INTO n FROM contacts WHERE organization_id = 'os-a' AND do_not_contact;
  IF n <> 1000 OR m > 5000 THEN RAISE EXCEPTION 'a page: % set, % ms', n, m; END IF;
  RAISE NOTICE 'a page of 1,000 people: % ms', m;
  -- the look after a first import of 50,000
  UPDATE crm_opt_out_addresses SET at = now() WHERE organization_id = 'os-a';
  ANALYZE crm_opt_out_addresses;
  m := os_ms('SELECT crm_look_for_opt_outs()');
  RAISE NOTICE 'the look at 51,000 new addresses: % ms', m;
  IF m > 10000 THEN RAISE EXCEPTION 'the look: % ms', m; END IF;
END $$;

-- a write waits for nobody: the row of its address is held by somebody else
SELECT dblink_connect(n, format('host=%s dbname=%s user=%s', split_part(current_setting('unix_socket_directories'), ',', 1), current_database(), current_user))
  FROM unnest(ARRAY['holder', 'writer']) n;
INSERT INTO contacts (organization_id, name, email) VALUES ('os-a', 'Held', 'held@scale.example');
SELECT dblink_exec('holder', 'BEGIN');
SELECT dblink_exec('holder', $q$INSERT INTO crm_opt_out_addresses (organization_id, address_hash, source) VALUES ('os-a', crm_opt_out_hash('os-a', 'held@scale.example'), 'crm')$q$);
DO $$
DECLARE t0 timestamptz := clock_timestamp(); ms numeric;
BEGIN
  PERFORM dblink_exec('writer', $q$UPDATE contacts SET do_not_contact = true WHERE organization_id = 'os-a' AND name = 'Held'$q$);
  ms := extract(epoch FROM clock_timestamp() - t0) * 1000;
  IF ms > 500 OR NOT (SELECT do_not_contact FROM contacts WHERE name = 'Held') THEN RAISE EXCEPTION 'the write waited % ms', ms; END IF;
END $$;
SELECT dblink_exec('holder', 'COMMIT');

-- a person is made while their address is being remembered: neither sees the other, the next minute does
SELECT dblink_exec('holder', 'BEGIN');
SELECT * FROM dblink('holder', $q$SELECT crm_take_opt_outs('os-a', '[{"emails":["meanwhile@scale.example"]}]')::text$q$) AS t(answer text);
INSERT INTO contacts (organization_id, name, email) VALUES ('os-a', 'Meanwhile', 'meanwhile@scale.example');
SELECT dblink_exec('holder', 'COMMIT');
CALL crm_carry_opt_outs();
DO $$
BEGIN
  IF NOT (SELECT do_not_contact FROM contacts WHERE name = 'Meanwhile') THEN RAISE EXCEPTION 'the race was lost'; END IF;
END $$;

-- a page that names two people, and a person who sets or takes off one of them meanwhile: no deadlock and no fault, 100 times
SELECT dblink_exec('holder', $q$UPDATE contacts SET do_not_contact = false WHERE organization_id = 'os-a' AND do_not_contact$q$);
DO $$
DECLARE bad integer := 0; r record; i integer;
BEGIN
  FOR i IN 1..100 LOOP
    PERFORM dblink_send_query('holder', format($q$SELECT crm_take_opt_outs('os-a', '[{"emails":["xw%s@scale.example"]},{"emails":["xw%s@scale.example"]}]')::text$q$, i, i + 200));
    PERFORM dblink_send_query('writer', format($q$UPDATE contacts SET do_not_contact = NOT do_not_contact WHERE organization_id = 'os-a' AND email = 'xw%s@scale.example' RETURNING 'x'::text$q$, CASE WHEN i % 2 = 0 THEN i ELSE i + 200 END));
    BEGIN
      PERFORM * FROM dblink_get_result('holder') AS t(x text);
      PERFORM * FROM dblink_get_result('holder') AS t(x text);
      PERFORM * FROM dblink_get_result('writer') AS t(x text);
      PERFORM * FROM dblink_get_result('writer') AS t(x text);
    EXCEPTION WHEN OTHERS THEN bad := bad + 1; RAISE NOTICE '%', SQLERRM;
    END;
  END LOOP;
  IF bad > 0 THEN RAISE EXCEPTION 'failed % times', bad; END IF;
END $$;
SELECT dblink_disconnect('holder'), dblink_disconnect('writer');
