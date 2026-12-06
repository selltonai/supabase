-- Disposable database only, after 480 to 483 and 501 to 508. Rolled back. docs/CONTRACT_CRM.md 9.11 (508): what is read as opted out
-- outside is remembered and taken once, what is checked, the erasure, G1 to G4, the sweep after create_not_certain, the settings,
-- rights; nothing on contacts.
BEGIN;
SET LOCAL TIME ZONE 'UTC';
INSERT INTO organization(id) VALUES ('oo-a'), ('oo-b') ON CONFLICT DO NOTHING;
INSERT INTO "user"(id, email) VALUES ('oo-u1', 'oo@example.com') ON CONFLICT DO NOTHING;
INSERT INTO user_organizations(user_id, organization_id, role) VALUES ('oo-u1', 'oo-a', 'org:admin');
INSERT INTO crm_providers (provider, display_name, is_crm) VALUES ('oo_first', 'First', true), ('oo_second', 'Second', true);
SELECT count(crm_connect('oo-a', 'oo_first', '1', 'api_token', '{}', 'oo-u1')), count(crm_connect('oo-a', 'oo_second', '2', 'api_token', '{}', 'oo-u1'));

CREATE FUNCTION pg_temp.conn(p text DEFAULT 'oo_first') RETURNS uuid LANGUAGE sql AS $$
  SELECT id FROM crm_connections WHERE provider = p AND organization_id = 'oo-a' $$;
CREATE FUNCTION pg_temp.made(p_email text, p_org text DEFAULT 'oo-a') RETURNS uuid LANGUAGE sql AS $$
  INSERT INTO contacts (organization_id, name, email) VALUES (p_org, 'Made ' || COALESCE(p_email, ''), p_email) RETURNING id;
$$;
CREATE FUNCTION pg_temp.off(p_id uuid) RETURNS boolean LANGUAGE sql AS $$ SELECT do_not_contact FROM contacts WHERE id = p_id $$;
CREATE FUNCTION pg_temp.clear(VARIADIC p_ids uuid[]) RETURNS void LANGUAGE sql AS $$ UPDATE contacts SET do_not_contact = false WHERE id = ANY (p_ids) $$;
CREATE FUNCTION pg_temp.is(p_ok boolean, p_what text) RETURNS void LANGUAGE plpgsql AS $$
BEGIN IF p_ok IS DISTINCT FROM true THEN RAISE EXCEPTION '%', p_what; END IF; END $$;
CREATE FUNCTION pg_temp.say(p_record text, p_contact uuid, VARIADIC p_emails text[]) RETURNS jsonb LANGUAGE sql AS $$
  SELECT crm_take_opt_outs('oo-a', pg_temp.conn(), jsonb_build_array(jsonb_build_object(
    'record', p_record, 'contact_id', p_contact, 'emails', to_jsonb(array_remove(p_emails, NULL))))) $$;
CREATE FUNCTION pg_temp.listed(VARIADIC p_emails text[]) RETURNS jsonb LANGUAGE sql AS $$
  SELECT crm_take_opt_outs('oo-a', pg_temp.conn(), '[]', '{}', p_emails)->'listed' $$;

-- 1. One address: case, spaces and the tag
DO $$
BEGIN
  PERFORM pg_temp.is(crm_opt_out_address(' Jane+News+x@Acme.example ') = 'jane@acme.example' AND crm_opt_out_address('jane@acme.example') = 'jane@acme.example'
                     AND crm_opt_out_address('+x@acme.example') = '+x@acme.example' AND crm_opt_out_address('nobody') IS NULL
                     AND crm_opt_out_address('') IS NULL AND crm_opt_out_address('@x.example') IS NULL AND crm_opt_out_address(NULL) IS NULL, 'address');
END $$;

