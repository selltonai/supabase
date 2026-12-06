-- Disposable database only, after 511 and tests/fixtures/crm-timeline-bootstrap.sql. NOT rolled back: commits and two sessions.
-- What may not be seen any more is off at the commit that says so, whoever writes meanwhile; a large one has the time for it.
CREATE EXTENSION IF NOT EXISTS dblink;
INSERT INTO organization(id) VALUES ('tp-a') ON CONFLICT DO NOTHING;
INSERT INTO "user"(id, email) VALUES ('tp-u1', 'ada@example.com') ON CONFLICT DO NOTHING;
INSERT INTO user_organizations(user_id, organization_id, role) VALUES ('tp-u1', 'tp-a', 'org:admin');
INSERT INTO crm_providers (provider, display_name, is_crm) VALUES ('acme_crm', 'Acme CRM', true);
CREATE FUNCTION pg_temp.eq(p_what text, p_a anyelement, p_b anyelement) RETURNS void LANGUAGE plpgsql AS $$
BEGIN IF p_a IS DISTINCT FROM p_b THEN RAISE EXCEPTION '%: % is not %', p_what, p_a, p_b; END IF; END $$;
CREATE TEMP TABLE ids (name text PRIMARY KEY, id uuid);
CREATE TEMP TABLE world (kind text, n integer, sellton_id uuid, PRIMARY KEY (kind, n));
CREATE FUNCTION pg_temp.id(p text) RETURNS uuid LANGUAGE sql STABLE AS $$ SELECT id FROM pg_temp.ids WHERE name = p $$;
CREATE FUNCTION pg_temp.of(p_kind text, p_n integer) RETURNS uuid LANGUAGE sql STABLE AS $$ SELECT sellton_id FROM pg_temp.world WHERE kind = p_kind AND n = p_n $$;
-- two pipelines, in each a deal, a person, a company, all linked
CREATE FUNCTION pg_temp.make() RETURNS void LANGUAGE plpgsql AS $$
DECLARE c uuid; pl uuid; st uuid; co uuid; ct uuid; d uuid; i integer;
BEGIN
  INSERT INTO crm_connections (organization_id, provider, status, auth_type, created_by) VALUES ('tp-a', 'acme_crm', 'active', 'oauth', 'tp-u1') RETURNING id INTO c;
  INSERT INTO pg_temp.ids VALUES ('c', c);
  FOR i IN 1..2 LOOP
    SELECT p.pipeline_id INTO pl FROM crm_sync_pipelines('tp-a', jsonb_build_array(jsonb_build_object('key', i::text, 'name', 'Sales ' || i)), c) p;
    SELECT s.stage_id INTO st FROM crm_sync_pipeline_stages('tp-a', jsonb_build_array(jsonb_build_object('key', i::text, 'pipeline_id', pl, 'name', 'Intro', 'position', 0, 'meaning', 'lead', 'probability', 10))) s;
    INSERT INTO crm_external_ids (organization_id, connection_id, object, sellton_id, remote_id) VALUES ('tp-a', c, 'pipeline', pl, i::text) ON CONFLICT DO NOTHING;
    INSERT INTO companies (organization_id, name) VALUES ('tp-a', 'Company ' || i) RETURNING id INTO co;
    INSERT INTO contacts (organization_id, name) VALUES ('tp-a', 'Person ' || i) RETURNING id INTO ct;
    INSERT INTO company_contacts (organization_id, company_id, contact_id) VALUES ('tp-a', co, ct);
    SELECT k.deal_id INTO d FROM crm_sync_deals('tp-a', c, NULL, jsonb_build_array(jsonb_build_object('key', i::text, 'company_id', co, 'contact_ids', '[]'::jsonb, 'pipeline_id', pl, 'pipeline_stage_id', st, 'name', 'Deal ' || i, 'status', 'open'))) k;
    INSERT INTO pg_temp.world VALUES ('deal', i, d), ('person', i, ct), ('company', i, co);
  END LOOP;
  INSERT INTO crm_external_ids (organization_id, connection_id, object, sellton_id, remote_id)
  SELECT 'tp-a', c, w.kind, w.sellton_id, w.n::text FROM pg_temp.world w ON CONFLICT DO NOTHING;
