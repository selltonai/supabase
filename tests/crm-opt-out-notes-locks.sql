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
CREATE PROCEDURE lk_drain(p_calls integer DEFAULT 60) LANGUAGE plpgsql AS $$   -- minute after minute, each call a transaction
BEGIN
  FOR i IN 1..p_calls LOOP
    PERFORM crm_carry_opt_outs();
    COMMIT;
    EXIT WHEN NOT EXISTS (SELECT 1 FROM crm_opt_out_notes WHERE done_at IS NULL AND run_after <= clock_timestamp());
  END LOOP;
END $$;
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
SELECT crm_carry_opt_outs();
DO $$
DECLARE n integer;
BEGIN
  SELECT count(*) INTO n FROM crm_opt_out_notes WHERE done_at IS NULL AND tries = 1 AND error_code = '55P03';
  IF n <> 2 OR (SELECT do_not_contact FROM contacts WHERE id = lk_id('B1')) THEN RAISE EXCEPTION 'locked: %', n; END IF;
END $$;
SELECT dblink_exec('holder', 'COMMIT');
UPDATE crm_opt_out_notes SET run_after = now() WHERE done_at IS NULL;   -- half a minute later
SELECT crm_carry_opt_outs();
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
CALL lk_drain();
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
SELECT crm_carry_opt_outs();
DO $$
BEGIN
  IF (SELECT do_not_contact FROM contacts WHERE id = lk_id('R2')) OR (SELECT count(*) FROM crm_opt_out_notes WHERE done_at IS NULL AND flag = 'check') <> 2 THEN RAISE EXCEPTION 'before the minute'; END IF;
END $$;
UPDATE crm_opt_out_notes SET run_after = now() WHERE done_at IS NULL;   -- a minute later
SELECT crm_carry_opt_outs();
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
SELECT crm_carry_opt_outs();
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
SELECT crm_carry_opt_outs();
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
SELECT crm_carry_opt_outs();
DO $$ BEGIN IF NOT (SELECT do_not_contact FROM contacts WHERE id = lk_id('B54')) THEN RAISE EXCEPTION 'one that cannot be put back stopped the next one'; END IF; END $$;
DROP TRIGGER lk_bad ON crm_opt_out_notes;
SELECT crm_carry_opt_outs();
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
CALL lk_drain();
DO $$
DECLARE n integer;
BEGIN
  SELECT count(*) INTO n FROM contacts c JOIN lk ON lk.id = c.id WHERE lk.name LIKE 'B%' AND substr(lk.name, 2)::int > 60 AND c.do_not_contact;
  IF n <> 340 THEN RAISE EXCEPTION 'carried: % of 340', n; END IF;
END $$;

-- at most a hundred notes a call, in their order, whatever is asked for; what is left is the next call's
UPDATE contacts SET do_not_contact = false, unsubscribed_at = NULL WHERE organization_id = 'lk-a';
DELETE FROM crm_opt_out_notes;
DO $$
DECLARE n integer; t0 timestamptz := clock_timestamp(); ms numeric;
BEGIN
  FOR i IN 1..250 LOOP UPDATE contacts SET do_not_contact = true WHERE id = lk_id('A' || i); END LOOP;
  t0 := clock_timestamp();
  n := crm_carry_opt_outs(5000, 50);
  ms := extract(epoch FROM clock_timestamp() - t0) * 1000;
  RAISE NOTICE 'one call: % notes in % ms', n, round(ms);
  IF n <> 100 OR (SELECT count(*) FROM crm_opt_out_notes WHERE result = 'carried') <> 100
     OR (SELECT max(id) FROM crm_opt_out_notes WHERE done_at IS NOT NULL) > (SELECT min(id) FROM crm_opt_out_notes WHERE done_at IS NULL) THEN RAISE EXCEPTION 'a call: %', n; END IF;
  IF crm_carry_opt_outs(7) <> 7 OR crm_carry_opt_outs() <> 100 OR crm_carry_opt_outs() <> 43 OR crm_carry_opt_outs() <> 0 THEN RAISE EXCEPTION 'the rest'; END IF;
  -- time over: never less than one note
  UPDATE contacts SET do_not_contact = false WHERE id = lk_id('A1');
  FOR i IN 251..350 LOOP UPDATE contacts SET do_not_contact = true WHERE id = lk_id('A' || i); END LOOP;
  n := crm_carry_opt_outs(100, 0);
  IF n NOT BETWEEN 1 AND 99 THEN RAISE EXCEPTION 'time over: %', n; END IF;
  -- no time a caller asks for is longer than the 0.4 seconds
  CREATE FUNCTION lk_slow() RETURNS trigger LANGUAGE plpgsql AS $f$ BEGIN PERFORM pg_sleep(0.05); RETURN NEW; END $f$;
  CREATE TRIGGER lk_slow BEFORE UPDATE ON crm_opt_out_notes FOR EACH ROW EXECUTE FUNCTION lk_slow();
  t0 := clock_timestamp();
  n := crm_carry_opt_outs(100, 50);
  ms := extract(epoch FROM clock_timestamp() - t0) * 1000;
  DROP TRIGGER lk_slow ON crm_opt_out_notes;
  IF ms > 700 OR n > 9 THEN RAISE EXCEPTION 'slow notes: % in % ms', n, ms; END IF;
