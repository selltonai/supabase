-- Disposable database only, after migration 506; this suite commits (it uses several sessions, through dblink). The third check's
-- T1: whoever opts out a contact is stored at once, whatever happens to the contacts the remote merged it with; those follow.
CREATE EXTENSION IF NOT EXISTS dblink;
INSERT INTO organization(id) VALUES ('lk-a') ON CONFLICT DO NOTHING;
INSERT INTO crm_providers(provider, display_name, is_crm) VALUES ('lock_crm', 'Lock CRM', true) ON CONFLICT DO NOTHING;
CREATE TABLE lk (name text PRIMARY KEY, id uuid);
DO $$
DECLARE c crm_connections; k uuid;
BEGIN
  c := crm_connect('lk-a', 'lock_crm', '1', 'api_token', '{}', 'u');
  FOR i IN 1..400 LOOP
    INSERT INTO contacts (organization_id, name) VALUES ('lk-a', 'A' || i) RETURNING id INTO k;
    INSERT INTO lk VALUES ('A' || i, k);
    INSERT INTO crm_external_ids (organization_id, connection_id, object, sellton_id, remote_id, merged_into_remote_id, remote_deleted_at)
    VALUES ('lk-a', c.id, 'person', k, 'a' || i, 'b' || i, now());
    INSERT INTO contacts (organization_id, name) VALUES ('lk-a', 'B' || i) RETURNING id INTO k;
    INSERT INTO lk VALUES ('B' || i, k);
    INSERT INTO crm_external_ids (organization_id, connection_id, object, sellton_id, remote_id) VALUES ('lk-a', c.id, 'person', k, 'b' || i);
  END LOOP;
END $$;
CREATE FUNCTION lk_connect(p_name text) RETURNS void LANGUAGE sql AS $$
  SELECT dblink_connect(p_name, format('host=%s dbname=%s user=%s', split_part(current_setting('unix_socket_directories'), ',', 1),
                                       current_database(), current_user))::text;
$$;
CREATE FUNCTION lk_id(p_name text) RETURNS uuid LANGUAGE sql STABLE AS $$ SELECT id FROM lk WHERE name = p_name $$;

-- a twin that somebody holds for long: the write does not wait for it and is stored; the twin follows when it is free
SELECT lk_connect('holder'), lk_connect('writer');
SELECT dblink_exec('holder', 'BEGIN');
SELECT dblink_exec('holder', format('UPDATE contacts SET name = name WHERE id = %L', lk_id('B1')));
SELECT dblink_exec('writer', $q$SET statement_timeout = '1s'$q$);
DO $$
DECLARE t0 timestamptz := clock_timestamp(); ms numeric;
BEGIN
  PERFORM dblink_exec('writer', format('UPDATE contacts SET do_not_contact = true, unsubscribed_at = now() WHERE id = %L', lk_id('A1')));
  ms := extract(epoch FROM clock_timestamp() - t0) * 1000;
  IF ms > 500 OR NOT (SELECT do_not_contact FROM contacts WHERE id = lk_id('A1')) THEN RAISE EXCEPTION 'the write waited % ms', ms; END IF;
END $$;
CALL crm_carry_opt_outs();
DO $$
DECLARE n integer;
BEGIN
  SELECT count(*) INTO n FROM crm_opt_out_notes WHERE done_at IS NULL AND tries = 1 AND error_code = '55P03';
  IF n <> 2 OR (SELECT do_not_contact FROM contacts WHERE id = lk_id('B1')) THEN RAISE EXCEPTION 'locked: %', n; END IF;
END $$;
SELECT dblink_exec('holder', 'COMMIT');
UPDATE crm_opt_out_notes SET run_after = now() WHERE done_at IS NULL;   -- half a minute later
CALL crm_carry_opt_outs();
DO $$
BEGIN
  IF EXISTS (SELECT 1 FROM crm_opt_out_notes WHERE done_at IS NULL)
     OR NOT (SELECT do_not_contact AND unsubscribed_at IS NOT NULL FROM contacts WHERE id = lk_id('B1')) THEN RAISE EXCEPTION 'the twin did not follow'; END IF;
