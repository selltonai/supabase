\set ON_ERROR_STOP on

-- 571 (PLAN_CRM_AUTO_LISTS_2026_12_18.md build 1): the everything list of a connection, the list of a file import, the
-- read-only rule, the copy, and that deleting a CRM list never deletes a company or a person.
-- Run with tests/run-crm-auto-lists-contract.sh. Everything rolls back.
BEGIN;
SET LOCAL TIME ZONE 'UTC';
INSERT INTO organization (id, name) VALUES ('al-a', 'A'), ('al-b', 'B');
INSERT INTO "user" (id, email) VALUES ('al-u1', 'ada@example.com');
INSERT INTO user_organizations (user_id, organization_id, role) VALUES ('al-u1', 'al-a', 'org:admin');

-- the member keys as on stage (ON DELETE CASCADE); a database that has them keeps its own
DO $$
DECLARE k text[];
BEGIN
  FOREACH k SLICE 1 IN ARRAY ARRAY[['list_id', 'crm_lists'], ['company_id', 'companies'], ['contact_id', 'contacts']] LOOP
    IF NOT EXISTS (SELECT 1 FROM pg_constraint WHERE conrelid = 'public.crm_list_members'::regclass AND contype = 'f'
                   AND conname = 'crm_list_members_' || k[1] || '_fkey') THEN
      EXECUTE format('ALTER TABLE public.crm_list_members ADD CONSTRAINT %I FOREIGN KEY (%I) REFERENCES public.%I(id) ON DELETE CASCADE',
                     'crm_list_members_' || k[1] || '_fkey', k[1], k[2]);
    END IF;
  END LOOP;
END $$;

CREATE FUNCTION pg_temp.expect(p_what text, p_got text, p_want text) RETURNS void LANGUAGE plpgsql AS $$
BEGIN IF p_got IS DISTINCT FROM p_want THEN RAISE EXCEPTION '%: got %, want %', p_what, p_got, p_want; END IF; END $$;

-- 1. The checks: a CRM list has its kind, only a CRM list has one ---------------------------------------------------------
DO $$
BEGIN
  BEGIN
    INSERT INTO crm_lists (organization_id, name, source) VALUES ('al-a', 'x', 'crm');
    RAISE EXCEPTION 'a crm list without its kind must be refused';
  EXCEPTION WHEN check_violation THEN NULL;
  END;
  BEGIN
    INSERT INTO crm_lists (organization_id, name, source, auto_kind) VALUES ('al-a', 'x', 'manual', 'crm_all');
    RAISE EXCEPTION 'a manual list with a CRM kind must be refused';
  EXCEPTION WHEN check_violation THEN NULL;
  END;
END $$;

-- 2. The everything list ----------------------------------------------------------------------------------------------------
DO $$
DECLARE
  c uuid; c2 uuid; run uuid; l uuid; got jsonb; n integer; hint text;
  co1 uuid; co2 uuid; co3 uuid; co4 uuid; co5 uuid; co6 uuid; p1 uuid; p2 uuid; p3 uuid; p4 uuid; other uuid;
  companies_before integer; contacts_before integer;