-- 2. Remembered, for whoever a connector makes later; nobody else's write of a contact is looked at
DO $$
DECLARE k uuid; v jsonb;
BEGIN
  v := pg_temp.say('r1', NULL, 'Jane+x@acme.example', 'other@acme.example');
  PERFORM pg_temp.is(v->'set' = '[]' AND (SELECT count(*) FROM crm_opt_out_addresses WHERE organization_id = 'oo-a') = 2, 'remembered: ' || v::text);
  PERFORM pg_temp.is(pg_temp.listed('JANE+news@acme.example', 'x@acme.example', 'no address') = '["JANE+news@acme.example"]', 'listed');
  PERFORM pg_temp.is((SELECT source FROM crm_opt_out_addresses WHERE organization_id = 'oo-a' LIMIT 1) = 'oo_first', 'source');
  k := pg_temp.made('jane@acme.example');
  UPDATE contacts SET email = 'other@acme.example' WHERE id = k;
  PERFORM pg_temp.is(NOT pg_temp.off(k), 'a contact somebody makes by hand');
  UPDATE contacts SET do_not_contact = true, unsubscribed_at = now(), email = 'own@acme.example' WHERE id = k;
  PERFORM pg_temp.is(pg_temp.listed('own@acme.example') = '[]', 'Sellton''s own flag feeds nothing');
  PERFORM pg_temp.is(NOT EXISTS (SELECT 1 FROM pg_trigger WHERE tgrelid = 'public.contacts'::regclass AND tgname LIKE '%opt_out_address%')
                     AND NOT EXISTS (SELECT 1 FROM pg_indexes WHERE tablename = 'contacts' AND indexdef LIKE '%crm_opt_out%')
                     AND NOT EXISTS (SELECT 1 FROM information_schema.columns WHERE table_name = 'contacts' AND column_name LIKE 'opt_out%'), 'nothing on contacts');
END $$;