END $$;
-- what the engine writes of a note or an activity: its words are `words-<object>-<key>.`
CREATE FUNCTION pg_temp.put(p_object text, p_key text, p_names text[], p_task boolean DEFAULT false, p_choice jsonb DEFAULT NULL) RETURNS text LANGUAGE plpgsql AS $$
DECLARE r record; v jsonb; d uuid; p uuid; k uuid; w text := 'words-' || p_object || '-' || p_key || '.';
BEGIN
  SELECT pg_temp.of('deal', split_part(m, ':', 2)::int) INTO d FROM unnest(p_names) m WHERE m LIKE 'deal:%' LIMIT 1;
  SELECT pg_temp.of('person', split_part(m, ':', 2)::int) INTO p FROM unnest(p_names) m WHERE m LIKE 'person:%' LIMIT 1;
  SELECT pg_temp.of('company', split_part(m, ':', 2)::int) INTO k FROM unnest(p_names) m WHERE m LIKE 'company:%' LIMIT 1;
  v := jsonb_build_object('key', p_key, 'names', to_jsonb(p_names), 'title', 'T', 'content', w, 'deal_id', d, 'contact_id', p, 'company_id', k);
  IF p_task THEN
    v := v || jsonb_build_object('deal_id', NULL, 'contact_id', NULL, 'company_id', NULL, 'task', jsonb_build_object('title', w,
      'description', w, 'due_at', '2026-12-09', 'assigned_to_user_id', 'tp-u1', 'deal_id', d, 'contact_id', p, 'company_id', k));
  END IF;
  SELECT * INTO r FROM crm_sync_timeline('tp-a', pg_temp.id('c'), p_object, jsonb_build_array(v),
    COALESCE(p_choice, (SELECT settings FROM crm_connections WHERE id = pg_temp.id('c'))));
  IF r.skip_reason IS NULL THEN
    INSERT INTO crm_external_ids (organization_id, connection_id, object, sellton_id, remote_id, last_pulled_at, field_hash)
    VALUES ('tp-a', pg_temp.id('c'), p_object, r.sellton_id, p_key, now(), 'h')
    ON CONFLICT (connection_id, object, remote_id) DO UPDATE SET field_hash = 'h', sellton_id = EXCLUDED.sellton_id;
  END IF;
  RETURN r.skip_reason;
END $$;
-- at how many places its words are, anywhere
CREATE FUNCTION pg_temp.words(p_object text, p_key text) RETURNS integer LANGUAGE sql STABLE AS $$
  SELECT ((SELECT count(*) FROM deal_activities x WHERE x::text LIKE '%words-' || p_object || '-' || p_key || '.%')
        + (SELECT count(*) FROM contact_activities x WHERE x::text LIKE '%words-' || p_object || '-' || p_key || '.%')
        + (SELECT count(*) FROM company_activities x WHERE x::text LIKE '%words-' || p_object || '-' || p_key || '.%')
        + (SELECT count(*) FROM tasks x WHERE x::text LIKE '%words-' || p_object || '-' || p_key || '.%')
        + (SELECT count(*) FROM crm_timeline_items x WHERE x::text LIKE '%words-%')
        + (SELECT count(*) FROM crm_timeline_names x WHERE x::text LIKE '%words-%'))::int
$$;
CREATE FUNCTION pg_temp.asked(p_object text) RETURNS text LANGUAGE plpgsql AS $$
DECLARE v text[] := ARRAY(SELECT q FROM crm_timeline_asked('tp-a', pg_temp.id('c'), p_object, 200) q);
BEGIN   -- looked at, and put back
  PERFORM crm_timeline_answered('tp-a', pg_temp.id('c'), p_object, '{}', '{}', v);
  RETURN COALESCE((SELECT string_agg(q, ',' ORDER BY q) FROM unnest(v) q), '');