END $$;

-- both contacts of a person opted out at once, in either order, 50 times, while the notes are carried: no deadlock, all stored
SELECT lk_connect('carrier');
DO $$
DECLARE bad integer := 0; n integer; r record;
BEGIN
  FOR i IN 2..51 LOOP
    PERFORM dblink_send_query('holder', format('BEGIN; UPDATE contacts SET do_not_contact = true WHERE id = %L; SELECT pg_sleep(0.01); UPDATE contacts SET unsubscribed_at = now() WHERE id = %L; COMMIT', lk_id('A' || i), lk_id('A' || i)));
    PERFORM dblink_send_query('writer', format('BEGIN; UPDATE contacts SET unsubscribed_at = now() WHERE id = %L; SELECT pg_sleep(0.01); UPDATE contacts SET do_not_contact = true WHERE id = %L; COMMIT', lk_id('B' || i), lk_id('B' || i)));
    PERFORM dblink_send_query('carrier', 'SELECT crm_carry_opt_out_note(id) FROM crm_opt_out_notes WHERE done_at IS NULL ORDER BY id LIMIT 4');
    FOR r IN SELECT unnest(ARRAY['holder', 'writer', 'carrier']) AS s LOOP
      WHILE dblink_is_busy(r.s) = 1 LOOP PERFORM pg_sleep(0.002); END LOOP;
      BEGIN
        LOOP
          EXIT WHEN NOT EXISTS (SELECT 1 FROM dblink_get_result(r.s, false) AS x(v text));
        END LOOP;
      EXCEPTION WHEN OTHERS THEN NULL;
      END;
      IF dblink_error_message(r.s) <> 'OK' AND r.s <> 'carrier' THEN bad := bad + 1; END IF;
      PERFORM * FROM dblink_get_result(r.s, false) AS x(v text);
      PERFORM * FROM dblink_get_result(r.s, false) AS x(v text);
    END LOOP;
  END LOOP;
  SELECT count(*) INTO n FROM contacts c JOIN lk ON lk.id = c.id WHERE substr(lk.name, 2)::int BETWEEN 2 AND 51 AND c.do_not_contact AND c.unsubscribed_at IS NOT NULL;
  RAISE NOTICE 'T1: 50 rounds at once: % of 100 own writes stored, % faults', n, bad;
  IF n <> 100 THEN RAISE EXCEPTION 'own writes: % of 100, % faults', n, bad; END IF;
END $$;
SELECT dblink_disconnect('holder'), dblink_disconnect('writer'), dblink_disconnect('carrier');
UPDATE crm_opt_out_notes SET run_after = now() WHERE done_at IS NULL;
CALL crm_carry_opt_outs(5000, 50);
DO $$
DECLARE n integer;
BEGIN
  SELECT count(*) INTO n FROM crm_opt_out_notes WHERE done_at IS NULL;
  IF n <> 0 THEN RAISE EXCEPTION 'notes left: %', n; END IF;
END $$;

-- an opt-out that is written while the two are merged: its trigger sees no merge, the merge no flag; a minute later it is seen (F3)
SELECT lk_connect('holder');
DO $$
DECLARE c uuid := (SELECT id FROM crm_connections WHERE organization_id = 'lk-a'); k uuid;
BEGIN
  FOR i IN 1..2 LOOP
    INSERT INTO contacts (organization_id, name) VALUES ('lk-a', 'R' || i) RETURNING id INTO k;
    INSERT INTO lk VALUES ('R' || i, k);
    INSERT INTO crm_external_ids (organization_id, connection_id, object, sellton_id, remote_id) VALUES ('lk-a', c, 'person', k, 'r' || i);
  END LOOP;