-- 3. Taken once: a person who takes it off here is overruled by a new opt-out only
DO $$
DECLARE k uuid; tagged uuid; here uuid; late uuid; v jsonb;
BEGIN
  k := pg_temp.made('crm@two.example'); tagged := pg_temp.made('crm+t@two.example'); here := pg_temp.made('here@two.example');
  v := pg_temp.say('r2', here, 'CRM@two.example');
  PERFORM pg_temp.is(pg_temp.off(k) AND pg_temp.off(tagged) AND pg_temp.off(here) AND jsonb_array_length(v->'set') = 3, 'linked, address and tag: ' || v::text);
  PERFORM pg_temp.clear(k, tagged, here);
  v := pg_temp.say('r2', here, 'crm@two.example');
  PERFORM pg_temp.is(v->'set' = '[]' AND NOT pg_temp.off(k) AND NOT pg_temp.off(here), 'the same opt-out again');
  v := pg_temp.say('r2', here, 'crm@two.example', 'new@two.example');    -- it got another address: only whoever has that one
  late := pg_temp.made('new2@two.example');
  v := pg_temp.say('r2', here, 'crm@two.example', 'new2@two.example');
  PERFORM pg_temp.is(pg_temp.off(late) AND NOT pg_temp.off(k) AND NOT pg_temp.off(here), 'another address of the same record');
  late := pg_temp.made('crm+late@two.example');
  PERFORM pg_temp.say('r2', late, 'crm@two.example');
  PERFORM pg_temp.is(NOT pg_temp.off(late), 'made since by hand');
  PERFORM crm_take_opt_outs('oo-a', pg_temp.conn(), jsonb_build_array(jsonb_build_object('record', 'r2', 'contact_id', late, 'first_met', true)));
  PERFORM pg_temp.is(pg_temp.off(late) AND NOT pg_temp.off(k), 'the record meets it for the first time');
  PERFORM crm_take_opt_outs('oo-a', pg_temp.conn('oo_second'), '[]', ARRAY['r2']);   -- another connection's record of that name
  PERFORM pg_temp.is((pg_temp.say('r2', here, 'crm@two.example')->'set') = '[]', 'another connection');
  PERFORM crm_take_opt_outs('oo-a', pg_temp.conn(), '[]', ARRAY['r2', 'unknown']);   -- read without it
  PERFORM pg_temp.is(pg_temp.listed('crm@two.example') = '[]', 'the address goes with its last record');
  v := pg_temp.say('r2', here, 'crm@two.example');
  PERFORM pg_temp.is(pg_temp.off(k) AND pg_temp.off(tagged) AND pg_temp.off(here), 'a new opt-out');
  PERFORM pg_temp.clear(k, tagged, here);
  PERFORM pg_temp.say('r3', NULL, 'crm@two.example');
  PERFORM pg_temp.is(pg_temp.off(k) AND NOT pg_temp.off(here), 'a new record');
  PERFORM crm_take_opt_outs('oo-a', pg_temp.conn(), '[]', ARRAY['r2']);
  PERFORM pg_temp.is(pg_temp.listed('crm@two.example') <> '[]' AND pg_temp.listed('new@two.example') = '[]', 'another record still says it');
  -- said under another map it is new, after a clear by hand too; read without it under another map it stays (M2)
  PERFORM pg_temp.clear(k, tagged, here);
  PERFORM crm_take_opt_outs('oo-a', pg_temp.conn(), '[{"record":"r3","emails":["crm@two.example"]}]', '{}', '{}', 'seven');
  PERFORM pg_temp.is(NOT pg_temp.off(k), 'taken with no map known: none of its own');
  PERFORM crm_take_opt_outs('oo-a', pg_temp.conn(), '[{"record":"r3","emails":["crm@two.example"]}]');
  PERFORM pg_temp.is((SELECT count(*) FROM crm_opt_out_records WHERE organization_id = 'oo-a' AND map = 'seven') = 1, 'no map known takes the known one away');
  PERFORM crm_take_opt_outs('oo-a', pg_temp.conn(), '[]', ARRAY['r3'], '{}', 'eleven');
  PERFORM pg_temp.is(pg_temp.listed('crm@two.example') <> '[]', 'withdrawn under another map');
  PERFORM crm_take_opt_outs('oo-a', pg_temp.conn(), '[{"record":"r3","emails":["crm@two.example"]}]', '{}', '{}', 'nine');
  PERFORM pg_temp.is(pg_temp.off(k) AND pg_temp.off(tagged), 'the corrected option');
  PERFORM pg_temp.clear(k, tagged);
  PERFORM crm_take_opt_outs('oo-a', pg_temp.conn(), '[{"record":"r3","emails":["crm@two.example"]}]', '{}', '{}', 'nine');
  PERFORM pg_temp.is(NOT pg_temp.off(k) AND NOT pg_temp.off(tagged), 'once under that map');
  PERFORM crm_take_opt_outs('oo-a', pg_temp.conn(), '[{"record":"r3n","emails":["crm@two.example"]}]', '{}', '{}', 'nine');
  PERFORM pg_temp.is(pg_temp.off(k), 'a record that was never taken');
  PERFORM pg_temp.clear(k);
  PERFORM crm_take_opt_outs('oo-a', pg_temp.conn(), '[]', ARRAY['r3n'], '{}', 'seven');
  PERFORM crm_take_opt_outs('oo-a', pg_temp.conn(), '[]', ARRAY['r3'], '{}', 'seven');   -- the map r3 was said with before
  PERFORM pg_temp.is(pg_temp.listed('crm@two.example') <> '[]' AND (SELECT count(*) FROM crm_opt_out_records WHERE organization_id = 'oo-a' AND map = 'nine') = 2, 'the map it was said with last');
  PERFORM crm_take_opt_outs('oo-a', pg_temp.conn(), '[]', ARRAY['r3'], '{}', 'nine');
  PERFORM pg_temp.is(pg_temp.listed('crm@two.example') <> '[]', 'the other record still says it');
  PERFORM crm_take_opt_outs('oo-a', pg_temp.conn(), '[]', ARRAY['r3n']);   -- no map known
  PERFORM pg_temp.is(pg_temp.listed('crm@two.example') = '[]' AND NOT pg_temp.off(k), 'forgotten');
  PERFORM crm_take_opt_outs('oo-a', pg_temp.conn(), '[{"record":"r3","emails":["crm@two.example"]}]', '{}', '{}', 'nine');
  PERFORM pg_temp.is(pg_temp.off(k), 'new: read without it in between');
  PERFORM crm_take_opt_outs('oo-a', pg_temp.conn(), '[]', ARRAY['r3'], '{}', 'nine');
  PERFORM pg_temp.is(pg_temp.off(k), 'no flag is taken off');
  PERFORM pg_temp.say('r3', NULL, 'crm@two.example');   -- said with no map known: withdrawn under any
  PERFORM crm_take_opt_outs('oo-a', pg_temp.conn(), '[]', ARRAY['r3'], '{}', 'nine');
  PERFORM pg_temp.is(pg_temp.listed('crm@two.example') = '[]', 'no map known when it was said');
END $$;