END $$;
-- asked for, and answered once
CREATE FUNCTION pg_temp.tried(p_object text) RETURNS integer LANGUAGE sql AS $$
  SELECT crm_timeline_answered('tp-a', pg_temp.id('c'), p_object, ARRAY(SELECT q FROM crm_timeline_asked('tp-a', pg_temp.id('c'), p_object, 200) q), '{}')
$$;

SELECT pg_temp.make();
SELECT pg_temp.put('note', 'n1', ARRAY['deal:1', 'person:1', 'company:1']);
INSERT INTO deal_activities (id, deal_id, organization_id, activity_type, actor, title, metadata)
SELECT crm_timeline_id(pg_temp.id('c'), 'note', 'm' || i, 'deal'), pg_temp.of('deal', 2), 'tp-a', 'note', 'system', 'T', '{"content": "words-"}' FROM generate_series(1, 60000) i;
INSERT INTO crm_timeline_items (connection_id, object, remote_id, organization_id, shown) SELECT pg_temp.id('c'), 'note', 'm' || i, 'tp-a', true FROM generate_series(1, 60000) i;
INSERT INTO crm_timeline_names SELECT pg_temp.id('c'), 'note', 'm' || i, 'deal:2' FROM generate_series(1, 60000) i;
SELECT dblink_connect('other', format('host=%s dbname=%s user=%s', split_part(current_setting('unix_socket_directories'), ',', 1),
                                       current_database(), current_user));

-- one session hides the deal and has not committed; the other, which may still see it, writes the note: the commit takes it off
SELECT dblink_exec('other', 'BEGIN');
SELECT dblink_exec('other', format('UPDATE crm_external_ids SET private_remote_at = now() WHERE connection_id = %L AND object = ''deal'' AND remote_id = ''1''', pg_temp.id('c')));
SET lock_timeout = '5s';
SELECT pg_temp.eq('written meanwhile', pg_temp.put('note', 'n3', ARRAY['deal:1']), NULL);
SELECT dblink_exec('other', 'COMMIT');
SELECT pg_temp.eq('off at the commit', pg_temp.words('note', 'n1') + pg_temp.words('note', 'n3'), 0);

-- the other way round: the writer has not committed yet; the commit that hides waits for it and takes it off
UPDATE crm_external_ids SET private_remote_at = NULL WHERE connection_id = pg_temp.id('c');
BEGIN;
SELECT pg_temp.eq('written', pg_temp.put('note', 'n4', ARRAY['deal:1']), NULL);
SELECT dblink_exec('other', 'BEGIN');
SELECT dblink_exec('other', format('UPDATE crm_external_ids SET private_remote_at = now() WHERE connection_id = %L AND object = ''deal'' AND remote_id = ''1''', pg_temp.id('c')));
SELECT dblink_send_query('other', 'COMMIT');
SELECT pg_sleep(0.3);
SELECT pg_temp.eq('it waits', dblink_is_busy('other'), 1);
COMMIT;
SELECT * FROM dblink_get_result('other') AS t(s text);
SELECT * FROM dblink_get_result('other') AS t(s text);
SELECT pg_temp.eq('off', pg_temp.words('note', 'n4'), 0);

-- a person deletes a contact, a deal or a company while a row on it is written: both come through, nobody is a deadlock's victim
UPDATE crm_external_ids SET private_remote_at = NULL, remote_deleted_at = NULL, tombstoned_at = NULL WHERE connection_id = pg_temp.id('c');
SELECT dblink_connect('third', format('host=%s dbname=%s user=%s', split_part(current_setting('unix_socket_directories'), ',', 1),
                                       current_database(), current_user));