BEGIN
  INSERT INTO crm_connections (organization_id, provider, status, auth_type, remote_account_id, created_by)
  VALUES ('al-a', 'hubspot', 'active', 'oauth', 'portal-1', 'al-u1') RETURNING id INTO c;
  INSERT INTO companies (organization_id, name) VALUES ('al-a', 'Live') RETURNING id INTO co1;
  INSERT INTO companies (organization_id, name) VALUES ('al-a', 'Also live') RETURNING id INTO co2;
  INSERT INTO companies (organization_id, name) VALUES ('al-a', 'Third') RETURNING id INTO co3;
  INSERT INTO companies (organization_id, name) VALUES ('al-a', 'Deleted there') RETURNING id INTO co4;
  INSERT INTO companies (organization_id, name) VALUES ('al-a', 'Merged away') RETURNING id INTO co5;
  INSERT INTO companies (organization_id, name) VALUES ('al-a', 'Private') RETURNING id INTO co6;
  INSERT INTO companies (organization_id, name) VALUES ('al-b', 'Other workspace') RETURNING id INTO other;
  INSERT INTO contacts (organization_id, name) VALUES ('al-a', 'At Live') RETURNING id INTO p1;
  INSERT INTO contacts (organization_id, name) VALUES ('al-a', 'No company') RETURNING id INTO p2;
  INSERT INTO contacts (organization_id, name) VALUES ('al-a', 'At a deleted one') RETURNING id INTO p3;
  INSERT INTO contacts (organization_id, name) VALUES ('al-a', 'Not linked') RETURNING id INTO p4;
  INSERT INTO company_contacts (organization_id, company_id, contact_id) VALUES ('al-a', co1, p1), ('al-a', co4, p3);
  INSERT INTO crm_external_ids (organization_id, connection_id, object, sellton_id, remote_id, remote_deleted_at,
                                merged_into_remote_id, private_remote_at)
  VALUES ('al-a', c, 'company', co1, 'c1', NULL, NULL, NULL), ('al-a', c, 'company', co2, 'c2', NULL, NULL, NULL),
         ('al-a', c, 'company', co3, 'c3', NULL, NULL, NULL), ('al-a', c, 'company', co4, 'c4', now(), NULL, NULL),
         ('al-a', c, 'company', co5, 'c5', NULL, 'c1', NULL), ('al-a', c, 'company', co6, 'c6', NULL, NULL, now()),
         ('al-a', c, 'person', p1, 'p1', NULL, NULL, NULL), ('al-a', c, 'person', p2, 'p2', NULL, NULL, NULL),
         ('al-a', c, 'person', p3, 'p3', NULL, NULL, NULL);

  got := crm_all_list_refresh('al-a', c);
  l := (got->>'list_id')::uuid;
  PERFORM pg_temp.expect('first refresh adds', got->>'added', '6');
  PERFORM pg_temp.expect('the name', (SELECT name FROM crm_lists WHERE id = l), 'HubSpot: everything');
  PERFORM pg_temp.expect('the kind', (SELECT source || '/' || auto_kind FROM crm_lists WHERE id = l), 'crm/crm_all');
  PERFORM pg_temp.expect('the person', (SELECT user_id FROM crm_lists WHERE id = l), 'al-u1');
  PERFORM pg_temp.expect('row_count', (SELECT row_count FROM crm_lists WHERE id = l)::text, '6');
  PERFORM pg_temp.expect('synced', (SELECT (synced_at IS NOT NULL)::text FROM crm_lists WHERE id = l), 'true');
  -- the live companies and every live person, also the one at a member company: the list names who is on it (Modal #834)
  PERFORM pg_temp.expect('members', (SELECT string_agg(coalesce(c2.name, p.name), ',' ORDER BY coalesce(c2.name, p.name))
                                       FROM crm_list_members m LEFT JOIN companies c2 ON c2.id = m.company_id
                                       LEFT JOIN contacts p ON p.id = m.contact_id WHERE m.list_id = l),
                         'Also live,At Live,At a deleted one,Live,No company,Third');
  PERFORM pg_temp.expect('member source', (SELECT string_agg(DISTINCT source, ',') FROM crm_list_members WHERE list_id = l), 'crm');
  PERFORM pg_temp.expect('never a home list', (SELECT count(*) FROM companies WHERE crm_list_id = l::text)::text, '0');

  -- again: nothing changes, the same list
  got := crm_all_list_refresh('al-a', c);
  PERFORM pg_temp.expect('second refresh', got->>'list_id' || '/' || (got->>'added') || '/' || (got->>'removed'), l || '/0/0');
  PERFORM pg_temp.expect('one list', (SELECT count(*) FROM crm_lists WHERE connection_id = c)::text, '1');

  -- a company deleted in the CRM leaves the list and stays in Sellton (E3); a new one joins (E2)
  UPDATE crm_external_ids SET remote_deleted_at = now() WHERE connection_id = c AND remote_id = 'c2';
  INSERT INTO crm_external_ids (organization_id, connection_id, object, sellton_id, remote_id)
  VALUES ('al-a', c, 'person', p4, 'p4');
  got := crm_all_list_refresh('al-a', c);
  PERFORM pg_temp.expect('a leave and a join', (got->>'added') || '/' || (got->>'removed'), '1/1');
  PERFORM pg_temp.expect('the company stays', (SELECT count(*) FROM companies WHERE id = co2)::text, '1');
  -- a company deleted in Sellton: its member row goes by the key, the next refresh does not bring it back
  DELETE FROM companies WHERE id = co3;
  got := crm_all_list_refresh('al-a', c);
  PERFORM pg_temp.expect('a Sellton delete', (got->>'added') || '/' || (got->>'removed'), '0/0');
  PERFORM pg_temp.expect('row_count after', (SELECT row_count FROM crm_lists WHERE id = l)::text, '5');

  -- no hand edit lands in it, and a crm row lands in no other list
  BEGIN
    INSERT INTO crm_list_members (list_id, organization_id, company_id, source) VALUES (l, 'al-a', co6, 'manual');
    RAISE EXCEPTION 'a hand add to a CRM list must be refused';
  EXCEPTION WHEN SQLSTATE '22023' THEN
    GET STACKED DIAGNOSTICS hint = PG_EXCEPTION_DETAIL;
    PERFORM pg_temp.expect('the hand add refusal', hint, 'crm_list_read_only');
  END;
  INSERT INTO crm_lists (organization_id, name, source) VALUES ('al-a', 'Mine', 'manual') RETURNING id INTO c2;
  BEGIN
    INSERT INTO crm_list_members (list_id, organization_id, company_id, source) VALUES (c2, 'al-a', co6, 'crm');
    RAISE EXCEPTION 'a crm row in a manual list must be refused';
  EXCEPTION WHEN SQLSTATE '22023' THEN NULL;
  END;
  INSERT INTO crm_list_members (list_id, organization_id, company_id, source) VALUES (c2, 'al-a', co6, 'manual');

  -- the copy: a manual list with the same members, editable; nothing else is copied here
  got := crm_list_copy('al-a', l, '  My copy  ', 'al-u1');
  PERFORM pg_temp.expect('copy count', got->>'row_count', '5');
  PERFORM pg_temp.expect('copy list', (SELECT name || '/' || source || '/' || row_count || '/' || coalesce(auto_kind, '-')
                                         FROM crm_lists WHERE id = (got->>'list_id')::uuid), 'My copy/manual/5/-');
  INSERT INTO crm_list_members (list_id, organization_id, company_id, source)
  VALUES ((got->>'list_id')::uuid, 'al-a', co6, 'manual');
  BEGIN
    PERFORM crm_list_copy('al-a', c2, 'x', 'al-u1');
    RAISE EXCEPTION 'only a CRM list is copied here';
  EXCEPTION WHEN SQLSTATE '22023' THEN NULL;
  END;
  BEGIN
    PERFORM crm_list_copy('al-a', l, '  ', 'al-u1');
    RAISE EXCEPTION 'a copy needs a name';
  EXCEPTION WHEN SQLSTATE '22023' THEN NULL;
  END;

  -- deleting the CRM list removes the list and its member rows only, and turns its switch off (L9)
  SELECT count(*) INTO companies_before FROM companies WHERE organization_id = 'al-a';
  SELECT count(*) INTO contacts_before FROM contacts WHERE organization_id = 'al-a';
  DELETE FROM crm_lists WHERE id = l;
  PERFORM pg_temp.expect('companies kept', (SELECT count(*) FROM companies WHERE organization_id = 'al-a')::text, companies_before::text);
  PERFORM pg_temp.expect('people kept', (SELECT count(*) FROM contacts WHERE organization_id = 'al-a')::text, contacts_before::text);
  PERFORM pg_temp.expect('member rows gone', (SELECT count(*) FROM crm_list_members WHERE list_id = l)::text, '0');
  PERFORM pg_temp.expect('switch off', (SELECT crm_switch_on(settings, 'list_everything')::text FROM crm_connections WHERE id = c), 'false');
  got := crm_all_list_refresh('al-a', c);
  PERFORM pg_temp.expect('off: no list', got->>'skipped', 'switched_off');
  -- on again: made at the next refresh; off: removed
  PERFORM crm_set_connection_switch('al-a', c, 'list_everything', true, 'al-u1');
  got := crm_all_list_refresh('al-a', c);
  l := (got->>'list_id')::uuid;
  PERFORM pg_temp.expect('on again', (SELECT row_count FROM crm_lists WHERE id = l)::text, '5');
  PERFORM crm_set_connection_switch('al-a', c, 'list_everything', false, 'al-u1');
  got := crm_all_list_refresh('al-a', c);
  -- R4 (merge plan 2026-12-19, Borce O8): off keeps the list, frozen; it no longer removes it
  PERFORM pg_temp.expect('off freezes', got->>'list_id' || '/' || (got->>'frozen'), l || '/true');
  PERFORM pg_temp.expect('off: the list stays', (SELECT count(*) FROM crm_lists WHERE connection_id = c)::text, '1');
  PERFORM crm_set_connection_switch('al-a', c, 'list_everything', true, 'al-u1');
  l := (crm_all_list_refresh('al-a', c)->>'list_id')::uuid;

  -- disconnected: frozen with its last members (L13); a new connection to the same account takes it up, no second list
  UPDATE crm_connections SET status = 'disconnected', disconnected_at = now() WHERE id = c;
  got := crm_all_list_refresh('al-a', c);
  PERFORM pg_temp.expect('frozen', (SELECT (frozen_at IS NOT NULL)::text || '/' || sync_error || '/' || row_count FROM crm_lists WHERE id = l),
                         'true/disconnected/5');
  INSERT INTO crm_connections (organization_id, provider, status, auth_type, remote_account_id, created_by)
  VALUES ('al-a', 'hubspot', 'active', 'oauth', 'portal-1', 'al-u1') RETURNING id INTO c2;
  INSERT INTO crm_external_ids (organization_id, connection_id, object, sellton_id, remote_id)
  VALUES ('al-a', c2, 'company', co1, 'c1');
  got := crm_all_list_refresh('al-a', c2);
  PERFORM pg_temp.expect('taken up', got->>'list_id', l::text);
  PERFORM pg_temp.expect('kept in step again', (SELECT (frozen_at IS NULL)::text || '/' || connection_id || '/' || row_count FROM crm_lists WHERE id = l),
                         'true/' || c2 || '/1');
  PERFORM pg_temp.expect('still one list', (SELECT count(*) FROM crm_lists WHERE organization_id = 'al-a' AND auto_kind = 'crm_all')::text, '1');

  -- the file connection gets no everything list
  got := crm_all_list_refresh('al-a', (SELECT id FROM crm_ensure_csv_connection('al-a')));
  PERFORM pg_temp.expect('no list for files', got->>'skipped', 'not_a_crm');
  -- another workspace's connection is not this one's
  PERFORM pg_temp.expect('other workspace', crm_all_list_refresh('al-b', c2)->>'skipped', 'no_connection');
END $$;

-- 3. crm_auto_list_apply (for the mirrors of build 2) ------------------------------------------------------------------------
DO $$
DECLARE
  c uuid; l uuid; m uuid; a1 uuid; a2 uuid; p1 uuid; other uuid; got jsonb;
BEGIN
  INSERT INTO crm_connections (organization_id, provider, status, auth_type, created_by)
  VALUES ('al-b', 'pipedrive', 'active', 'api_token', 'al-u1') RETURNING id INTO c;
  INSERT INTO crm_lists (organization_id, name, source, auto_kind, connection_id, remote_list_id, remote_kind)
  VALUES ('al-b', 'Pipedrive: Partners', 'crm', 'crm_mirror', c, '42', 'company') RETURNING id INTO l;
  INSERT INTO companies (organization_id, name) VALUES ('al-b', 'A1') RETURNING id INTO a1;
  INSERT INTO companies (organization_id, name) VALUES ('al-b', 'A2') RETURNING id INTO a2;
  INSERT INTO contacts (organization_id, name) VALUES ('al-b', 'P1') RETURNING id INTO p1;
  SELECT id INTO other FROM companies WHERE organization_id = 'al-a' LIMIT 1;
  got := crm_auto_list_apply('al-b', l, ARRAY[a1, a2, a1, other], ARRAY[p1], NULL, NULL);
  PERFORM pg_temp.expect('apply adds this workspace only, once', got->>'added', '3');
  got := crm_auto_list_apply('al-b', l, ARRAY[a1], NULL, ARRAY[a2], ARRAY[p1]);
  PERFORM pg_temp.expect('apply again', (got->>'added') || '/' || (got->>'removed'), '0/2');
  PERFORM pg_temp.expect('apply row_count', (SELECT row_count FROM crm_lists WHERE id = l)::text, '1');
  BEGIN
    INSERT INTO crm_lists (organization_id, name, source, auto_kind, connection_id, remote_list_id)
    VALUES ('al-b', 'twice', 'crm', 'crm_mirror', c, '42');
    RAISE EXCEPTION 'one list per remote list of a connection';
  EXCEPTION WHEN unique_violation THEN NULL;
  END;
  INSERT INTO crm_lists (organization_id, name, source) VALUES ('al-b', 'Hand made', 'manual') RETURNING id INTO m;
  BEGIN
    PERFORM crm_auto_list_apply('al-b', m, ARRAY[a1], NULL, NULL, NULL);
    RAISE EXCEPTION 'apply works on CRM lists only';
  EXCEPTION WHEN SQLSTATE '22023' THEN NULL;
  END;
  PERFORM pg_temp.expect('apply on a missing list', crm_auto_list_apply('al-b', gen_random_uuid(), NULL, NULL, NULL, NULL)->>'list_found', 'false');
END $$;

-- 4. The list of a file import, and its undo ---------------------------------------------------------------------------------
DO $$
DECLARE
  conn uuid; run uuid; imp uuid; l uuid; got jsonb; k1 uuid; k2 uuid; k3 uuid; q1 uuid; q2 uuid;
BEGIN
  SELECT id INTO conn FROM crm_ensure_csv_connection('al-a');
  INSERT INTO crm_sync_runs (organization_id, connection_id, mode, objects) VALUES ('al-a', conn, 'first_import', ARRAY['company', 'person'])
  RETURNING id INTO run;
  INSERT INTO crm_imports (organization_id, kind, object, status, run_id, file_path, file_name, created_by)
  VALUES ('al-a', 'import', 'person', 'running', run, 'f.csv', 'leads.csv', 'al-u1') RETURNING id INTO imp;
  INSERT INTO companies (organization_id, name) VALUES ('al-a', 'K1') RETURNING id INTO k1;
  INSERT INTO companies (organization_id, name) VALUES ('al-a', 'K2') RETURNING id INTO k2;
  INSERT INTO companies (organization_id, name) VALUES ('al-a', 'K3 skipped') RETURNING id INTO k3;
  INSERT INTO contacts (organization_id, name) VALUES ('al-a', 'Q1 at K1') RETURNING id INTO q1;
  INSERT INTO contacts (organization_id, name) VALUES ('al-a', 'Q2 alone') RETURNING id INTO q2;
  INSERT INTO company_contacts (organization_id, company_id, contact_id) VALUES ('al-a', k1, q1);
  INSERT INTO crm_external_ids (organization_id, connection_id, object, sellton_id, remote_id, created_run_id)
  VALUES ('al-a', conn, 'company', k1, 'n:k1', run), ('al-a', conn, 'company', k2, 'n:k2', NULL),
         ('al-a', conn, 'company', k3, 'n:k3', NULL), ('al-a', conn, 'person', q1, 'e:q1', run),
         ('al-a', conn, 'person', q2, 'e:q2', run);
  INSERT INTO crm_sync_records (organization_id, connection_id, run_id, object, remote_id, outcome, resolved_at)
  VALUES ('al-a', conn, run, 'company', 'n:k1', 'created', now()), ('al-a', conn, run, 'company', 'n:k2', 'matched', now()),
         ('al-a', conn, run, 'company', 'n:k3', 'skipped', now()), ('al-a', conn, run, 'person', 'e:q1', 'created', now()),
         ('al-a', conn, run, 'person', 'e:q2', 'created', now());

  PERFORM pg_temp.expect('not done: no list', crm_import_list_make('al-a', imp)->>'skipped', 'not_done');
  UPDATE crm_imports SET status = 'done', finished_at = '2026-12-18T10:00:00Z', undo_until = now() + interval '7 days' WHERE id = imp;
  got := crm_import_list_make('al-a', imp);
  l := (got->>'list_id')::uuid;
  PERFORM pg_temp.expect('import list counts', (got->>'companies') || '/' || (got->>'people'), '2/2');
  PERFORM pg_temp.expect('import list', (SELECT name || '/' || auto_kind || '/' || remote_list_id || '/' || remote_kind || '/' || row_count || '/' || user_id
                                          FROM crm_lists WHERE id = l), 'Import: leads.csv, 18 Dec 2026/crm_import/' || imp || '/person/4/al-u1');
  PERFORM pg_temp.expect('import again', crm_import_list_make('al-a', imp)->>'made', 'false');
  PERFORM pg_temp.expect('one import list', (SELECT count(*) FROM crm_lists WHERE auto_kind = 'crm_import' AND remote_list_id = imp::text)::text, '1');
  -- the undo removes the list, never through it a record
  UPDATE crm_imports SET status = 'undoing' WHERE id = imp;
  PERFORM pg_temp.expect('undo removes it', (SELECT count(*) FROM crm_lists WHERE id = l)::text, '0');
  PERFORM pg_temp.expect('records stay', (SELECT count(*) FROM companies WHERE id IN (k1, k2, k3))::text, '3');
END $$;

-- 5. R1 (merge plan 2026-12-19): a disconnect by an UPDATE of the status alone freezes the list; back to active, one
--    refresh keeps the same list in step again ---------------------------------------------------------------------------
DO $$
DECLARE
  c uuid; d uuid; l uuid; ld uuid; co uuid; co2 uuid; p uuid; got jsonb;
BEGIN
  INSERT INTO organization (id, name) VALUES ('al-c', 'C'), ('al-c2', 'C2');
  INSERT INTO crm_connections (organization_id, provider, status, auth_type, remote_account_id, created_by)
  VALUES ('al-c', 'pipedrive', 'active', 'api_token', 'acct-c', 'al-u1') RETURNING id INTO c;
  INSERT INTO crm_connections (organization_id, provider, status, auth_type, remote_account_id, created_by)
  VALUES ('al-c2', 'pipedrive', 'active', 'api_token', 'acct-c2', 'al-u1') RETURNING id INTO d;
  INSERT INTO companies (organization_id, name) VALUES ('al-c', 'R1 company') RETURNING id INTO co;
  INSERT INTO companies (organization_id, name) VALUES ('al-c', 'R1 later') RETURNING id INTO co2;
  INSERT INTO contacts (organization_id, name) VALUES ('al-c', 'R1 person') RETURNING id INTO p;
  INSERT INTO crm_external_ids (organization_id, connection_id, object, sellton_id, remote_id)
  VALUES ('al-c', c, 'company', co, 'r1-c'), ('al-c', c, 'person', p, 'r1-p');
  l := (crm_all_list_refresh('al-c', c)->>'list_id')::uuid;
  ld := (crm_all_list_refresh('al-c2', d)->>'list_id')::uuid;
  PERFORM pg_temp.expect('R1 made', (SELECT row_count || '/' || (frozen_at IS NULL) FROM crm_lists WHERE id = l), '2/true');

  -- the disconnect: no refresh is called
  UPDATE crm_connections SET status = 'disconnected' WHERE id = c;
  PERFORM pg_temp.expect('R1 frozen by the status alone',
                         (SELECT (frozen_at IS NOT NULL)::text || '/' || sync_error || '/' || row_count FROM crm_lists WHERE id = l),
                         'true/disconnected/2');
  PERFORM pg_temp.expect('R1 members kept', (SELECT count(*) FROM crm_list_members WHERE list_id = l)::text, '2');
  PERFORM pg_temp.expect('R1 another workspace untouched', (SELECT (frozen_at IS NULL)::text FROM crm_lists WHERE id = ld), 'true');

  -- back to active, a new link, one refresh: the same list, kept in step
  UPDATE crm_connections SET status = 'active' WHERE id = c;
  INSERT INTO crm_external_ids (organization_id, connection_id, object, sellton_id, remote_id)
  VALUES ('al-c', c, 'company', co2, 'r1-c2');
  got := crm_all_list_refresh('al-c', c);
  PERFORM pg_temp.expect('R1 same list', got->>'list_id', l::text);
  PERFORM pg_temp.expect('R1 kept in step again',
                         (SELECT (frozen_at IS NULL)::text || '/' || coalesce(sync_error, '-') || '/' || row_count FROM crm_lists WHERE id = l),
                         'true/-/3');
  PERFORM pg_temp.expect('R1 one list', (SELECT count(*) FROM crm_lists WHERE connection_id = c)::text, '1');
END $$;

-- 6. R2: crm_list_delete_preview and crm_list_delete_batch count and delete no record of a CRM list, even with a company
--    planted with it as its home list; a hand-made list is counted and deleted as before ------------------------------
DO $$
DECLARE
  c uuid; l uuid; m uuid; co uuid; co2 uuid; p uuid; got jsonb; companies_before integer; contacts_before integer;
BEGIN
  INSERT INTO organization (id, name) VALUES ('al-d', 'D');
  INSERT INTO crm_connections (organization_id, provider, status, auth_type, remote_account_id, created_by)
  VALUES ('al-d', 'hubspot', 'active', 'oauth', 'portal-d', 'al-u1') RETURNING id INTO c;
  INSERT INTO companies (organization_id, name) VALUES ('al-d', 'R2 company') RETURNING id INTO co;
  INSERT INTO contacts (organization_id, name) VALUES ('al-d', 'R2 person') RETURNING id INTO p;
  INSERT INTO company_contacts (organization_id, company_id, contact_id) VALUES ('al-d', co, p);
  INSERT INTO crm_external_ids (organization_id, connection_id, object, sellton_id, remote_id)
  VALUES ('al-d', c, 'company', co, 'r2-c'), ('al-d', c, 'person', p, 'r2-p');
  l := (crm_all_list_refresh('al-d', c)->>'list_id')::uuid;
  UPDATE companies SET crm_list_id = l::text WHERE id = co;   -- planted: no caller writes this for a CRM list

  got := crm_list_delete_preview('al-d', l);
  PERFORM pg_temp.expect('R2 preview', (got->>'list_found') || '/' || (got->>'companies') || '/' || (got->>'contacts'), 'true/0/0');
  SELECT count(*) INTO companies_before FROM companies WHERE organization_id = 'al-d';
  SELECT count(*) INTO contacts_before FROM contacts WHERE organization_id = 'al-d';
  got := crm_list_delete_batch('al-d', l, 100);
  PERFORM pg_temp.expect('R2 batch', (got->>'deleted_companies') || '/' || (got->>'deleted_contacts') || '/' || (got->>'list_removed'), '0/0/true');
  PERFORM pg_temp.expect('R2 list gone', (SELECT count(*) FROM crm_lists WHERE id = l)::text, '0');
  PERFORM pg_temp.expect('R2 companies kept', (SELECT count(*) FROM companies WHERE organization_id = 'al-d')::text, companies_before::text);
  PERFORM pg_temp.expect('R2 people kept', (SELECT count(*) FROM contacts WHERE organization_id = 'al-d')::text, contacts_before::text);
  PERFORM pg_temp.expect('R2 a second batch finds no list', crm_list_delete_batch('al-d', l, 100)->>'list_found', 'false');

  -- control: a hand-made list is the 400 behaviour, unchanged
  INSERT INTO crm_lists (organization_id, name, source) VALUES ('al-d', 'Hand made', 'csv_import') RETURNING id INTO m;
  INSERT INTO companies (organization_id, name, crm_list_id) VALUES ('al-d', 'R2 home list', m::text) RETURNING id INTO co2;
  PERFORM pg_temp.expect('R2 control preview', crm_list_delete_preview('al-d', m)->>'companies', '1');
  PERFORM pg_temp.expect('R2 control batch', crm_list_delete_batch('al-d', m, 100)->>'deleted_companies', '1');
  PERFORM pg_temp.expect('R2 control deleted', (SELECT count(*) FROM companies WHERE id = co2)::text, '0');
END $$;

-- 7. R4: off keeps the same list frozen (a signals watch keeps finding it); on takes it up; a hand delete still deletes
--    it and turns the switch off --------------------------------------------------------------------------------------
DO $$
DECLARE
  c uuid; l uuid; co uuid; co2 uuid; got jsonb; companies_before integer;
BEGIN
  INSERT INTO organization (id, name) VALUES ('al-e', 'E');
  INSERT INTO user_organizations (user_id, organization_id, role) VALUES ('al-u1', 'al-e', 'org:admin');
  INSERT INTO crm_connections (organization_id, provider, status, auth_type, remote_account_id, created_by)
  VALUES ('al-e', 'hubspot', 'active', 'oauth', 'portal-e', 'al-u1') RETURNING id INTO c;
  INSERT INTO companies (organization_id, name) VALUES ('al-e', 'R4 company') RETURNING id INTO co;
  INSERT INTO companies (organization_id, name) VALUES ('al-e', 'R4 joins while off') RETURNING id INTO co2;
  INSERT INTO crm_external_ids (organization_id, connection_id, object, sellton_id, remote_id)
  VALUES ('al-e', c, 'company', co, 'r4-c');
  l := (crm_all_list_refresh('al-e', c)->>'list_id')::uuid;
  INSERT INTO organization_settings (organization_id) VALUES ('al-e') ON CONFLICT (organization_id) DO NOTHING;
  UPDATE organization_settings
     SET general_settings = jsonb_build_object('signals', jsonb_build_object('enabled', true, 'list_ids', jsonb_build_array(l::text)))
   WHERE organization_id = 'al-e';
  PERFORM pg_temp.expect('R4 watched', (SELECT count(*) FROM signal_scope_companies('al-e', true) s WHERE s.company_id = co)::text, '1');

  -- off: the same list, frozen, its members kept; a link made while off does not join
  PERFORM crm_set_connection_switch('al-e', c, 'list_everything', false, 'al-u1');
  got := crm_all_list_refresh('al-e', c);
  PERFORM pg_temp.expect('R4 off freezes', (got->>'list_id') || '/' || (got->>'frozen'), l || '/true');
  INSERT INTO crm_external_ids (organization_id, connection_id, object, sellton_id, remote_id)
  VALUES ('al-e', c, 'company', co2, 'r4-c2');
  got := crm_all_list_refresh('al-e', c);
  PERFORM pg_temp.expect('R4 off: frozen, last members',
                         (SELECT (frozen_at IS NOT NULL)::text || '/' || sync_error || '/' || row_count FROM crm_lists WHERE id = l),
                         'true/switched_off/1');
  PERFORM pg_temp.expect('R4 off: still watched', (SELECT count(*) FROM signal_scope_companies('al-e', true) s WHERE s.company_id = co)::text, '1');

  -- on: the same id, the members right again, still found by the watch
  PERFORM crm_set_connection_switch('al-e', c, 'list_everything', true, 'al-u1');
  got := crm_all_list_refresh('al-e', c);
  PERFORM pg_temp.expect('R4 on: same list', got->>'list_id', l::text);
  PERFORM pg_temp.expect('R4 on: kept in step',
                         (SELECT (frozen_at IS NULL)::text || '/' || coalesce(sync_error, '-') || '/' || row_count FROM crm_lists WHERE id = l),
                         'true/-/2');
  PERFORM pg_temp.expect('R4 on: one list', (SELECT count(*) FROM crm_lists WHERE connection_id = c)::text, '1');
  PERFORM pg_temp.expect('R4 on: both watched',
                         (SELECT count(*) FROM signal_scope_companies('al-e', true) s WHERE s.company_id IN (co, co2))::text, '2');
  -- A4 of the merge plan: each turn of the switch writes one audit row with who turned it
  PERFORM pg_temp.expect('A4 audit', (SELECT string_agg(field || ':' || before_value || '>' || split_part(after_value, ' ', 1) || ':' || actor_user_id, ';' ORDER BY id)
                                        FROM crm_sync_audit WHERE connection_id = c),
    'switch:list_everything:on>off:al-u1;switch:list_everything:off>on:al-u1');

  -- a hand delete still deletes the list (never a record) and turns the switch off
  SELECT count(*) INTO companies_before FROM companies WHERE organization_id = 'al-e';
  DELETE FROM crm_lists WHERE id = l;
  PERFORM pg_temp.expect('R4 hand delete', (SELECT count(*) FROM crm_lists WHERE connection_id = c)::text, '0');
  PERFORM pg_temp.expect('R4 hand delete: switch off', (SELECT crm_switch_on(settings, 'list_everything')::text FROM crm_connections WHERE id = c), 'false');
  PERFORM pg_temp.expect('R4 hand delete: companies kept', (SELECT count(*) FROM companies WHERE organization_id = 'al-e')::text, companies_before::text);
  PERFORM pg_temp.expect('R4 off and no list: none made', crm_all_list_refresh('al-e', c)->>'skipped', 'switched_off');
END $$;

-- 8. Who is on a list, for a play that writes only to the people a list names (Modal #834 reads crm_list_members.contact_id):
--    a list of companies names nobody, a list of people names them all, a mixed list names every person of the CRM, also
--    those at a company of the list; a colleague the CRM does not have is never named. The same for a file and a copy. ------
CREATE FUNCTION pg_temp.named(p_list uuid) RETURNS text LANGUAGE sql AS $$
  SELECT (SELECT count(*) FROM crm_list_members WHERE list_id = p_list AND company_id IS NOT NULL) || ' companies: '
         || COALESCE((SELECT string_agg(p.name, ',' ORDER BY p.name) FROM crm_list_members m JOIN contacts p ON p.id = m.contact_id
                       WHERE m.list_id = p_list), '-')
$$;
DO $$
DECLARE
  c uuid; l uuid; got jsonb; co uuid; co2 uuid; a uuid; b uuid; d uuid; e uuid; conn uuid; run uuid; imp uuid; w text;
BEGIN
  INSERT INTO organization (id, name) VALUES ('al-w1', 'W1'), ('al-w2', 'W2'), ('al-w3', 'W3');
  -- only companies (al-w1), only people (al-w2), both (al-w3)
  FOREACH w IN ARRAY ARRAY['al-w1', 'al-w2', 'al-w3'] LOOP
    INSERT INTO crm_connections (organization_id, provider, status, auth_type, remote_account_id, created_by)
    VALUES (w, 'hubspot', 'active', 'oauth', 'acct-' || w, 'al-u1') RETURNING id INTO c;
    INSERT INTO companies (organization_id, name) VALUES (w, 'Acme') RETURNING id INTO co;
    INSERT INTO companies (organization_id, name) VALUES (w, 'Globex') RETURNING id INTO co2;
    INSERT INTO contacts (organization_id, name) VALUES (w, 'Ann at Acme') RETURNING id INTO a;
    INSERT INTO contacts (organization_id, name) VALUES (w, 'Ben at Acme and Globex') RETURNING id INTO b;
    INSERT INTO contacts (organization_id, name) VALUES (w, 'Cleo alone') RETURNING id INTO d;
    INSERT INTO contacts (organization_id, name) VALUES (w, 'Dan, a colleague not in the CRM') RETURNING id INTO e;
    INSERT INTO company_contacts (organization_id, company_id, contact_id) VALUES (w, co, a), (w, co, b), (w, co2, b), (w, co, e);
    IF w <> 'al-w2' THEN
      INSERT INTO crm_external_ids (organization_id, connection_id, object, sellton_id, remote_id)
      VALUES (w, c, 'company', co, 'c1'), (w, c, 'company', co2, 'c2');
    END IF;
    IF w <> 'al-w1' THEN
      INSERT INTO crm_external_ids (organization_id, connection_id, object, sellton_id, remote_id)
      VALUES (w, c, 'person', a, 'p1'), (w, c, 'person', b, 'p2'), (w, c, 'person', d, 'p3');
    END IF;
    l := (crm_all_list_refresh(w, c)->>'list_id')::uuid;
    PERFORM pg_temp.expect(w || ' names', pg_temp.named(l),
      CASE w WHEN 'al-w1' THEN '2 companies: -'
             WHEN 'al-w2' THEN '0 companies: Ann at Acme,Ben at Acme and Globex,Cleo alone'
             ELSE '2 companies: Ann at Acme,Ben at Acme and Globex,Cleo alone' END);
    PERFORM pg_temp.expect(w || ' again', (SELECT (x->>'added') || '/' || (x->>'removed') FROM crm_all_list_refresh(w, c) x), '0/0');
  END LOOP;

  -- the mixed list: a company leaves and its people stay named; a person leaves and their company stays; the copy is the same
  got := crm_list_copy('al-w3', l, 'Copy', 'al-u1');
  PERFORM pg_temp.expect('copy names', pg_temp.named((got->>'list_id')::uuid), pg_temp.named(l));
  UPDATE crm_external_ids SET remote_deleted_at = now() WHERE connection_id = c AND remote_id IN ('c1', 'p2');
  PERFORM crm_all_list_refresh('al-w3', c);
  PERFORM pg_temp.expect('one company and one person left', pg_temp.named(l), '1 companies: Ann at Acme,Cleo alone');

  -- a file of people brings their companies too: the import list names every person of the file, not a colleague
  SELECT id INTO conn FROM crm_ensure_csv_connection('al-w3');
  INSERT INTO crm_sync_runs (organization_id, connection_id, mode, objects) VALUES ('al-w3', conn, 'first_import', ARRAY['company', 'person'])
  RETURNING id INTO run;
  INSERT INTO crm_imports (organization_id, kind, object, status, run_id, file_path, file_name, created_by, finished_at)
  VALUES ('al-w3', 'import', 'person', 'done', run, 'f.csv', 'people.csv', 'al-u1', now()) RETURNING id INTO imp;
  INSERT INTO crm_external_ids (organization_id, connection_id, object, sellton_id, remote_id)
  VALUES ('al-w3', conn, 'company', co, 'n:acme'), ('al-w3', conn, 'person', a, 'e:ann'), ('al-w3', conn, 'person', d, 'e:cleo');
  INSERT INTO crm_sync_records (organization_id, connection_id, run_id, object, remote_id, outcome, resolved_at)
  VALUES ('al-w3', conn, run, 'company', 'n:acme', 'created', now()), ('al-w3', conn, run, 'person', 'e:ann', 'created', now()),
         ('al-w3', conn, run, 'person', 'e:cleo', 'matched', now());
  got := crm_import_list_make('al-w3', imp);
  PERFORM pg_temp.expect('file names', pg_temp.named((got->>'list_id')::uuid), '1 companies: Ann at Acme,Cleo alone');
END $$;

ROLLBACK;
\echo 'crm-auto-lists-contract: ok'