-- 4. Two addresses, another workspace, shared addresses, a contact that cannot be written (it counts as new the next time)
DO $$
DECLARE k uuid; k2 uuid; k3 uuid; late uuid; v jsonb;
BEGIN
  k3 := pg_temp.made('a3@three.example', 'oo-b');
  v := pg_temp.say('r5', k3, 'a3@three.example');
  PERFORM pg_temp.is(NOT pg_temp.off(k3) AND v->'set' = '[]', 'another workspace''s contact');
  v := pg_temp.say('r6', NULL, 'info@three.example');
  PERFORM pg_temp.is(jsonb_array_length(v->'shared') = 1 AND NOT v::text LIKE '%three.example%', 'a role: ' || v::text);
  PERFORM pg_temp.is(pg_temp.say('r7', NULL, 'info@three.example')->'shared' = '[]', 'once');
  v := crm_take_opt_outs('oo-a', pg_temp.conn(), '[{"record":"x"},{"record":"r8","emails":["b@three.example"]},{"record":"r9","emails":["B+1@three.example", null, ""]}]');
  PERFORM pg_temp.is(v->'shared'->0->>'person' = '1' AND jsonb_array_length(v->'shared') = 1, 'two people: ' || v::text);
  k := pg_temp.made('n1@three.example'); k2 := pg_temp.made('n2@three.example');
  ALTER TABLE contacts ADD CONSTRAINT oo_never CHECK (email <> 'n1@three.example' OR NOT do_not_contact) NOT VALID;
  v := pg_temp.say('r10', NULL, 'n1@three.example', 'n2@three.example');
  PERFORM pg_temp.is(v->'refused'->0->>'id' = k::text AND v->'refused'->0->>'reason' = 'refused:23514' AND pg_temp.off(k2), 'refused: ' || v::text);
  ALTER TABLE contacts DROP CONSTRAINT oo_never;
  v := crm_take_opt_outs('oo-a', pg_temp.conn(), '[{"emails":["x@three.example"]},{"record":"r11","emails":["y@three.example"]}]');
  PERFORM pg_temp.is(v->'refused' = '[{"person": 0, "reason": "no_record"}]' AND pg_temp.listed('x@three.example', 'y@three.example') = '["y@three.example"]', 'no record: ' || v::text);
  PERFORM pg_temp.say('r10', NULL, 'n1@three.example', 'n2@three.example');
  PERFORM pg_temp.is(pg_temp.off(k), 'taken the next time');
  -- said under another map while a contact cannot be written: taken stays, and that map says it again until it is written
  PERFORM pg_temp.made('n5@three.example');
  PERFORM crm_take_opt_outs('oo-a', pg_temp.conn(), '[{"record":"r13","emails":["n5@three.example"]}]', '{}', '{}', 'm5');
  UPDATE contacts SET do_not_contact = false WHERE email = 'n5@three.example';
  ALTER TABLE contacts ADD CONSTRAINT oo_never CHECK (email <> 'n5@three.example' OR NOT do_not_contact) NOT VALID;
  PERFORM crm_take_opt_outs('oo-a', pg_temp.conn(), '[{"record":"r13","emails":["n5@three.example"]}]', '{}', '{}', 'm6');
  ALTER TABLE contacts DROP CONSTRAINT oo_never;
  PERFORM pg_temp.is((SELECT count(*) FROM crm_opt_out_records WHERE organization_id = 'oo-a' AND map = 'm5' AND taken) = 1, 'taken stays, the map waits');
  PERFORM crm_take_opt_outs('oo-a', pg_temp.conn(), '[{"record":"r13","emails":["n5@three.example"]}]', '{}', '{}', 'm6');
  PERFORM pg_temp.is((SELECT do_not_contact FROM contacts WHERE email = 'n5@three.example')
                     AND (SELECT count(*) FROM crm_opt_out_records WHERE organization_id = 'oo-a' AND map = 'm6' AND taken) = 1, 'an opt-out is never lost');
  -- not taken under a map, taken later with none known: the map stays
  ALTER TABLE contacts ADD CONSTRAINT oo_never CHECK (email <> 'n4@three.example' OR NOT do_not_contact) NOT VALID;
  PERFORM pg_temp.made('n4@three.example');
  PERFORM crm_take_opt_outs('oo-a', pg_temp.conn(), '[{"record":"r12","emails":["n4@three.example"]}]', '{}', '{}', 'm4');
  ALTER TABLE contacts DROP CONSTRAINT oo_never;
  PERFORM pg_temp.say('r12', NULL, 'n4@three.example');
  PERFORM pg_temp.is((SELECT count(*) FROM crm_opt_out_records WHERE organization_id = 'oo-a' AND map = 'm4' AND taken) = 1, 'the map stays');
  -- what was taken stays taken (M3): a contact that cannot be written later does not make it new
  PERFORM pg_temp.clear(k, k2);
  ALTER TABLE contacts ADD CONSTRAINT oo_never CHECK (email <> 'n3@three.example' OR NOT do_not_contact) NOT VALID;
  late := pg_temp.made('n3@three.example');
  v := crm_take_opt_outs('oo-a', pg_temp.conn(), jsonb_build_array(jsonb_build_object('record', 'r10', 'contact_id', late, 'first_met', true)), '{}', '{}', 'm3');
  ALTER TABLE contacts DROP CONSTRAINT oo_never;
  PERFORM pg_temp.say('r10', late, 'n1@three.example', 'n2@three.example');
  PERFORM pg_temp.is(v->'refused'->0->>'id' = late::text AND NOT pg_temp.off(k) AND NOT pg_temp.off(k2) AND NOT pg_temp.off(late)
                     AND NOT EXISTS (SELECT 1 FROM crm_opt_out_records WHERE organization_id = 'oo-a' AND NOT taken), 'taken stays taken: ' || v::text);
  BEGIN
    PERFORM crm_take_opt_outs('oo-b', pg_temp.conn(), '[]');
    RAISE EXCEPTION 'another workspace''s connection';
  EXCEPTION WHEN no_data_found THEN NULL;
  END;