END $$;
CALL lk_drain();

-- one call at a time: another one ends at once
SELECT lk_connect('holder'), lk_connect('writer'), lk_connect('carrier');
UPDATE contacts SET do_not_contact = false WHERE id = lk_id('A1');
UPDATE contacts SET do_not_contact = true WHERE id = lk_id('A1');
SELECT dblink_exec('holder', 'BEGIN');
SELECT * FROM dblink('holder', 'SELECT crm_carry_opt_outs()') AS x(n integer);
DO $$
DECLARE t0 timestamptz := clock_timestamp(); n integer;
BEGIN
  n := crm_carry_opt_outs();
  IF n <> 0 OR clock_timestamp() - t0 > interval '50 milliseconds' THEN RAISE EXCEPTION 'two calls at once: %', n; END IF;
END $$;
SELECT dblink_exec('holder', 'ROLLBACK');
DO $$ BEGIN IF crm_carry_opt_outs() <> 1 THEN RAISE EXCEPTION 'the lock stays'; END IF; END $$;

-- the worst case of a person's own write: a hundred notes whose twins somebody holds, behind one that was carried. Nobody waits a
-- second for the twin that was set; and the blocked notes stop none behind them.
UPDATE contacts SET do_not_contact = false WHERE organization_id = 'lk-a';
DELETE FROM crm_opt_out_notes;
DO $$ BEGIN FOR i IN 1..202 LOOP UPDATE contacts SET do_not_contact = true WHERE id = lk_id('A' || i); END LOOP; END $$;
SELECT dblink_exec('holder', 'BEGIN');
SELECT dblink_exec('holder', 'UPDATE contacts SET name = name WHERE id IN (SELECT id FROM lk WHERE name LIKE ''B%'' AND substr(name, 2)::int BETWEEN 2 AND 201)');
SELECT dblink_send_query('carrier', 'SELECT crm_carry_opt_outs()');
DO $$
DECLARE t0 timestamptz; ms numeric;
BEGIN
  PERFORM pg_sleep(0.03);
  t0 := clock_timestamp();
  PERFORM dblink_exec('writer', format('UPDATE contacts SET headline = ''mine'' WHERE id = %L', lk_id('B1')));
  ms := extract(epoch FROM clock_timestamp() - t0) * 1000;
  RAISE NOTICE 'a person''s write of a contact that a call has set waited % ms', round(ms);
  IF ms > 700 OR NOT (SELECT do_not_contact AND headline = 'mine' FROM contacts WHERE id = lk_id('B1')) THEN RAISE EXCEPTION 'waited % ms', ms; END IF;