CREATE FUNCTION pg_temp.row_of(p_key text, p_n integer) RETURNS text LANGUAGE sql AS $$
  SELECT format('SELECT (crm_sync_timeline(''tp-a'', %L, ''note'', %L, ''{}'')).skip_reason', pg_temp.id('c'), jsonb_build_array(
    jsonb_build_object('key', p_key || 'x', 'names', jsonb_build_array('deal:1'), 'title', 'T', 'content', 'x', 'deal_id', pg_temp.of('deal', 1)),
    jsonb_build_object('key', p_key, 'names', jsonb_build_array('deal:' || p_n, 'person:' || p_n, 'company:' || p_n), 'title', 'T', 'content', 'words-note-' || p_key || '.',
      'deal_id', pg_temp.of('deal', p_n), 'contact_id', pg_temp.of('person', p_n), 'company_id', pg_temp.of('company', p_n)))::text)
$$;
INSERT INTO pg_temp.world SELECT k, 2 + i, gen_random_uuid() FROM unnest(ARRAY['person', 'company', 'deal']) k, generate_series(1, 3) i;
INSERT INTO companies (id, organization_id, name) SELECT sellton_id, 'tp-a', 'Company ' || n FROM pg_temp.world WHERE kind = 'company' AND n > 2;
INSERT INTO contacts (id, organization_id, name) SELECT sellton_id, 'tp-a', 'Person ' || n FROM pg_temp.world WHERE kind = 'person' AND n > 2;
UPDATE pg_temp.world w SET sellton_id = k.deal_id FROM pg_temp.world co, pg_temp.ids, deals d1,
  LATERAL crm_sync_deals('tp-a', pg_temp.ids.id, NULL, jsonb_build_array(jsonb_build_object('key', co.n::text, 'company_id', co.sellton_id, 'contact_ids', '[]'::jsonb, 'pipeline_id', d1.pipeline_id, 'pipeline_stage_id', d1.pipeline_stage_id, 'name', 'Deal ' || co.n, 'status', 'open'))) k
 WHERE w.kind = 'deal' AND w.n = co.n AND co.kind = 'company' AND co.n > 2 AND d1.id = pg_temp.of('deal', 1);
INSERT INTO crm_external_ids (organization_id, connection_id, object, sellton_id, remote_id) SELECT 'tp-a', pg_temp.id('c'), kind, sellton_id, n::text FROM pg_temp.world WHERE n > 2 ON CONFLICT DO NOTHING;
CREATE FUNCTION pg_temp.deletes(p_table text, p_kind text, p_n integer) RETURNS void LANGUAGE plpgsql AS $$
DECLARE v text;
BEGIN
  -- the delete first, the writer meets it
  PERFORM dblink_exec('other', 'BEGIN');
  PERFORM dblink_exec('other', format('DELETE FROM %I WHERE id = %L', p_table, pg_temp.of(p_kind, p_n)));
  PERFORM dblink_send_query('third', pg_temp.row_of('d' || p_n, p_n));
  PERFORM pg_sleep(0.4);
  PERFORM pg_temp.eq(p_table || ': the writer waits', dblink_is_busy('third'), 1);
  PERFORM dblink_exec('other', 'COMMIT');
  SELECT string_agg(COALESCE(t.s, '-'), ' ') INTO v FROM dblink_get_result('third') AS t(s text);
  PERFORM * FROM dblink_get_result('third') AS t(s text);
  PERFORM pg_temp.eq(p_table || ': written after it', v, '- parent_not_pulled');
END $$;
SELECT dblink_exec('other', 'SET deadlock_timeout = ''100ms'''), dblink_exec('third', 'SET deadlock_timeout = ''100ms''');
SELECT pg_temp.deletes('contacts', 'person', 3);
SELECT pg_temp.deletes('deals', 'deal', 4);
SELECT pg_temp.deletes('companies', 'company', 5);
CREATE FUNCTION pg_temp.beside(p_what text, p_sql text, p_row text) RETURNS text LANGUAGE plpgsql AS $$
DECLARE v text;
BEGIN
  PERFORM dblink_exec('other', 'BEGIN');
  PERFORM * FROM dblink('other', p_sql) AS t(s text);
  PERFORM dblink_send_query('third', p_row);
  PERFORM pg_sleep(0.4);
  PERFORM dblink_exec('other', 'COMMIT');
  SELECT string_agg(COALESCE(t.s, '-'), ' ') INTO v FROM dblink_get_result('third', false) AS t(s text);
  PERFORM * FROM dblink_get_result('third', false) AS t(s text);
  RETURN COALESCE(v, dblink_error_message('third'));