END $$;

-- 5. The secret and the erasure
DO $$
DECLARE s bytea; n integer;
BEGIN
  SELECT secret INTO s FROM crm_opt_out_secrets WHERE organization_id = 'oo-a';
  PERFORM pg_temp.is(octet_length(s) = 32 AND s = crm_opt_out_secret('oo-a') AND s <> crm_opt_out_secret('oo-b'), 'a secret each');
  PERFORM pg_temp.is(NOT EXISTS (SELECT 1 FROM crm_opt_out_addresses WHERE address_hash IN (
    sha256(convert_to('jane@acme.example', 'UTF8')), sha256(convert_to('oo-a:jane@acme.example', 'UTF8')))), 'not without the secret');
  PERFORM pg_temp.is(crm_opt_out_erase_address('oo-a', 'Jane+q@acme.example') AND pg_temp.listed('jane@acme.example') = '[]'
                     AND pg_temp.listed('other@acme.example') <> '[]' AND NOT crm_opt_out_erase_address('oo-a', 'jane@acme.example'), 'one address');
  SELECT count(DISTINCT address_hash) INTO n FROM crm_opt_out_addresses WHERE organization_id = 'oo-a';
  DELETE FROM crm_opt_out_secrets WHERE organization_id = 'oo-a';
  BEGIN
    PERFORM pg_temp.listed('other@acme.example');
    RAISE EXCEPTION 'a new secret in silence';
  EXCEPTION WHEN object_not_in_prerequisite_state THEN NULL;
  END;
  PERFORM pg_temp.is(crm_opt_out_erase_workspace('oo-a') = n AND n > 5, 'a workspace''s count');
  PERFORM pg_temp.is(NOT EXISTS (SELECT 1 FROM crm_opt_out_addresses WHERE organization_id = 'oo-a')
                     AND NOT EXISTS (SELECT 1 FROM crm_opt_out_records WHERE organization_id = 'oo-a')
                     AND NOT EXISTS (SELECT 1 FROM crm_opt_out_secrets WHERE organization_id = 'oo-a'), 'a workspace');
  PERFORM pg_temp.is(crm_opt_out_secret('oo-a') <> s, 'a new secret');
END $$;

