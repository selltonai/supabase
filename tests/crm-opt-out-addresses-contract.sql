-- Disposable database only, after 480 to 483 and 501 to 508. Rolled back. docs/CONTRACT_CRM.md 9.11 (508): the remembered
-- addresses, what feeds and clears them, what a read may set again, G1 to G4, the sweep after create_not_certain, rights.
BEGIN;
SET LOCAL TIME ZONE 'UTC';
INSERT INTO organization(id) VALUES ('oo-a'), ('oo-b') ON CONFLICT DO NOTHING;
INSERT INTO "user"(id, email) VALUES ('oo-u1', 'oo@example.com') ON CONFLICT DO NOTHING;
INSERT INTO user_organizations(user_id, organization_id, role) VALUES ('oo-u1', 'oo-a', 'org:admin');

CREATE FUNCTION pg_temp.made(p_email text, p_org text DEFAULT 'oo-a') RETURNS uuid LANGUAGE sql AS $$
  INSERT INTO contacts (organization_id, name, email) VALUES (p_org, 'Made ' || COALESCE(p_email, ''), p_email) RETURNING id;
$$;
CREATE FUNCTION pg_temp.off(p_id uuid) RETURNS boolean LANGUAGE sql AS $$ SELECT do_not_contact FROM contacts WHERE id = p_id $$;
CREATE FUNCTION pg_temp.row_of(p_email text) RETURNS crm_opt_out_addresses LANGUAGE sql AS $$
  SELECT * FROM crm_opt_out_addresses WHERE organization_id = 'oo-a' AND address_hash = crm_opt_out_hash('oo-a', p_email) $$;
CREATE FUNCTION pg_temp.is(p_ok boolean, p_what text) RETURNS void LANGUAGE plpgsql AS $$
BEGIN IF p_ok IS DISTINCT FROM true THEN RAISE EXCEPTION '%', p_what; END IF; END $$;
CREATE FUNCTION pg_temp.say(p_contact uuid, p_emails text[], p_read timestamptz, p_changed timestamptz DEFAULT NULL) RETURNS jsonb LANGUAGE sql AS $$
  SELECT crm_take_opt_outs('oo-a', jsonb_build_array(jsonb_build_object('contact_id', p_contact, 'emails', to_jsonb(p_emails),
                                                                         'read_at', p_read, 'changed_at', p_changed))) $$;

-- 1. One address: case, spaces and the tag; another workspace's is another one
DO $$
BEGIN
  PERFORM pg_temp.is(crm_opt_out_hash('oo-a', ' Jane+News+x@Acme.example ') = crm_opt_out_hash('oo-a', 'jane@acme.example'), 'tag');
  PERFORM pg_temp.is(crm_opt_out_hash('oo-a', 'jane@acme.example') <> crm_opt_out_hash('oo-b', 'jane@acme.example'), 'salt');
  PERFORM pg_temp.is(crm_opt_out_hash('oo-a', '+x@acme.example') <> crm_opt_out_hash('oo-a', '+y@acme.example'), 'a name that is a tag');
  PERFORM pg_temp.is(crm_opt_out_hash('oo-a', 'nobody') IS NULL AND crm_opt_out_hash('oo-a', '') IS NULL AND crm_opt_out_hash('oo-a', NULL) IS NULL
                     AND crm_opt_out_hash('oo-a', '@x.example') IS NULL, 'no address');
END $$;