END $$;
-- a company without a deal
INSERT INTO companies (id, organization_id, name) VALUES ('00000000-0000-4000-8000-0000000000c6', 'tp-a', 'Alone');
INSERT INTO crm_external_ids (organization_id, connection_id, object, sellton_id, remote_id) VALUES ('tp-a', pg_temp.id('c'), 'company', '00000000-0000-4000-8000-0000000000c6', '6');
SELECT pg_temp.eq('a company alone', pg_temp.beside('company', 'DELETE FROM companies WHERE id = ''00000000-0000-4000-8000-0000000000c6'' RETURNING name', format(
  'SELECT (crm_sync_timeline(''tp-a'', %L, ''note'', %L, ''{}'')).skip_reason', pg_temp.id('c'), jsonb_build_array(
    jsonb_build_object('key', 'd6', 'names', '["company:6"]'::jsonb, 'content', 'words-note-d6.', 'company_id', '00000000-0000-4000-8000-0000000000c6')))), 'parent_not_pulled');
SELECT pg_temp.eq('none of them', pg_temp.words('note', 'd3') + pg_temp.words('note', 'd4') + pg_temp.words('note', 'd5'), 0);

-- the writer first: the delete waits for the end of it and takes it off
BEGIN;
SELECT pg_temp.eq('written', pg_temp.put('note', 'e1', ARRAY['deal:2', 'person:2']), NULL);
SELECT dblink_send_query('other', format('DELETE FROM contacts WHERE id = %L', pg_temp.of('person', 2)));
SELECT pg_sleep(0.3);
COMMIT;
SELECT * FROM dblink_get_result('other') AS t(s text);
SELECT * FROM dblink_get_result('other') AS t(s text);
SELECT pg_temp.eq('off', pg_temp.words('note', 'e1'), 0);

-- somebody takes off, and holds the lock: a person's delete never waits for it, and what it left is taken off by whoever comes next
SELECT pg_temp.eq('written', pg_temp.put('note', 'f1', ARRAY['deal:1', 'company:1']), NULL);
BEGIN;
SELECT crm_timeline_lock(pg_temp.id('c'));
SET LOCAL lock_timeout = '3s';
SELECT dblink_exec('other', 'SET statement_timeout = ''3s''');
SELECT dblink_exec('other', format('UPDATE crm_external_ids SET tombstoned_at = now() WHERE connection_id = %L AND object = ''company'' AND remote_id = ''1''', pg_temp.id('c')));
COMMIT;
SELECT pg_temp.eq('left', (SELECT string_agg(named, ',') FROM crm_timeline_due), 'company:1');
SELECT crm_timeline_run_due();
SELECT pg_temp.eq('off', pg_temp.words('note', 'f1')::bigint + (SELECT count(*) FROM crm_timeline_due), 0::bigint);

-- the connection is closed, its choice changed or its maps saved, while a row is written
UPDATE crm_external_ids SET tombstoned_at = NULL WHERE connection_id = pg_temp.id('c') AND object IN ('deal', 'person', 'company') AND remote_id IN ('1', '2');
SELECT pg_temp.eq('the choice', pg_temp.beside('choice', format('WITH l AS (SELECT id FROM crm_connections WHERE id = %L FOR UPDATE) UPDATE crm_connections c SET settings = c.settings || ''{"pull_filter_remote_id": "9"}'' FROM l WHERE c.id = l.id RETURNING c.status', pg_temp.id('c')), format(
  'SELECT (crm_sync_timeline(''tp-a'', %L, ''note'', %L, ''{}'')).skip_reason', pg_temp.id('c'), jsonb_build_array(jsonb_build_object('key', 'h0', 'names', '["deal:1"]'::jsonb, 'content', 'words-note-h0.', 'deal_id', pg_temp.of('deal', 1))))), 'parent_not_pulled');
