\set ON_ERROR_STOP on

-- 566 (review of the CRM two-way sync, S1, S2, S4): a signal note waits for the shared third of the day budget like an
-- outreach note (its outbox row carries the field `signal`); a changed push pipeline is saved with its `from` in the same
-- transaction; "Take names" never gives a one-word name twice and takes the CRM's own first and last name when they make
-- the name. No vendor is assumed: one made-up provider. Run with tests/run-crm-review-fixes-contract.sh. Everything rolls
-- back.
BEGIN;
SET LOCAL TIME ZONE 'UTC';

INSERT INTO organization (id, name) VALUES ('rf-a', 'A');
INSERT INTO "user" (id, email) VALUES ('rf-u1', 'ada@example.com');
INSERT INTO user_organizations (user_id, organization_id, role) VALUES ('rf-u1', 'rf-a', 'org:admin');
INSERT INTO crm_providers (provider, display_name, is_crm) VALUES ('acme_crm', 'Acme CRM', true)
ON CONFLICT (provider) DO NOTHING;

CREATE FUNCTION pg_temp.co(p_name text) RETURNS uuid LANGUAGE sql AS $$
  INSERT INTO companies (organization_id, name, website) VALUES ('rf-a', p_name, lower(p_name) || '.example.com') RETURNING id $$;
CREATE FUNCTION pg_temp.person(p_name text) RETURNS uuid LANGUAGE sql AS $$
  INSERT INTO contacts (organization_id, name, email) VALUES ('rf-a', p_name, lower(replace(p_name, ' ', '.')) || '@example.com')
  RETURNING id $$;
CREATE FUNCTION pg_temp.link(p_object text, p_id uuid, p_connection uuid) RETURNS text LANGUAGE sql AS $$
  INSERT INTO crm_external_ids (organization_id, connection_id, object, sellton_id, remote_id)
  VALUES ('rf-a', p_connection, p_object, p_id, p_object || ':' || p_id::text) RETURNING remote_id $$;
CREATE FUNCTION pg_temp.sig(p_id bigint, p_company uuid) RETURNS void LANGUAGE sql AS $$
  INSERT INTO company_signals (brain_signal_id, company_domain, title, received_via) VALUES (p_id, 'x.example.com', 'S' || p_id, 'poll')
  ON CONFLICT (brain_signal_id) DO NOTHING;
  INSERT INTO company_signal_workspace (organization_id, brain_signal_id, company_id, grade, created_at)
  VALUES ('rf-a', p_id, p_company, 'central', now()) $$;
CREATE FUNCTION pg_temp.expect(p_what text, p_got text, p_want text) RETURNS void LANGUAGE plpgsql AS $$
BEGIN IF p_got IS DISTINCT FROM p_want THEN RAISE EXCEPTION '%: got %, want %', p_what, p_got, p_want; END IF; END $$;

DO $$
DECLARE
  c crm_connections; s jsonb; run uuid; a uuid; b uuid; pl1 uuid := gen_random_uuid(); pl2 uuid := gen_random_uuid();
  t1 text; t2 text; one uuid; parts uuid; firstonly uuid; split uuid; r text;