-- 2. Sellton's own: a Do Not Contact or an unsubscribe is remembered, outlives the contact, and a contact that is made or gets
-- the address is set; nothing else of it
DO $$
DECLARE k uuid; k2 uuid; before jsonb; t text;
BEGIN
  k := pg_temp.made('own@acme.example');
  PERFORM pg_temp.is(NOT pg_temp.off(k) AND pg_temp.row_of('own@acme.example') IS NULL, 'nobody yet');
  UPDATE contacts SET do_not_contact = true WHERE id = k;
  PERFORM pg_temp.is((pg_temp.row_of('own@acme.example')).source = 'sellton', 'remembered');
  DELETE FROM contacts WHERE id = k;
  PERFORM pg_temp.is((pg_temp.row_of('own@acme.example')).cleared_at IS NULL, 'outlives the contact');
  PERFORM pg_temp.is(pg_temp.off(pg_temp.made('Own+tag@ACME.example')), 'made again with a tag');
  PERFORM pg_temp.is(NOT pg_temp.off(pg_temp.made('own@acme.example', 'oo-b')), 'another workspace');
  INSERT INTO contacts (organization_id, name, email, do_not_contact) VALUES ('oo-a', 'Says no', 'own3@acme.example', true);
  PERFORM pg_temp.is((pg_temp.row_of('own3@acme.example')).source = 'sellton', 'made opted out');
  k := pg_temp.made('left@acme.example');
  UPDATE contacts SET unsubscribed_at = now() WHERE id = k;
  k2 := pg_temp.made(NULL);
  SELECT to_jsonb(ct) - 'do_not_contact' - 'email' INTO before FROM contacts ct WHERE id = k2;
  UPDATE contacts SET email = 'left+1@acme.example' WHERE id = k2;
  PERFORM pg_temp.is(pg_temp.off(k2) AND before = (SELECT to_jsonb(ct) - 'do_not_contact' - 'email' FROM contacts ct WHERE id = k2), 'gets the address');
  k2 := pg_temp.made(NULL);
  PERFORM crm_update_contacts('oo-a', jsonb_build_array(jsonb_build_object('id', k2, 'email', 'left+2@acme.example')));
  PERFORM pg_temp.is(pg_temp.off(k2), 'crm_update_contacts');
  PERFORM crm_insert_contacts('oo-a', '[{"key":"x","name":"X","email":"left+3@acme.example"}]');
  PERFORM pg_temp.is((SELECT do_not_contact FROM contacts WHERE email = 'left+3@acme.example'), 'crm_insert_contacts');
  -- an opted-out contact that gets an address: that one too
  k2 := pg_temp.made(NULL);
  UPDATE contacts SET do_not_contact = true WHERE id = k2;
  UPDATE contacts SET email = 'late@acme.example' WHERE id = k2;
  PERFORM pg_temp.is((pg_temp.row_of('late@acme.example')).source = 'sellton', 'a late address');
  -- nothing in the table but the hash
  SELECT string_agg(column_name, ',' ORDER BY column_name) INTO t FROM information_schema.columns WHERE table_name = 'crm_opt_out_addresses';
  PERFORM pg_temp.is(t = 'address_hash,at,cleared_at,organization_id,source', 'columns: ' || t);
END $$;