END $$;
SELECT * FROM dblink_get_result('carrier') AS x(n integer);
SELECT * FROM dblink_get_result('carrier') AS x(n integer);
DO $$
DECLARE n integer;
BEGIN
  SELECT count(*) INTO n FROM crm_opt_out_notes WHERE done_at IS NULL AND tries = 1 AND error_code = '55P03';
  IF n < 20 OR (SELECT max(tries) FROM crm_opt_out_notes) <> 1 THEN RAISE EXCEPTION 'blocked notes a call: %', n; END IF;
END $$;
CALL lk_drain(12);
DO $$
DECLARE n integer;
BEGIN
  SELECT count(*) INTO n FROM crm_opt_out_notes WHERE done_at IS NULL AND tries = 1 AND run_after > now();
  IF n <> 200 OR NOT (SELECT do_not_contact FROM contacts WHERE id = lk_id('B202')) THEN RAISE EXCEPTION 'behind the blocked ones: %', n; END IF;
END $$;
SELECT dblink_exec('holder', 'COMMIT');
UPDATE crm_opt_out_notes SET run_after = now() WHERE done_at IS NULL;
CALL lk_drain();
DO $$
BEGIN
  IF EXISTS (SELECT 1 FROM crm_opt_out_notes WHERE done_at IS NULL)
     OR (SELECT count(*) FROM contacts c JOIN lk ON lk.id = c.id WHERE lk.name LIKE 'B%' AND c.do_not_contact) <> 202 THEN RAISE EXCEPTION 'not all followed'; END IF;
END $$;

-- one person of 400 contacts: the time ends within the note, the next call goes on where it ended; those that are locked are the
-- last, however often that is tried, and the others follow
DO $$
DECLARE c uuid := (SELECT id FROM crm_connections WHERE organization_id = 'lk-a'); k uuid;
BEGIN
  FOR i IN 1..400 LOOP
    INSERT INTO contacts (organization_id, name) VALUES ('lk-a', 'G' || i) RETURNING id INTO k;
    INSERT INTO lk VALUES ('G' || i, k);
    INSERT INTO crm_external_ids (organization_id, connection_id, object, sellton_id, remote_id, merged_into_remote_id, remote_deleted_at)
    VALUES ('lk-a', c, 'person', k, 'g' || i, CASE WHEN i > 1 THEN 'g1' END, CASE WHEN i > 1 THEN now() END);
  END LOOP;
END $$;
DELETE FROM crm_opt_out_notes;
UPDATE contacts SET do_not_contact = true WHERE id = lk_id('G1');
DO $$
DECLARE n integer := 0; m integer; was integer := 1;
BEGIN
  LOOP
    PERFORM crm_carry_opt_outs(100, 0.01);
    n := n + 1;
    SELECT count(*) INTO m FROM contacts ct JOIN lk ON lk.id = ct.id WHERE lk.name LIKE 'G%' AND ct.do_not_contact;
    EXIT WHEN m = 400 OR n > 400;
    IF m <= was OR (SELECT count(*) FROM crm_opt_out_notes WHERE done_at IS NULL AND tries = 0 AND run_after <= now() AND cardinality(targets) = 400 - m) <> 1 THEN
      RAISE EXCEPTION 'a part of a note: % after %', m, was; END IF;
    was := m;
  END LOOP;
  IF n < 2 OR m <> 400 OR (SELECT result FROM crm_opt_out_notes) IS DISTINCT FROM 'carried' THEN RAISE EXCEPTION 'in parts: % calls, %', n, m; END IF;
  RAISE NOTICE 'one person of 400 contacts: % calls of 0.01 seconds', n;