END $$;
SELECT dblink_exec('holder', 'BEGIN');
SELECT dblink_exec('holder', format('UPDATE contacts SET do_not_contact = true WHERE id = %L', lk_id('R1')));
SELECT crm_move_link('lk-a', (SELECT id FROM crm_connections WHERE organization_id = 'lk-a'), NULL, 'person', 'r1', 'r2');
SELECT dblink_exec('holder', 'COMMIT');
CALL crm_carry_opt_outs();
DO $$
BEGIN
  IF (SELECT do_not_contact FROM contacts WHERE id = lk_id('R2')) OR (SELECT count(*) FROM crm_opt_out_notes WHERE done_at IS NULL AND flag = 'check') <> 2 THEN RAISE EXCEPTION 'before the minute'; END IF;
END $$;
UPDATE crm_opt_out_notes SET run_after = now() WHERE done_at IS NULL;   -- a minute later
CALL crm_carry_opt_outs();
DO $$
BEGIN
  IF NOT (SELECT do_not_contact FROM contacts WHERE id = lk_id('R2')) OR EXISTS (SELECT 1 FROM crm_opt_out_notes WHERE done_at IS NULL) THEN RAISE EXCEPTION 'the race was lost'; END IF;
END $$;
-- noted since by its own trigger and cleared by a person on the other one: the look finds nothing to add
UPDATE contacts SET do_not_contact = false WHERE id IN (lk_id('R1'), lk_id('R2'));
INSERT INTO crm_opt_out_notes (organization_id, contact_id, flag, targets) VALUES ('lk-a', lk_id('R1'), 'check', ARRAY[lk_id('R2')]);
UPDATE contacts SET do_not_contact = true WHERE id = lk_id('R1');
SELECT crm_carry_opt_out_note(id) FROM crm_opt_out_notes WHERE done_at IS NULL AND flag = 'do_not_contact';
UPDATE contacts SET do_not_contact = false WHERE id = lk_id('R2');
CALL crm_carry_opt_outs();
DO $$
BEGIN
  IF (SELECT do_not_contact FROM contacts WHERE id = lk_id('R2')) OR EXISTS (SELECT 1 FROM crm_opt_out_notes WHERE done_at IS NULL) THEN RAISE EXCEPTION 'set again by a look'; END IF;
END $$;

-- a note that fails altogether stops no other one, waits longer each time and is never lost (F5)
CREATE FUNCTION lk_bad() RETURNS trigger LANGUAGE plpgsql AS $$ BEGIN RAISE EXCEPTION 'bad note'; END $$;
DO $$
BEGIN
  UPDATE contacts SET do_not_contact = true WHERE id IN (lk_id('A52'), lk_id('A53'));
  EXECUTE format('CREATE TRIGGER lk_bad BEFORE UPDATE ON crm_opt_out_notes FOR EACH ROW WHEN (NEW.contact_id = %L AND NEW.result = ''carried'') EXECUTE FUNCTION lk_bad()', lk_id('A52'));
END $$;
CALL crm_carry_opt_outs();
DO $$
BEGIN
  IF NOT (SELECT do_not_contact FROM contacts WHERE id = lk_id('B53')) OR (SELECT do_not_contact FROM contacts WHERE id = lk_id('B52'))
     OR (SELECT count(*) FROM crm_opt_out_notes WHERE done_at IS NULL AND tries = 1 AND error_code = 'P0001' AND run_after > now()) <> 1 THEN RAISE EXCEPTION 'a bad note'; END IF;
END $$;
DROP TRIGGER lk_bad ON crm_opt_out_notes;
-- not even one that cannot be put back
DO $$
BEGIN
  UPDATE crm_opt_out_notes SET run_after = now() WHERE done_at IS NULL;
  UPDATE contacts SET do_not_contact = true WHERE id = lk_id('A54');
  EXECUTE format('CREATE TRIGGER lk_bad BEFORE UPDATE ON crm_opt_out_notes FOR EACH ROW WHEN (NEW.contact_id = %L) EXECUTE FUNCTION lk_bad()', lk_id('A52'));