-- 7. G1 to G4
DO $$
DECLARE c crm_connections; c2 crm_connections; p uuid[]; n integer; t text; k uuid;
BEGIN
  SELECT * INTO c FROM crm_connections WHERE id = pg_temp.conn();
  SELECT * INTO c2 FROM crm_connections WHERE id = pg_temp.conn('oo_second');
  FOR i IN 1..5 LOOP p := p || pg_temp.made(NULL); END LOOP;
  -- 1 and 2 are one through the first, 2 to 5 through the second; 5 is opted out already
  INSERT INTO crm_external_ids (organization_id, connection_id, object, sellton_id, remote_id, merged_into_remote_id, remote_deleted_at) VALUES
    ('oo-a', c.id, 'person', p[1], '1', '2', now()), ('oo-a', c.id, 'person', p[2], '2', NULL, NULL),
    ('oo-a', c2.id, 'person', p[2], 's2', 's3', now()), ('oo-a', c2.id, 'person', p[4], 's4', 's3', now()), ('oo-a', c2.id, 'person', p[5], 's5', 's3', now()), ('oo-a', c2.id, 'person', p[3], 's3', NULL, NULL);
  -- G1: the connection comes back while the note is open; the note then says it left them out, and the next look takes them
  UPDATE crm_connections SET status = 'disconnected' WHERE id = c2.id;
  UPDATE contacts SET do_not_contact = true WHERE id = p[5];
  DELETE FROM crm_opt_out_notes;
  UPDATE contacts SET do_not_contact = true WHERE id = p[1];
  PERFORM crm_carry_opt_out_note(id) FROM crm_opt_out_notes WHERE done_at IS NULL;
  PERFORM pg_temp.is(pg_temp.off(p[2]) AND NOT pg_temp.off(p[3]) AND (SELECT cardinality(missed) = 2 FROM crm_opt_out_notes), 'left out');
  PERFORM crm_look_for_opt_outs();
  PERFORM pg_temp.is((SELECT done_at IS NOT NULL AND cardinality(missed) = 2 FROM crm_opt_out_notes), 'still disconnected');
  UPDATE contacts SET do_not_contact = true WHERE id = p[4];    -- G4: cleared by hand while it is away
  UPDATE contacts SET do_not_contact = false WHERE id IN (p[4], p[5]);
  UPDATE crm_connections SET status = 'active' WHERE id = c2.id;   -- G2: no work in this write
  PERFORM pg_temp.is((SELECT count(*) FROM crm_opt_out_notes WHERE done_at IS NULL AND contact_id = p[1]) = 0, 'the connect does nothing');
  PERFORM crm_look_for_opt_outs();
  PERFORM crm_carry_opt_out_note(id) FROM crm_opt_out_notes WHERE done_at IS NULL ORDER BY id;
  PERFORM pg_temp.is(pg_temp.off(p[3]) AND NOT pg_temp.off(p[4]) AND NOT pg_temp.off(p[5]) AND NOT EXISTS (SELECT 1 FROM crm_opt_out_notes WHERE missed IS NOT NULL OR done_at IS NULL), 'carried after');
  -- one that cannot be reached although its connection is there is looked at every ten minutes
  UPDATE crm_opt_out_notes SET missed = ARRAY[p[1]] WHERE contact_id = p[1];
  DELETE FROM crm_external_ids WHERE connection_id = c.id AND remote_id = '2';
  UPDATE contacts SET do_not_contact = false WHERE id = ANY (p);
  UPDATE crm_external_ids SET merged_into_remote_id = NULL, remote_deleted_at = NULL WHERE connection_id = c.id;
  PERFORM crm_look_for_opt_outs();
  PERFORM pg_temp.is((SELECT done_at IS NOT NULL AND run_after = now() + interval '10 minutes' FROM crm_opt_out_notes WHERE contact_id = p[1]), 'ten minutes');
  INSERT INTO crm_external_ids (organization_id, connection_id, object, sellton_id, remote_id) VALUES ('oo-a', c.id, 'person', p[2], '2');
  UPDATE crm_external_ids SET merged_into_remote_id = '2', remote_deleted_at = now() WHERE connection_id = c.id AND remote_id = '1';
  -- the time a call gives the look is over: one note is looked at all the same, the others the next time; the call looks first
  INSERT INTO crm_opt_out_notes (organization_id, contact_id, flag, done_at, missed) SELECT 'oo-a', p[1], 'check', now(), ARRAY[p[2]] FROM generate_series(1, 3);
  PERFORM crm_look_for_opt_outs('2000-01-01');
  PERFORM pg_temp.is((SELECT count(*) FROM crm_opt_out_notes WHERE flag = 'check' AND missed IS NOT NULL AND done_at IS NOT NULL) = 2, 'one a look');
  UPDATE contacts SET do_not_contact = true WHERE id = p[1];
  n := crm_carry_opt_outs();
  PERFORM pg_temp.is(n >= 3 AND NOT EXISTS (SELECT 1 FROM crm_opt_out_notes WHERE flag = 'check' AND (missed IS NOT NULL OR result IS NULL)), 'the call looks: ' || n);
  UPDATE contacts SET do_not_contact = false WHERE id = ANY (p);
  -- G3: unsubscribed and deleted before the note is read
  DELETE FROM crm_opt_out_notes;
  UPDATE contacts SET unsubscribed_at = '2026-11-05T00:00:00Z' WHERE id = p[1];
  DELETE FROM contacts WHERE id = p[1];
  t := crm_carry_opt_out_note((SELECT id FROM crm_opt_out_notes WHERE done_at IS NULL));
  SELECT count(*) INTO n FROM contacts WHERE id = ANY (p) AND unsubscribed_at = '2026-11-05T00:00:00Z' AND NOT do_not_contact;
  PERFORM pg_temp.is(t = 'carried' AND n = 4, format('gone: %s %s', t, n));
  -- G4: a ring of 700: those that are reached are set, and it is listed once
  FOR i IN 1..700 LOOP
    k := pg_temp.made(NULL);
    INSERT INTO crm_external_ids (organization_id, connection_id, object, sellton_id, remote_id, merged_into_remote_id, remote_deleted_at)
    VALUES ('oo-a', c.id, 'person', k, 'r' || i, CASE WHEN i > 1 THEN 'r' || (i - 1) END, CASE WHEN i > 1 THEN now() END);
  END LOOP;
  UPDATE contacts SET do_not_contact = true WHERE id = k;
  t := crm_carry_opt_out_note((SELECT id FROM crm_opt_out_notes WHERE done_at IS NULL));
  UPDATE contacts SET unsubscribed_at = now() WHERE id = k;
  t := crm_carry_opt_out_note((SELECT id FROM crm_opt_out_notes WHERE done_at IS NULL));
  SELECT count(*) INTO n FROM crm_sync_issues WHERE sellton_id = k AND reason LIKE 'opt_out_group_too_large:%';
  PERFORM pg_temp.is(t = 'carried' AND n = 1, format('a ring of 700: %s %s', t, n));
  PERFORM pg_temp.is(to_regprocedure('public.crm_reopen_opt_out_notes()') IS NULL
                     AND NOT EXISTS (SELECT 1 FROM pg_trigger WHERE tgname = 'trg_crm_reopen_opt_out_notes'), 'G2: no trigger on connections');