END $$;
UPDATE contacts SET do_not_contact = false WHERE id IN (SELECT id FROM lk WHERE name LIKE 'G%');
DELETE FROM crm_opt_out_notes;
UPDATE contacts SET do_not_contact = true WHERE id = lk_id('G1');
SELECT dblink_exec('holder', 'BEGIN');
SELECT dblink_exec('holder', 'UPDATE contacts SET name = name WHERE id IN (SELECT id FROM lk WHERE name LIKE ''G%'' AND name <> ''G1'' ORDER BY id LIMIT 5)');
DO $$   -- once a lock was not had the others of the note are not waited for: the rest follows in the same call
DECLARE m integer;
BEGIN
  PERFORM crm_carry_opt_outs();
  SELECT count(*) INTO m FROM contacts ct JOIN lk ON lk.id = ct.id WHERE lk.name LIKE 'G%' AND ct.do_not_contact;
  IF m < 50 THEN RAISE EXCEPTION 'five locks were waited for: %', m; END IF;
  UPDATE contacts SET do_not_contact = false WHERE id IN (SELECT id FROM lk WHERE name LIKE 'G%' AND name <> 'G1') AND do_not_contact;
  UPDATE crm_opt_out_notes SET tries = 0, targets = NULL;
END $$;
DO $$
DECLARE m integer; n integer;
BEGIN
  FOR i IN 1..60 LOOP
    UPDATE crm_opt_out_notes SET run_after = now() WHERE done_at IS NULL;
    PERFORM crm_carry_opt_outs(100, 0.11);
    SELECT count(*) INTO m FROM contacts ct JOIN lk ON lk.id = ct.id WHERE lk.name LIKE 'G%' AND ct.do_not_contact;
    n := i;
    EXIT WHEN m = 395;
  END LOOP;
  IF m <> 395 OR (SELECT cardinality(targets) FROM crm_opt_out_notes WHERE done_at IS NULL) <> 5 THEN RAISE EXCEPTION 'behind the locked ones: %', m; END IF;
  RAISE NOTICE 'one person of 400 contacts, 5 of them locked: the other 395 in % calls', n;
END $$;
SELECT dblink_exec('holder', 'COMMIT');
UPDATE crm_opt_out_notes SET run_after = now() WHERE done_at IS NULL;
CALL lk_drain();
DO $$
BEGIN
  IF (SELECT count(*) FROM contacts ct JOIN lk ON lk.id = ct.id WHERE lk.name LIKE 'G%' AND ct.do_not_contact) <> 400 THEN RAISE EXCEPTION 'the locked ones'; END IF;
END $$;

-- the end of a merge is bounded the same way: at most a hundred notes, at most 0.4 seconds; the next calls carry the rest
DO $$
DECLARE c uuid := (SELECT id FROM crm_connections WHERE organization_id = 'lk-a'); k uuid; n integer; t0 timestamptz; ms numeric;
BEGIN
  FOR r IN 1..2 LOOP   -- 120 notes; then each takes 0.05 seconds
    DELETE FROM crm_opt_out_notes;
    FOR i IN 1..62 LOOP
      INSERT INTO contacts (organization_id, name, do_not_contact, unsubscribed_at) VALUES ('lk-a', 'M', i < 61, CASE WHEN i < 61 THEN now() END) RETURNING id INTO k;
      INSERT INTO lk VALUES ('M' || r || '-' || i, k);
      INSERT INTO crm_external_ids (organization_id, connection_id, object, sellton_id, remote_id, merged_into_remote_id, remote_deleted_at)
      VALUES ('lk-a', c, 'person', k, r || 'm' || i, CASE WHEN i BETWEEN 2 AND 60 THEN r || 'm1' WHEN i = 62 THEN r || 'm61' END, CASE WHEN i BETWEEN 2 AND 60 OR i = 62 THEN now() END);
    END LOOP;
    IF r = 2 THEN CREATE TRIGGER lk_slow BEFORE UPDATE ON crm_opt_out_notes FOR EACH ROW EXECUTE FUNCTION lk_slow(); END IF;
    t0 := clock_timestamp();
    IF crm_move_link('lk-a', c, NULL, 'person', r || 'm1', r || 'm61') <> 'joined' THEN RAISE EXCEPTION 'joined'; END IF;
    ms := extract(epoch FROM clock_timestamp() - t0) * 1000;
    SELECT count(*) INTO n FROM crm_opt_out_notes WHERE flag <> 'check' AND done_at IS NULL;
    RAISE NOTICE 'a merge with 120 notes: % ms, % left', round(ms), n;
    IF n < (CASE r WHEN 1 THEN 20 ELSE 100 END) OR ms > 1500 OR NOT (SELECT bool_and(ct.do_not_contact) FROM contacts ct WHERE ct.id IN (lk_id('M' || r || '-61'), lk_id('M' || r || '-62'))) THEN
      RAISE EXCEPTION 'a merge: % left, % ms', n, ms; END IF;
    IF r = 2 THEN DROP TRIGGER lk_slow ON crm_opt_out_notes; END IF;
  END LOOP;