-- 3. Taken off in Sellton
DO $$
DECLARE k uuid; k2 uuid; v jsonb; t0 timestamptz;
BEGIN
  PERFORM pg_temp.say(NULL, ARRAY['Crm+x@acme.example'], now());
  PERFORM pg_temp.is((pg_temp.row_of('crm@acme.example')).source = 'crm', 'read from a connector, nobody has it');
  k := pg_temp.made('crm@acme.example');
  PERFORM pg_temp.is(pg_temp.off(k), 'made later');
  t0 := clock_timestamp();
  PERFORM pg_sleep(0.002);
  UPDATE contacts SET do_not_contact = false WHERE id = k;
  PERFORM pg_temp.is((pg_temp.row_of('crm@acme.example')).cleared_at > t0 AND (SELECT opt_out_cleared_at > t0 FROM contacts WHERE id = k), 'cleared');
  PERFORM pg_temp.is(NOT pg_temp.off(pg_temp.made('crm+2@acme.example')), 'cleared for everybody');
  -- a late, older read; the same record read again in full, unchanged since: nothing
  v := pg_temp.say(NULL, ARRAY['crm@acme.example'], t0, t0 - interval '1 day');
  v := v || pg_temp.say(k, ARRAY['crm@acme.example'], t0, t0 - interval '1 day');
  PERFORM pg_temp.is(NOT pg_temp.off(k) AND (pg_temp.row_of('crm@acme.example')).cleared_at IS NOT NULL, 'an older read');
  PERFORM pg_temp.say(NULL, ARRAY['crm@acme.example'], clock_timestamp(), t0 - interval '1 day');
  PERFORM pg_temp.is(NOT pg_temp.off(k) AND (pg_temp.row_of('crm@acme.example')).cleared_at IS NOT NULL, 'unchanged there');
  -- it changed there since, and still says it: a new opt-out, also when the read was stamped early
  v := pg_temp.say(NULL, ARRAY['crm@acme.example'], t0, clock_timestamp());
  PERFORM pg_temp.is(pg_temp.off(k) AND (pg_temp.row_of('crm@acme.example')).cleared_at IS NULL AND jsonb_array_length(v->'set') = 2, 'a new opt-out: ' || v::text);
  -- Sellton's own was taken off, and the remote says it for the first time: taken, however old the record
  k2 := pg_temp.made('first@acme.example');
  UPDATE contacts SET do_not_contact = true WHERE id = k2;
  UPDATE contacts SET do_not_contact = false WHERE id = k2;
  PERFORM pg_temp.say(NULL, ARRAY['first@acme.example'], clock_timestamp(), '2026-01-01');
  PERFORM pg_temp.is(pg_temp.off(k2), 'said for the first time');
  -- one of two flags: still opted out, the address stays
  k2 := pg_temp.made('both@acme.example');
  UPDATE contacts SET do_not_contact = true, unsubscribed_at = now() WHERE id = k2;
  UPDATE contacts SET do_not_contact = false WHERE id = k2;
  PERFORM pg_temp.is((pg_temp.row_of('both@acme.example')).cleared_at IS NULL AND (SELECT opt_out_cleared_at IS NOT NULL FROM contacts WHERE id = k2), 'one of two');
  -- taken off and given another address in one write: the old one is off, the new one counts
  k2 := pg_temp.made('old@acme.example');
  UPDATE contacts SET do_not_contact = true WHERE id = k2;
  UPDATE contacts SET do_not_contact = false, email = 'left+9@acme.example' WHERE id = k2;
  PERFORM pg_temp.is(pg_temp.off(k2) AND (pg_temp.row_of('old@acme.example')).cleared_at IS NOT NULL
                     AND (pg_temp.row_of('left@acme.example')).cleared_at IS NULL, 'another address');
  -- a linked contact whose address here is another one: what the connector said before, of an unchanged record, sets nothing
  k2 := pg_temp.made('here@acme.example');
  PERFORM pg_temp.say(k2, ARRAY['there@acme.example'], now(), '2026-01-01');
  PERFORM pg_temp.is(pg_temp.off(k2), 'linked, another address');
  UPDATE contacts SET do_not_contact = false WHERE id = k2;
  PERFORM pg_temp.say(k2, ARRAY['there@acme.example'], clock_timestamp(), '2026-01-01');
  PERFORM pg_temp.is(NOT pg_temp.off(k2), 'linked, another address, unchanged there');
  PERFORM pg_temp.say(k2, ARRAY['there@acme.example'], '2026-01-01', clock_timestamp());
  PERFORM pg_temp.is(pg_temp.off(k2), 'linked, another address, changed there');
  -- a linked contact with no address
  k2 := pg_temp.made(NULL);
  t0 := clock_timestamp();
  PERFORM pg_temp.say(k2, '{}', t0);
  PERFORM pg_temp.is(pg_temp.off(k2), 'no address');
  UPDATE contacts SET do_not_contact = false WHERE id = k2;
  PERFORM pg_temp.say(k2, '{}', t0);
  PERFORM pg_temp.is(NOT pg_temp.off(k2), 'no address, an older read');
  PERFORM pg_temp.say(k2, '{}', clock_timestamp());
  PERFORM pg_temp.is(pg_temp.off(k2), 'no address, a newer read');
END $$;

-- 4. What a connector read: everybody who has one of the addresses; another workspace's contact never; shared addresses; a contact
-- that cannot be written is named and costs the others nothing
DO $$
DECLARE k uuid; k2 uuid; k3 uuid; v jsonb;
BEGIN
  k := pg_temp.made('a1@two.example'); k2 := pg_temp.made('a2@two.example'); k3 := pg_temp.made('a3@two.example', 'oo-b');
  v := pg_temp.say(NULL, ARRAY['A1@two.example', 'a2+x@two.example', 'a3@two.example'], now());
  PERFORM pg_temp.is(pg_temp.off(k) AND pg_temp.off(k2) AND NOT pg_temp.off(k3) AND jsonb_array_length(v->'set') = 2 AND v->'shared' = '[]', 'two addresses: ' || v::text);
  v := pg_temp.say(k3, ARRAY['a1@two.example'], now());
  PERFORM pg_temp.is(NOT pg_temp.off(k3), 'a link to another workspace');
  v := pg_temp.say(NULL, ARRAY['info@two.example'], now());
  PERFORM pg_temp.is(jsonb_array_length(v->'shared') = 1 AND NOT v::text LIKE '%two.example%', 'a role: ' || v::text);
  v := pg_temp.say(NULL, ARRAY['info@two.example'], clock_timestamp());
  PERFORM pg_temp.is(v->'shared' = '[]', 'once');
  v := crm_take_opt_outs('oo-a', '[{"emails":["b@two.example"]},{"emails":["B+1@two.example"]}]');
  PERFORM pg_temp.is(v->'shared'->0->>'person' = '0', 'two people: ' || v::text);
  k := pg_temp.made('n1@two.example'); k2 := pg_temp.made('n2@two.example');
  ALTER TABLE contacts ADD CONSTRAINT oo_never CHECK (email <> 'n1@two.example' OR NOT do_not_contact) NOT VALID;
  v := pg_temp.say(NULL, ARRAY['n1@two.example', 'n2@two.example'], now());
  PERFORM pg_temp.is(v->'refused'->0->>'id' = k::text AND v->'refused'->0->>'reason' = 'refused:23514' AND pg_temp.off(k2), 'refused: ' || v::text);
  ALTER TABLE contacts DROP CONSTRAINT oo_never;
  PERFORM pg_temp.is(crm_take_opt_outs('oo-a', '[{"emails":null,"contact_id":null,"read_at":null},{}]')->'set' = '[]', 'nothing said');