END $$;

-- 8. The sweep takes a deal that ended create_not_certain again when its person or its company is linked since, once
DO $$
DECLARE c crm_connections; co uuid; k uuid; d uuid; n integer; v_pipeline uuid; e text;
BEGIN
  SELECT * INTO c FROM crm_connections WHERE provider = 'oo_first' AND organization_id = 'oo-a';
  v_pipeline := ensure_crm_default_pipeline('oo-a');
  UPDATE crm_connections SET settings = jsonb_build_object('push_pipeline_id', v_pipeline), created_at = now() - interval '1 day' WHERE id = c.id;
  INSERT INTO companies (organization_id, name) VALUES ('oo-a', 'Sweep Co') RETURNING id INTO co;
  k := pg_temp.made('sweep@acme.example');
  INSERT INTO company_contacts (organization_id, company_id, contact_id) VALUES ('oo-a', co, k);
  INSERT INTO deals (organization_id, company_id, name, stage, pipeline_id, primary_contact_id) VALUES ('oo-a', co, 'Sweep', 'LEAD', v_pipeline, k) RETURNING id INTO d;
  FOREACH e IN ARRAY ARRAY['remote_400', 'create_not_certain'] LOOP
    DELETE FROM crm_sync_outbox WHERE sellton_id = d;
    DELETE FROM crm_external_ids WHERE sellton_id = k;
    INSERT INTO crm_sync_outbox (organization_id, connection_id, object, sellton_id, operation, status, error_code, finished_at)
    VALUES ('oo-a', c.id, 'deal', d, 'create', 'failed', e, now() - interval '1 hour');
    PERFORM crm_outbox_sweep('oo-a', c.id, 100);
    PERFORM pg_temp.is((SELECT count(*) FROM crm_sync_outbox WHERE sellton_id = d) = 1, e || ': not linked yet');
    INSERT INTO crm_external_ids (organization_id, connection_id, object, sellton_id, remote_id) VALUES ('oo-a', c.id, 'person', k, 'sw1');
    PERFORM crm_outbox_sweep('oo-a', c.id, 100);
    SELECT count(*) INTO n FROM crm_sync_outbox WHERE sellton_id = d AND status = 'waiting';
    PERFORM pg_temp.is(n = CASE e WHEN 'remote_400' THEN 0 ELSE 1 END, e || ': linked');
  END LOOP;
  UPDATE crm_sync_outbox SET status = 'failed', error_code = 'create_not_certain', finished_at = now() + interval '1 second' WHERE sellton_id = d AND status = 'waiting';
  PERFORM crm_outbox_sweep('oo-a', c.id, 100);
  PERFORM pg_temp.is(NOT EXISTS (SELECT 1 FROM crm_sync_outbox WHERE sellton_id = d AND status = 'waiting'), 'once');