BEGIN
  c := crm_connect('rf-a', 'acme_crm', '1', 'api_token', '{}', 'rf-u1');
  UPDATE crm_connections SET status = 'active', paused = false WHERE id = c.id;

  -- S1. a signal note's outbox row is marked `signal` (D94) -------------------------------------------------------------
  a := pg_temp.co('Alpha'); b := pg_temp.co('Bravo');
  PERFORM pg_temp.link('company', a, c.id); PERFORM pg_temp.link('company', b, c.id);
  PERFORM crm_set_connection_switch('rf-a', c.id, 'push_signals', true, 'rf-u1');
  PERFORM pg_temp.sig(9101, a);
  PERFORM pg_temp.sig(9102, b);
  PERFORM pg_temp.expect('queued', crm_signal_notes_queue('rf-a')::text, '2');
  PERFORM pg_temp.expect('the queue marks its rows', (SELECT string_agg(array_to_string(o.fields, '+'), ',') FROM crm_sync_outbox o
     WHERE o.connection_id = c.id AND o.object = 'note'), 'signal,signal');
  DELETE FROM crm_sync_outbox WHERE connection_id = c.id;
  DELETE FROM crm_system_notes WHERE connection_id = c.id AND source_key = '9102';
  s := crm_signal_note_now('rf-a', c.id, 9102, 'rf-u1');
  PERFORM pg_temp.expect('the button queues', s->>'queued', 'true');
  PERFORM pg_temp.expect('the button marks its row', (SELECT array_to_string(o.fields, '+') FROM crm_sync_outbox o
     WHERE o.connection_id = c.id AND o.object = 'note'), 'signal');

  -- S2. the push pipeline is saved with its `from` (D96) ----------------------------------------------------------------
  PERFORM crm_save_connection_maps('rf-a', c.id, jsonb_build_object('push_pipeline_id', pl1), '[]'::jsonb, 'rf-u1');
  SELECT settings #>> '{switches,push_pipeline,from}' INTO t1 FROM crm_connections WHERE id = c.id;
  PERFORM pg_temp.expect('a new pipeline is stamped in the save', (t1 IS NOT NULL)::text, 'true');
  PERFORM pg_temp.expect('on', (SELECT settings #>> '{switches,push_pipeline,on}' FROM crm_connections WHERE id = c.id), 'true');
  PERFORM pg_temp.expect('who', (SELECT settings #>> '{switches,push_pipeline,by}' FROM crm_connections WHERE id = c.id), 'rf-u1');
  -- the same pipeline again: not stamped again
  PERFORM crm_save_connection_maps('rf-a', c.id, jsonb_build_object('push_pipeline_id', pl1, 'watch_signals', true), '[]'::jsonb, 'rf-u1');
  PERFORM pg_temp.expect('unchanged: the same from', (SELECT settings #>> '{switches,push_pipeline,from}' FROM crm_connections WHERE id = c.id), t1);
  PERFORM pg_temp.expect('unchanged: one audit row', (SELECT count(*)::text FROM crm_sync_audit
     WHERE connection_id = c.id AND field = 'switch:push_pipeline'), '1');
  -- another pipeline: stamped again
  PERFORM crm_save_connection_maps('rf-a', c.id, jsonb_build_object('push_pipeline_id', pl2), '[]'::jsonb, 'rf-u1');
  PERFORM pg_temp.expect('another pipeline: stamped again', (SELECT count(*)::text FROM crm_sync_audit
     WHERE connection_id = c.id AND field = 'switch:push_pipeline'), '2');
  -- none: off, the last from kept
  PERFORM crm_save_connection_maps('rf-a', c.id, jsonb_build_object('push_pipeline_id', NULL), '[]'::jsonb, 'rf-u1');
  SELECT settings #>> '{switches,push_pipeline,on}', settings #>> '{switches,push_pipeline,from}' INTO t1, t2
    FROM crm_connections WHERE id = c.id;
  PERFORM pg_temp.expect('none: off', t1, 'false');
  PERFORM pg_temp.expect('none: from kept', (t2 IS NOT NULL)::text, 'true');
  -- a refused map leaves the pipeline and its stamp as they were (saved whole or not at all)
  BEGIN
    PERFORM crm_save_connection_maps('rf-a', c.id, jsonb_build_object('push_pipeline_id', pl1), '[{"kind": "x"}, {"kind": "x"}]'::jsonb, 'rf-u1');
  EXCEPTION WHEN OTHERS THEN NULL;
  END;
  PERFORM pg_temp.expect('refused: no pipeline', (SELECT settings->>'push_pipeline_id' FROM crm_connections WHERE id = c.id), NULL);
  PERFORM pg_temp.expect('refused: still off', (SELECT settings #>> '{switches,push_pipeline,on}' FROM crm_connections WHERE id = c.id), 'false');

  -- S4. Take names: a one-word name and the CRM's own parts --------------------------------------------------------------
  INSERT INTO crm_sync_runs (organization_id, connection_id, mode, objects) VALUES ('rf-a', c.id, 'first_import', ARRAY['person'])
  RETURNING id INTO run;
  one := pg_temp.person('Old One'); parts := pg_temp.person('Old Parts'); firstonly := pg_temp.person('Old First');
  split := pg_temp.person('Old Split');
  UPDATE contacts SET firstname = NULL, lastname = NULL WHERE id IN (one, parts, firstonly, split);
  r := pg_temp.link('person', one, c.id);
  INSERT INTO crm_sync_records (organization_id, connection_id, run_id, object, remote_id, payload, created_at) VALUES
    ('rf-a', c.id, run, 'person', r, '{"name": "Madonna"}', now() - interval '1 day');
  r := pg_temp.link('person', parts, c.id);
  INSERT INTO crm_sync_records (organization_id, connection_id, run_id, object, remote_id, payload, created_at) VALUES
    ('rf-a', c.id, run, 'person', r, '{"name": "Jean Claude Van Damme", "first_name": "Jean Claude", "last_name": "Van Damme"}',
     now() - interval '1 day');
  r := pg_temp.link('person', firstonly, c.id);
  INSERT INTO crm_sync_records (organization_id, connection_id, run_id, object, remote_id, payload, created_at) VALUES
    ('rf-a', c.id, run, 'person', r, '{"first_name": "Cher"}', now() - interval '1 day');
  r := pg_temp.link('person', split, c.id);
  INSERT INTO crm_sync_records (organization_id, connection_id, run_id, object, remote_id, payload, created_at) VALUES
    ('rf-a', c.id, run, 'person', r, '{"name": "Ana Maria Lopez"}', now() - interval '1 day');
  INSERT INTO crm_sync_issues (organization_id, connection_id, object, remote_id, kind, reason, sellton_id, created_at) VALUES
    ('rf-a', c.id, 'person', 'p1', 'rename_not_applied', 'the source calls them Madonna', one, now() - interval '2 days'),
    ('rf-a', c.id, 'person', 'p2', 'rename_not_applied', 'the source calls them Jean Claude Van Damme', parts, now() - interval '2 days'),
    ('rf-a', c.id, 'person', 'p3', 'rename_not_applied', 'the source calls them Cher', firstonly, now() - interval '2 days'),
    ('rf-a', c.id, 'person', 'p4', 'rename_not_applied', 'the source calls them Ana Maria Lopez', split, now() - interval '2 days');
  s := crm_take_names('rf-a', c.id, 'rf-u1');
  PERFORM pg_temp.expect('taken', s->>'taken', '4');
  PERFORM pg_temp.expect('one word: first name only', (SELECT concat_ws('|', name, firstname, COALESCE(lastname, '(none)'))
     FROM contacts WHERE id = one), 'Madonna|Madonna|(none)');
  PERFORM pg_temp.expect('the CRM parts as they are', (SELECT concat_ws('|', name, firstname, lastname)
     FROM contacts WHERE id = parts), 'Jean Claude Van Damme|Jean Claude|Van Damme');
  PERFORM pg_temp.expect('a first name only', (SELECT concat_ws('|', name, firstname, COALESCE(lastname, '(none)'))
     FROM contacts WHERE id = firstonly), 'Cher|Cher|(none)');
  PERFORM pg_temp.expect('no parts: first word and the rest', (SELECT concat_ws('|', name, firstname, lastname)
     FROM contacts WHERE id = split), 'Ana Maria Lopez|Ana|Maria Lopez');
END $$;

ROLLBACK;
\echo 'crm-review-fixes-contract: ok'