END $$;

-- 5. Never failing a write: the table refuses, the contact's write stands
DO $$
DECLARE k uuid;
BEGIN
  ALTER TABLE crm_opt_out_addresses ADD CONSTRAINT oo_none CHECK (source <> 'sellton') NOT VALID;
  k := pg_temp.made('fails@acme.example');
  UPDATE contacts SET do_not_contact = true WHERE id = k;
  PERFORM pg_temp.is(pg_temp.off(k) AND pg_temp.row_of('fails@acme.example') IS NULL, 'the write stands');
  ALTER TABLE crm_opt_out_addresses DROP CONSTRAINT oo_none;
END $$;

-- 6. The minute's look: a contact that was made while its address was being remembered; not one that was taken off since, not
-- Sellton's own (a write of one contact is that contact's)
DO $$
DECLARE k uuid; k2 uuid; k3 uuid;
BEGIN
  ALTER TABLE contacts DISABLE TRIGGER trg_crm_opt_out_address_made;
  PERFORM pg_temp.say(NULL, ARRAY['race@acme.example'], now());
  k := pg_temp.made('race@acme.example'); k2 := pg_temp.made('race+2@acme.example');
  UPDATE contacts SET opt_out_cleared_at = clock_timestamp() WHERE id = k2;
  k3 := pg_temp.made('raceown@acme.example');
  INSERT INTO crm_opt_out_addresses (organization_id, address_hash, source) VALUES ('oo-a', crm_opt_out_hash('oo-a', 'raceown@acme.example'), 'sellton');
  ALTER TABLE contacts ENABLE TRIGGER trg_crm_opt_out_address_made;
  PERFORM crm_look_for_opt_outs();
  PERFORM pg_temp.is(pg_temp.off(k) AND NOT pg_temp.off(k2) AND NOT pg_temp.off(k3), 'the look');
END $$;