END $$;
CALL crm_carry_opt_outs();
DROP TRIGGER lk_bad ON crm_opt_out_notes;
CALL crm_carry_opt_outs();
DO $$
BEGIN
  IF NOT (SELECT bool_and(do_not_contact) FROM contacts WHERE id IN (lk_id('B52'), lk_id('B54'))) OR EXISTS (SELECT 1 FROM crm_opt_out_notes WHERE done_at IS NULL) THEN RAISE EXCEPTION 'not carried later'; END IF;
END $$;

SELECT dblink_disconnect('holder');

-- many at once are carried within a run, and one run at a time
DO $$
BEGIN
  UPDATE contacts SET do_not_contact = true WHERE id IN (SELECT id FROM lk WHERE name LIKE 'A%' AND substr(name, 2)::int > 60);
END $$;
CALL crm_carry_opt_outs(5000, 50);
DO $$
DECLARE n integer;
BEGIN
  SELECT count(*) INTO n FROM contacts c JOIN lk ON lk.id = c.id WHERE lk.name LIKE 'B%' AND substr(lk.name, 2)::int > 60 AND c.do_not_contact;
  IF n <> 340 THEN RAISE EXCEPTION 'carried: % of 340', n; END IF;
END $$;

-- what the trigger costs: 100,000 contacts opted out, without it, with it, and 20,000 that are merged
DO $$
DECLARE t0 timestamptz; off numeric; onn numeric; merged numeric; c uuid := (SELECT id FROM crm_connections WHERE organization_id = 'lk-a');
BEGIN
  INSERT INTO contacts (organization_id, name) SELECT 'lk-a', 'C' || g FROM generate_series(1, 100000) g;
  INSERT INTO crm_external_ids (organization_id, connection_id, object, sellton_id, remote_id)
  SELECT 'lk-a', c, 'person', ct.id, ct.name FROM contacts ct WHERE ct.organization_id = 'lk-a' AND ct.name LIKE 'C%';
  ANALYZE contacts; ANALYZE crm_external_ids;
  ALTER TABLE contacts DISABLE TRIGGER trg_crm_note_opt_out;
  t0 := clock_timestamp();
  UPDATE contacts SET do_not_contact = true WHERE organization_id = 'lk-a' AND name LIKE 'C%';
  off := extract(epoch FROM clock_timestamp() - t0) * 1000;
  ALTER TABLE contacts ENABLE TRIGGER trg_crm_note_opt_out;
  UPDATE contacts SET do_not_contact = false WHERE organization_id = 'lk-a' AND name LIKE 'C%';
  t0 := clock_timestamp();
  UPDATE contacts SET do_not_contact = true WHERE organization_id = 'lk-a' AND name LIKE 'C%';
  onn := extract(epoch FROM clock_timestamp() - t0) * 1000;
  UPDATE contacts SET do_not_contact = false WHERE organization_id = 'lk-a' AND name LIKE 'C%';
  UPDATE crm_external_ids SET merged_into_remote_id = 'C' || (substr(remote_id, 2)::int + 1), remote_deleted_at = now()
   WHERE connection_id = c AND remote_id ~ '^C[0-9]+$' AND substr(remote_id, 2)::int <= 20000 AND substr(remote_id, 2)::int % 2 = 1;
  t0 := clock_timestamp();
  UPDATE contacts SET do_not_contact = true WHERE id IN (SELECT sellton_id FROM crm_external_ids WHERE connection_id = c AND remote_id ~ '^C[0-9]+$'
    AND substr(remote_id, 2)::int <= 20000);
  merged := extract(epoch FROM clock_timestamp() - t0) * 1000;
  RAISE NOTICE 'T1: 100,000 flag updates: % ms without the trigger, % ms with it; 20,000 merged ones: % ms', round(off), round(onn), round(merged);
  t0 := clock_timestamp();
  UPDATE contacts SET headline = 'x' WHERE organization_id = 'lk-a' AND name LIKE 'C%';
  RAISE NOTICE 'T1: 100,000 updates of another field: % ms', round(extract(epoch FROM clock_timestamp() - t0) * 1000);
  IF onn > off + 10000 THEN RAISE EXCEPTION 'the trigger costs % ms over % ms', onn - off, off; END IF;
END $$;