UPDATE crm_connections SET settings = '{}' WHERE id = pg_temp.id('c');
SELECT pg_temp.eq('maps', pg_temp.beside('maps', format('SELECT id::text FROM crm_connections WHERE id = %L FOR UPDATE', pg_temp.id('c')), format(
  'SELECT (crm_sync_timeline(''tp-a'', %L, ''note'', %L, ''{}'')).skip_reason', pg_temp.id('c'), jsonb_build_array(jsonb_build_object('key', 'h1', 'names', '["deal:1"]'::jsonb, 'content', 'words-note-h1.', 'deal_id', pg_temp.of('deal', 1))))), '-');
SELECT pg_temp.eq('written', pg_temp.words('note', 'h1'), 1);
-- merged there (506) beside it: the note that names the record that went is off and asked for, the writer comes through
SELECT pg_temp.eq('merged beside it', pg_temp.beside('merge', format('SELECT crm_move_link(''tp-a'', %L, NULL, ''deal'', ''1'', ''2'')', pg_temp.id('c')), format(
  'SELECT (crm_sync_timeline(''tp-a'', %L, ''note'', %L, ''{}'')).skip_reason', pg_temp.id('c'), jsonb_build_array(jsonb_build_object('key', 'h2', 'names', '["deal:1"]'::jsonb, 'content', 'words-note-h2.', 'deal_id', pg_temp.of('deal', 1))))), '-');
SELECT pg_temp.eq('off', pg_temp.words('note', 'h1') + pg_temp.words('note', 'h2'), 0);
SELECT pg_temp.eq('and asked for', (SELECT string_agg(remote_id, ',' ORDER BY remote_id) FROM crm_timeline_items WHERE ask AND remote_id IN ('h1', 'h2')), 'h1,h2');
-- the writer holds the lock, the merge waits for its end
BEGIN;
SELECT pg_temp.eq('written', pg_temp.put('note', 'h3', ARRAY['deal:2']), NULL);
SELECT dblink_send_query('other', format('SELECT crm_move_link(''tp-a'', %L, NULL, ''deal'', ''2'', ''4'')', pg_temp.id('c')));
SELECT pg_sleep(0.3);
COMMIT;
SELECT * FROM dblink_get_result('other') AS t(s text);
SELECT * FROM dblink_get_result('other') AS t(s text);
SELECT pg_temp.eq('off and asked for', pg_temp.words('note', 'h3') || (SELECT ask::text FROM crm_timeline_items WHERE remote_id = 'h3'), '0true');

-- one that is newly private with its delete here waits for the lock all the same
UPDATE crm_external_ids SET tombstoned_at = NULL, private_remote_at = NULL, remote_deleted_at = NULL WHERE connection_id = pg_temp.id('c') AND object IN ('deal', 'person', 'company');
SELECT pg_temp.eq('written', pg_temp.put('note', 'k1', ARRAY['deal:1', 'company:1']), NULL);
SELECT dblink_exec('other', 'SET statement_timeout = 0');
BEGIN;
SELECT crm_timeline_lock(pg_temp.id('c'));
SELECT dblink_send_query('other', format('UPDATE crm_external_ids SET tombstoned_at = now(), private_remote_at = now() WHERE connection_id = %L AND object = ''company'' AND remote_id = ''1''', pg_temp.id('c')));
SELECT pg_sleep(0.4);
SELECT pg_temp.eq('it waits', dblink_is_busy('other'), 1);
COMMIT;
SELECT * FROM dblink_get_result('other') AS t(s text);
SELECT * FROM dblink_get_result('other') AS t(s text);
SELECT pg_temp.eq('off at once', pg_temp.words('note', 'k1')::bigint + (SELECT count(*) FROM crm_timeline_due), 0::bigint);