END $$;

-- 9. Settings and rights
DO $$
DECLARE t text; c uuid := pg_temp.conn();
BEGIN
  PERFORM pg_temp.is(crm_set_connection_settings('oo-a', c, '{"mostly_private_ok": true, "pull_private_records": true}') @> '{"mostly_private_ok": true, "pull_private_records": true}', 'settings');
  PERFORM pg_temp.is(NOT (crm_set_connection_settings('oo-a', c, '{"mostly_private_ok": null}') ? 'mostly_private_ok'), 'taken off');
  BEGIN
    PERFORM crm_set_connection_settings('oo-a', c, '{"day_budget_override": 1}');
    RAISE EXCEPTION 'any key';
  EXCEPTION WHEN invalid_parameter_value THEN NULL;
  END;
  FOREACH t IN ARRAY ARRAY['crm_take_opt_outs(text, uuid, jsonb, text[], text[], text)', 'crm_look_for_opt_outs(timestamptz)', 'crm_opt_out_erase_address(text, text)',
                           'crm_opt_out_erase_workspace(text)', 'crm_connection_admin_keys()'] LOOP
    PERFORM pg_temp.is(NOT has_function_privilege('anon', 'public.' || t, 'EXECUTE') AND NOT has_function_privilege('authenticated', 'public.' || t, 'EXECUTE')
                       AND has_function_privilege('service_role', 'public.' || t, 'EXECUTE'), 'rights of ' || t);
  END LOOP;
  FOREACH t IN ARRAY ARRAY['crm_opt_out_secret(text)', 'crm_opt_out_hash(bytea, text, text)', 'crm_opt_out_address(text)'] LOOP
    PERFORM pg_temp.is(NOT has_function_privilege('anon', 'public.' || t, 'EXECUTE') AND NOT has_function_privilege('authenticated', 'public.' || t, 'EXECUTE')
                       AND NOT has_function_privilege('service_role', 'public.' || t, 'EXECUTE'), 'nobody''s: ' || t);
  END LOOP;
  FOREACH t IN ARRAY ARRAY['crm_opt_out_secrets', 'crm_opt_out_addresses', 'crm_opt_out_records'] LOOP
    PERFORM pg_temp.is(NOT has_table_privilege('anon', t, 'SELECT') AND NOT has_table_privilege('authenticated', t, 'SELECT') AND NOT has_table_privilege('service_role', t, 'DELETE')
                       AND has_table_privilege('service_role', t, 'SELECT') = (t <> 'crm_opt_out_secrets')
                       AND (SELECT relrowsecurity FROM pg_class WHERE oid = ('public.' || t)::regclass), 'rights of ' || t);
  END LOOP;
  PERFORM pg_temp.is(to_regprocedure('public.crm_reopen_opt_out_notes()') IS NULL, 'the old function');
  PERFORM crm_take_opt_outs('oo-a', c, '[{"record":"z","emails":["z@z.example"]}]');
  INSERT INTO crm_sync_issues (organization_id, connection_id, object, kind, reason) VALUES ('oo-a', c, 'connection', 'skipped', 'x');
  PERFORM crm_opt_out_secret('oo-b');
  DELETE FROM organization WHERE id = 'oo-b';
  PERFORM pg_temp.is(NOT EXISTS (SELECT 1 FROM crm_opt_out_secrets WHERE organization_id = 'oo-b'), 'goes with its workspace');
END $$;
ROLLBACK;