END $$;
CALL lk_drain();
DO $$ BEGIN IF EXISTS (SELECT 1 FROM crm_opt_out_notes WHERE flag <> 'check' AND done_at IS NULL) THEN RAISE EXCEPTION 'left by the merge'; END IF; END $$;
-- old notes go, those that wait for a connection after a year
DELETE FROM crm_opt_out_notes;
INSERT INTO crm_opt_out_notes (organization_id, contact_id, flag, done_at, missed) VALUES
  ('lk-a', lk_id('A1'), 'check', now() - interval '31 days', NULL), ('lk-a', lk_id('A1'), 'check', now() - interval '29 days', NULL),
  ('lk-a', lk_id('A1'), 'check', now() - interval '31 days', ARRAY[lk_id('B1')]), ('lk-a', lk_id('A1'), 'check', now() - interval '367 days', ARRAY[lk_id('B1')]);
SELECT crm_carry_opt_outs();
DO $$ BEGIN IF (SELECT count(*) FROM crm_opt_out_notes) <> 2 THEN RAISE EXCEPTION 'old notes'; END IF; END $$;
SELECT dblink_disconnect('holder'), dblink_disconnect('writer'), dblink_disconnect('carrier');

-- a person's own writes while the notes of 400 people are carried, call after call: every one is stored, none waits a second
SELECT lk_connect('carrier'), lk_connect('writer');
UPDATE contacts SET do_not_contact = false WHERE organization_id = 'lk-a';
DELETE FROM crm_opt_out_notes;
SELECT dblink_exec('writer', $q$SET statement_timeout = '1s'$q$);
DO $$ BEGIN FOR i IN 1..400 LOOP UPDATE contacts SET do_not_contact = true WHERE id = lk_id('A' || i); END LOOP; END $$;
DO $$
DECLARE t0 timestamptz; ms numeric; worst numeric := 0; n integer := 0;
BEGIN
  PERFORM dblink_send_query('carrier', 'CALL lk_drain()');
  FOR i IN 1..400 LOOP
    t0 := clock_timestamp();
    PERFORM dblink_exec('writer', format('UPDATE contacts SET headline = ''own'' WHERE id = %L', lk_id('B' || (1 + i * 37 % 400))));
    ms := extract(epoch FROM clock_timestamp() - t0) * 1000;
    worst := GREATEST(worst, ms);
  END LOOP;
  WHILE dblink_is_busy('carrier') = 1 LOOP PERFORM pg_sleep(0.01); END LOOP;
  SELECT count(*) INTO n FROM contacts c JOIN lk ON lk.id = c.id WHERE lk.name LIKE 'B%' AND c.headline = 'own';
  RAISE NOTICE 'own writes while notes are carried: % of 400 stored, the longest wait % ms', n, round(worst);
  IF n <> 400 OR worst > 700 THEN RAISE EXCEPTION 'own writes: %, % ms', n, worst; END IF;
END $$;
SELECT dblink_disconnect('carrier'), dblink_disconnect('writer');
UPDATE crm_opt_out_notes SET run_after = now() WHERE done_at IS NULL;
CALL lk_drain();
DO $$ BEGIN IF (SELECT count(*) FROM contacts c JOIN lk ON lk.id = c.id WHERE lk.name LIKE 'B%' AND c.do_not_contact) <> 400 THEN RAISE EXCEPTION 'twins'; END IF; END $$;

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