-- one person linked to two connections, taken off in two sessions the other way round: neither waits for the other
INSERT INTO crm_providers (provider, display_name, is_crm) VALUES ('zed_crm', 'Zed CRM', true);
INSERT INTO crm_connections (organization_id, provider, status, auth_type) VALUES ('tp-a', 'zed_crm', 'active', 'oauth');
INSERT INTO crm_external_ids (organization_id, connection_id, object, sellton_id, remote_id)
SELECT 'tp-a', c.id, 'person', gen_random_uuid(), 'two' || n FROM crm_connections c, generate_series(1, 2) n WHERE c.organization_id = 'tp-a';
CREATE FUNCTION pg_temp.tomb(p_provider text, p_ref text) RETURNS text LANGUAGE sql AS $$
  SELECT format('UPDATE crm_external_ids SET tombstoned_at = now() WHERE connection_id = %L AND remote_id = %L', c.id, p_ref) FROM crm_connections c WHERE c.organization_id = 'tp-a' AND c.provider = p_provider
$$;
SELECT dblink_exec('other', 'SET statement_timeout = ''5s'''), dblink_exec('third', 'SET statement_timeout = ''5s''');
SELECT dblink_exec('other', 'BEGIN; SET CONSTRAINTS ALL IMMEDIATE'), dblink_exec('third', 'BEGIN; SET CONSTRAINTS ALL IMMEDIATE');
SELECT dblink_exec('other', pg_temp.tomb('acme_crm', 'two1')), dblink_exec('third', pg_temp.tomb('zed_crm', 'two2'));
SELECT dblink_exec('other', pg_temp.tomb('zed_crm', 'two1')), dblink_exec('third', pg_temp.tomb('acme_crm', 'two2'));
SELECT dblink_exec('other', 'COMMIT'), dblink_exec('third', 'COMMIT');
SELECT pg_temp.eq('two each', (SELECT count(*) FROM crm_external_ids WHERE remote_id LIKE 'two%' AND tombstoned_at IS NOT NULL), 4::bigint);

-- the queue of every connection: one that is held keeps its part and stops no other
SELECT crm_timeline_run_due();
INSERT INTO crm_timeline_due SELECT c.id, 'person:two1' FROM crm_connections c WHERE c.organization_id = 'tp-a';
SELECT dblink_exec('other', 'BEGIN');
SELECT * FROM dblink('other', (SELECT format('SELECT crm_timeline_lock(%L)::text', min(connection_id::text)) FROM crm_timeline_due)) AS t(s text);
SET lock_timeout = 0;
SET statement_timeout = '20s';
SELECT crm_timeline_run_due();
SET statement_timeout = 0;
SELECT pg_temp.eq('the held one', (SELECT string_agg(connection_id::text, ',') FROM crm_timeline_due), (SELECT min(id::text) FROM crm_connections WHERE organization_id = 'tp-a'));
SELECT dblink_exec('other', 'COMMIT');
SELECT crm_timeline_run_due();
SELECT pg_temp.eq('then', (SELECT count(*) FROM crm_timeline_due), 0::bigint);

-- the role's own limit: the change is short, its commit has its own time
SELECT dblink_exec('other', 'SET statement_timeout = ''400ms''');
SELECT dblink_exec('other', 'BEGIN');
SELECT dblink_exec('other', format('UPDATE crm_connections SET status = ''disconnected'' WHERE id = %L', pg_temp.id('c')));
SELECT dblink_exec('other', 'COMMIT');
SELECT pg_temp.eq('all off', (SELECT count(*) FROM deal_activities WHERE metadata::text LIKE '%words-%'), 0::bigint);
SELECT pg_temp.eq('its limit is back', (SELECT s FROM dblink('other', 'SELECT current_setting(''statement_timeout'')') AS t(s text)), '400ms');
SELECT dblink_disconnect('other');