-- 7. G1 to G4
DO $$
DECLARE c crm_connections; c2 crm_connections; p uuid[]; n integer; t text; k uuid;
BEGIN
  INSERT INTO crm_providers (provider, display_name, is_crm) VALUES ('oo_first', 'First', true), ('oo_second', 'Second', true);
  c := crm_connect('oo-a', 'oo_first', '1', 'api_token', '{}', 'oo-u1');
  c2 := crm_connect('oo-a', 'oo_second', '2', 'api_token', '{}', 'oo-u1');
  FOR i IN 1..4 LOOP p := p || pg_temp.made(NULL); END LOOP;
  -- 1 and 2 are one through the first, 2, 3 and 4 through the second
  INSERT INTO crm_external_ids (organization_id, connection_id, object, sellton_id, remote_id, merged_into_remote_id, remote_deleted_at) VALUES
    ('oo-a', c.id, 'person', p[1], '1', '2', now()), ('oo-a', c.id, 'person', p[2], '2', NULL, NULL),
    ('oo-a', c2.id, 'person', p[2], 's2', 's3', now()), ('oo-a', c2.id, 'person', p[4], 's4', 's3', now()), ('oo-a', c2.id, 'person', p[3], 's3', NULL, NULL);
  -- G1: the connection comes back while the note is open; the note then says it left them out, and the next look takes them
  UPDATE crm_connections SET status = 'disconnected' WHERE id = c2.id;
  UPDATE contacts SET do_not_contact = true WHERE id = p[1];
  PERFORM crm_carry_opt_out_note(id) FROM crm_opt_out_notes WHERE done_at IS NULL;
  PERFORM pg_temp.is(pg_temp.off(p[2]) AND NOT pg_temp.off(p[3]) AND (SELECT cardinality(missed) = 2 FROM crm_opt_out_notes), 'left out');
  PERFORM crm_look_for_opt_outs();
  PERFORM pg_temp.is((SELECT done_at IS NOT NULL AND cardinality(missed) = 2 FROM crm_opt_out_notes), 'still disconnected');
  UPDATE contacts SET do_not_contact = true WHERE id = p[4];    -- G4: cleared by hand while it is away
  UPDATE contacts SET do_not_contact = false WHERE id = p[4];
  UPDATE crm_connections SET status = 'active' WHERE id = c2.id;   -- G2: no work in this write
  PERFORM pg_temp.is((SELECT count(*) FROM crm_opt_out_notes WHERE done_at IS NULL AND contact_id = p[1]) = 0, 'the connect does nothing');
  PERFORM crm_look_for_opt_outs();
  PERFORM crm_carry_opt_out_note(id) FROM crm_opt_out_notes WHERE done_at IS NULL ORDER BY id;
  PERFORM pg_temp.is(pg_temp.off(p[3]) AND NOT pg_temp.off(p[4]) AND NOT EXISTS (SELECT 1 FROM crm_opt_out_notes WHERE missed IS NOT NULL OR done_at IS NULL), 'carried after');
  -- one that cannot be reached although its connection is there is looked at every ten minutes
  UPDATE crm_opt_out_notes SET missed = ARRAY[p[1]] WHERE contact_id = p[1];
  DELETE FROM crm_external_ids WHERE connection_id = c.id AND remote_id = '2';
  UPDATE contacts SET do_not_contact = false WHERE id = ANY (p);
  UPDATE crm_external_ids SET merged_into_remote_id = NULL, remote_deleted_at = NULL WHERE connection_id = c.id;
  PERFORM crm_look_for_opt_outs();
  PERFORM pg_temp.is((SELECT done_at IS NOT NULL AND run_after = now() + interval '10 minutes' FROM crm_opt_out_notes WHERE contact_id = p[1]), 'ten minutes');
  INSERT INTO crm_external_ids (organization_id, connection_id, object, sellton_id, remote_id) VALUES ('oo-a', c.id, 'person', p[2], '2');
  UPDATE crm_external_ids SET merged_into_remote_id = '2', remote_deleted_at = now() WHERE connection_id = c.id AND remote_id = '1';
  -- G3: unsubscribed and deleted before the note is read
  DELETE FROM crm_opt_out_notes;
  UPDATE contacts SET unsubscribed_at = '2026-11-05T00:00:00Z' WHERE id = p[1];
  DELETE FROM contacts WHERE id = p[1];
  t := crm_carry_opt_out_note((SELECT id FROM crm_opt_out_notes WHERE done_at IS NULL));
  SELECT count(*) INTO n FROM contacts WHERE id = ANY (p) AND unsubscribed_at = '2026-11-05T00:00:00Z' AND NOT do_not_contact;
  PERFORM pg_temp.is(t = 'carried' AND n = 3, format('gone: %s %s', t, n));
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

-- 9. Rights
DO $$
DECLARE t text;
BEGIN
  FOREACH t IN ARRAY ARRAY['crm_opt_out_address()', 'crm_take_opt_outs(text, jsonb)', 'crm_look_for_opt_outs()'] LOOP
    PERFORM pg_temp.is(NOT has_function_privilege('anon', 'public.' || t, 'EXECUTE') AND NOT has_function_privilege('authenticated', 'public.' || t, 'EXECUTE')
                       AND has_function_privilege('service_role', 'public.' || t, 'EXECUTE'), 'rights of ' || t);
  END LOOP;
  PERFORM pg_temp.is(NOT has_table_privilege('anon', 'crm_opt_out_addresses', 'SELECT') AND NOT has_table_privilege('authenticated', 'crm_opt_out_addresses', 'SELECT')
                     AND has_table_privilege('service_role', 'crm_opt_out_addresses', 'DELETE')
                     AND (SELECT relrowsecurity FROM pg_class WHERE oid = 'public.crm_opt_out_addresses'::regclass), 'rights of the table');
  DELETE FROM organization WHERE id = 'oo-b';
  PERFORM pg_temp.is(NOT EXISTS (SELECT 1 FROM crm_opt_out_addresses WHERE organization_id = 'oo-b'), 'goes with its workspace');
END $$;
ROLLBACK;
