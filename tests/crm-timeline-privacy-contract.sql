-- Disposable database only, after 511 and tests/fixtures/crm-timeline-bootstrap.sql. Rolled back.
-- docs/CONTRACT_CRM.md 9.18 (511): the moment a record may not be seen any more, nothing of a note or an activity that names it is
-- anywhere; seen again, it is asked for again.
BEGIN;
SET LOCAL TIME ZONE 'UTC';
SET CONSTRAINTS ALL IMMEDIATE;
INSERT INTO organization(id) VALUES ('tp-a') ON CONFLICT DO NOTHING;
INSERT INTO "user"(id, email) VALUES ('tp-u1', 'ada@example.com') ON CONFLICT DO NOTHING;
INSERT INTO user_organizations(user_id, organization_id, role) VALUES ('tp-u1', 'tp-a', 'org:admin');
INSERT INTO crm_providers (provider, display_name, is_crm) VALUES ('acme_crm', 'Acme CRM', true);
CREATE FUNCTION pg_temp.eq(p_what text, p_a anyelement, p_b anyelement) RETURNS void LANGUAGE plpgsql AS $$
BEGIN IF p_a IS DISTINCT FROM p_b THEN RAISE EXCEPTION '%: % is not %', p_what, p_a, p_b; END IF; END $$;
CREATE TABLE pg_temp.ids (name text PRIMARY KEY, id uuid);
CREATE TABLE pg_temp.world (kind text, n integer, sellton_id uuid, PRIMARY KEY (kind, n));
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

DO $$
DECLARE
  c uuid; kase text; n integer; i integer; t uuid; x record; stamp timestamptz; run uuid; before jsonb; all_names text[] := ARRAY['deal:1', 'person:1', 'company:1'];
BEGIN
  PERFORM pg_temp.make();
  c := pg_temp.id('c');
  FOREACH kase IN ARRAY ARRAY['private deal', 'private person', 'private company', 'deleted there', 'deleted here', 'link gone', 'filter', 'private on', 'private off', 'other pipeline', 'ended'] LOOP
    PERFORM pg_temp.eq(kase || ': a note', pg_temp.put('note', 'n1', all_names), NULL);
    PERFORM pg_temp.eq(kase || ': a task', pg_temp.put('activity', 'a1', all_names, true), NULL);
    PERFORM pg_temp.eq(kase || ': a row', pg_temp.put('activity', 'a2', all_names), NULL);
    PERFORM pg_temp.eq(kase || ': another''s', pg_temp.put('note', 'n2', ARRAY['deal:2', 'person:2']), NULL);
    PERFORM pg_temp.eq(kase || ': at all places', pg_temp.words('note', 'n1') * 100 + pg_temp.words('activity', 'a1') * 10 + pg_temp.words('activity', 'a2'), 313);
    stamp := (SELECT timeline_choice_at FROM crm_connections WHERE id = c);
    t := crm_timeline_id(c, 'activity', 'a1', 'task');
    IF (SELECT count(*) FROM tasks WHERE id = t AND status = 'pending' AND contact_id = pg_temp.of('person', 1)) <> 1 THEN RAISE EXCEPTION '%: no task', kase; END IF;
    CASE kase
      WHEN 'private deal' THEN PERFORM crm_leave_out_links('tp-a', c, 'deal', ARRAY['1']);
      WHEN 'private person' THEN PERFORM crm_leave_out_links('tp-a', c, 'person', ARRAY['1']);
      WHEN 'private company' THEN PERFORM crm_leave_out_links('tp-a', c, 'company', ARRAY['1']);
      WHEN 'deleted there' THEN UPDATE crm_external_ids SET remote_deleted_at = now() WHERE connection_id = c AND object = 'deal' AND remote_id = '1';
      WHEN 'deleted here' THEN UPDATE crm_external_ids SET tombstoned_at = now() WHERE connection_id = c AND object = 'person' AND remote_id = '1';
      WHEN 'link gone' THEN DELETE FROM crm_external_ids WHERE connection_id = c AND object = 'person' AND remote_id = '1';
      WHEN 'filter' THEN UPDATE crm_connections SET settings = settings || '{"pull_filter_remote_id": "7"}' WHERE id = c;
      WHEN 'private on' THEN UPDATE crm_connections SET settings = settings || '{"pull_private_records": true}' WHERE id = c;
      WHEN 'private off' THEN UPDATE crm_connections SET settings = settings - 'pull_private_records' WHERE id = c;
      WHEN 'other pipeline' THEN UPDATE crm_connections SET settings = settings || '{"pull_pipeline_remote_ids": ["2"]}' WHERE id = c;
      WHEN 'ended' THEN UPDATE crm_connections SET status = 'disconnected', disconnected_at = now() WHERE id = c;
    END CASE;
    PERFORM pg_temp.eq(kase || ': gone everywhere', pg_temp.words('note', 'n1') + pg_temp.words('activity', 'a1') + pg_temp.words('activity', 'a2'), 0);
    SELECT k.status::text AS status, k.title, k.description, k.due_date, k.contact_id, k.company_id, k.metadata INTO x FROM tasks k WHERE k.id = t;
    IF x.status <> 'cancelled' OR x.description IS NOT NULL OR x.due_date IS NOT NULL OR x.contact_id IS NOT NULL OR x.company_id IS NOT NULL OR x.metadata ? 'crm_deal_id' OR x.title <> 'Activity in Acme CRM' THEN
      RAISE EXCEPTION '%: the task: %', kase, to_jsonb(x); END IF;
    IF EXISTS (SELECT 1 FROM crm_external_ids WHERE connection_id = c AND object IN ('note', 'activity') AND remote_id IN ('n1', 'a1', 'a2') AND field_hash IS NOT NULL) THEN RAISE EXCEPTION '%: the hash', kase; END IF;
    n := CASE WHEN kase IN ('filter', 'private on', 'private off', 'other pipeline', 'ended') THEN 0 ELSE 1 END;
    IF (n = 0) <> ((SELECT timeline_choice_at FROM crm_connections WHERE id = c) IS DISTINCT FROM stamp) THEN RAISE EXCEPTION '%: the stamp', kase; END IF;
    PERFORM pg_temp.eq(kase || ': what names others', pg_temp.words('note', 'n2'), n * 2);
    -- not written while it may not be seen, whatever the caller thought
    IF kase NOT IN ('ended', 'filter', 'private on', 'private off') THEN
      PERFORM pg_temp.eq(kase || ': not written', pg_temp.put('note', 'n1', all_names), 'parent_not_pulled');
      PERFORM pg_temp.eq(kase || ': none', pg_temp.words('note', 'n1'), 0);
    END IF;
    FOR i IN 1..6 LOOP PERFORM pg_temp.tried('note'); PERFORM pg_temp.tried('activity'); END LOOP;
    PERFORM pg_temp.eq(kase || ': given up', pg_temp.asked('note') || pg_temp.asked('activity'), '');
    -- and back
    CASE kase
      WHEN 'private deal' THEN PERFORM crm_note_records('tp-a', c, 'deal', '[{"remote_id": "1"}]');
      WHEN 'private person' THEN PERFORM crm_note_records('tp-a', c, 'person', '[{"remote_id": "1"}]');
      WHEN 'private company' THEN PERFORM crm_note_records('tp-a', c, 'company', '[{"remote_id": "1"}]');
      WHEN 'deleted there' THEN UPDATE crm_external_ids SET remote_deleted_at = NULL WHERE connection_id = c AND object = 'deal' AND remote_id = '1';
      WHEN 'deleted here' THEN UPDATE crm_external_ids SET tombstoned_at = NULL WHERE connection_id = c AND object = 'person' AND remote_id = '1';
      WHEN 'link gone' THEN INSERT INTO crm_external_ids (organization_id, connection_id, object, sellton_id, remote_id) VALUES ('tp-a', c, 'person', pg_temp.of('person', 1), '1');
      WHEN 'filter' THEN UPDATE crm_connections SET settings = settings - 'pull_filter_remote_id' WHERE id = c;
      WHEN 'other pipeline' THEN
        IF (SELECT string_agg(remote_id, ',') FROM crm_external_ids WHERE connection_id = c AND private_remote_at IS NOT NULL) <> '1' THEN RAISE EXCEPTION 'the deals of it'; END IF;
        UPDATE crm_connections SET settings = settings - 'pull_pipeline_remote_ids' WHERE id = c;
        PERFORM pg_temp.eq('not read yet', pg_temp.put('note', 'n1', all_names), 'parent_not_pulled');
        PERFORM crm_note_records('tp-a', c, 'deal', '[{"remote_id": "1"}]');
      WHEN 'ended' THEN UPDATE crm_connections SET status = 'active', disconnected_at = NULL WHERE id = c;
      ELSE NULL;
    END CASE;
    IF kase NOT IN ('private on', 'private off') THEN
      PERFORM pg_temp.eq(kase || ': asked for again', pg_temp.asked('note') || ' ' || pg_temp.asked('activity'), CASE WHEN n = 1 THEN 'n1 a1,a2' WHEN kase = 'other pipeline' THEN 'n1 a1,a2' ELSE ' ' END);
    END IF;
  END LOOP;
  PERFORM pg_temp.put('note', 'n1', all_names);
  PERFORM pg_temp.put('note', 'n2', ARRAY['deal:2', 'person:2']);
  PERFORM pg_temp.eq('written: asked no more', pg_temp.asked('note'), '');
  -- judged under other settings than there are now
  PERFORM pg_temp.eq('another choice', pg_temp.put('note', 'n1', ARRAY['deal:1'], false, '{"pull_private_records": true}'), 'parent_not_pulled');
  PERFORM pg_temp.eq('taken off, and left to the list', pg_temp.words('note', 'n1') || pg_temp.asked('note'), '0');
  PERFORM pg_temp.eq('without a choice as none', (SELECT q.skip_reason FROM crm_sync_timeline('tp-a', c, 'note', '[{"key": "n1", "names": ["deal:1"], "content": "x"}]', NULL) q), 'not_stored');
  PERFORM pg_temp.eq('not stored: asked for', pg_temp.asked('note'), 'n1');
  -- a row that names nothing is not written
  PERFORM pg_temp.eq('no names', (SELECT q.skip_reason FROM crm_sync_timeline('tp-a', c, 'note', '[{"key": "n9", "content": "x"}]', NULL) q), 'refused:22023:no_names');
  -- hidden by the engine: kept without a word; asked for at once when it waited for what may be seen by now
  PERFORM * FROM crm_sync_timeline('tp-a', c, 'note', '[{"key": "n3", "names": ["deal:1"], "remove": true, "waits": true}, {"key": "n4", "names": ["deal:99"], "remove": true, "waits": true},
    {"key": "n5", "names": ["deal:1"], "remove": true}, {"key": "n6", "names": ["deal:1"], "remove": true, "ask": true}]', NULL);
  PERFORM pg_temp.eq('asked', pg_temp.asked('note'), 'n1,n3,n6');
  INSERT INTO crm_external_ids (organization_id, connection_id, object, sellton_id, remote_id) VALUES ('tp-a', c, 'deal', gen_random_uuid(), '99');
  PERFORM pg_temp.eq('linked', pg_temp.asked('note'), 'n1,n3,n4,n6');
  -- another record of Sellton now
  PERFORM pg_temp.put('note', 'n2', ARRAY['deal:2', 'person:2']);
  UPDATE crm_external_ids SET sellton_id = gen_random_uuid() WHERE connection_id = c AND object = 'person' AND remote_id = '2';
  PERFORM pg_temp.eq('taken off and asked for', pg_temp.words('note', 'n2') || pg_temp.asked('note'), '0n1,n2,n3,n4,n6');
  -- what it does not name any more takes nothing off
  PERFORM pg_temp.put('note', 'n7', ARRAY['deal:2', 'company:2']);
  PERFORM pg_temp.put('note', 'n7', ARRAY['deal:2']);
  PERFORM crm_leave_out_links('tp-a', c, 'company', ARRAY['2']);
  PERFORM pg_temp.eq('its names now', pg_temp.words('note', 'n7'), 1);
  -- gone there: nothing is known of it any more
  PERFORM * FROM crm_sync_timeline('tp-a', c, 'note', '[{"key": "n2", "remove": true}]', NULL);
  IF EXISTS (SELECT 1 FROM crm_timeline_items WHERE remote_id = 'n2') OR EXISTS (SELECT 1 FROM crm_timeline_names WHERE remote_id = 'n2') THEN RAISE EXCEPTION 'gone'; END IF;
  -- a completed task keeps its state and no word
  PERFORM pg_temp.put('activity', 'a1', ARRAY['deal:1'], true);
  UPDATE tasks SET status = 'completed' WHERE id = t;
  PERFORM crm_leave_out_links('tp-a', c, 'deal', ARRAY['1']);
  PERFORM pg_temp.eq('completed', (SELECT status::text FROM tasks WHERE id = t), 'completed');
  PERFORM pg_temp.eq('no word', pg_temp.words('activity', 'a1'), 0);
  -- and its words again when it may be seen again: open there, then done there
  PERFORM crm_note_records('tp-a', c, 'deal', '[{"remote_id": "1"}]');
  PERFORM pg_temp.put('activity', 'a1', ARRAY['deal:1'], true);
  PERFORM pg_temp.eq('words again', (SELECT status::text || title || description || (metadata->>'crm_deal_id' = pg_temp.of('deal', 1)::text) || (SELECT i2.words_off FROM crm_timeline_items i2 WHERE i2.remote_id = 'a1' AND i2.object = 'activity') || (due_date = '2026-12-09') FROM tasks WHERE id = t),
    'completedwords-activity-a1.words-activity-a1.truefalsetrue');
  PERFORM crm_leave_out_links('tp-a', c, 'deal', ARRAY['1']);
  PERFORM pg_temp.eq('no word', pg_temp.words('activity', 'a1'), 0);
  PERFORM crm_note_records('tp-a', c, 'deal', '[{"remote_id": "1"}]');
  PERFORM * FROM crm_sync_timeline('tp-a', c, 'activity', jsonb_build_array(jsonb_build_object('key', 'a1', 'names', '["deal:1"]'::jsonb, 'deal_id', pg_temp.of('deal', 1), 'content', 'x',
    'task', '{"done": true, "title": "words-activity-a1.", "description": "d"}'::jsonb)), NULL);
  PERFORM pg_temp.eq('words again', (SELECT status::text || title || description || (metadata->>'remote_done') FROM tasks WHERE id = t), 'completedwords-activity-a1.dtrue');
  -- how often it is asked for: five answers; a fault of the remote is none, and goes behind the others; a weekly list that holds it begins anew
  DELETE FROM crm_timeline_items;
  PERFORM * FROM crm_sync_timeline('tp-a', c, 'note', '[{"key": "q1", "names": ["deal:1"], "remove": true, "ask": true}, {"key": "q2", "names": ["deal:1"], "remove": true, "ask": true}]', NULL);
  FOR i IN 1..9 LOOP PERFORM pg_temp.asked('note'); END LOOP;
  PERFORM crm_timeline_answered('tp-a', c, 'note', '{}', ARRAY['q1']);
  PERFORM pg_temp.eq('behind', (SELECT q FROM crm_timeline_asked('tp-a', c, 'note', 1) q), 'q2');
  FOR i IN 1..5 LOOP
    PERFORM crm_timeline_answered('tp-a', c, 'note', ARRAY['q2'], ARRAY['q1']);
    PERFORM * FROM crm_sync_timeline('tp-a', c, 'note', '[{"key": "q2", "names": ["deal:1"], "remove": true, "ask": true}]', NULL);   -- hidden again
  END LOOP;
  PERFORM pg_temp.eq('five answers', pg_temp.asked('note'), 'q1');
  INSERT INTO crm_external_ids (organization_id, connection_id, object, sellton_id, remote_id, created_at) VALUES ('tp-a', c, 'note', gen_random_uuid(), 'q2', now() - interval '1 day') ON CONFLICT DO NOTHING;
  INSERT INTO crm_sync_runs (organization_id, connection_id, mode, objects, started_at) VALUES ('tp-a', c, 'reconcile', '{note}', now() - interval '1 hour') RETURNING id INTO run;
  PERFORM crm_reconcile_page('tp-a', c, run, 'note', ARRAY['q2']);
  PERFORM crm_reconcile_end('tp-a', c, run, 'note');
  PERFORM pg_temp.eq('anew', pg_temp.asked('note'), 'q1,q2');
  -- merged or deleted there: read once more; a delete here or a private one: not
  DELETE FROM crm_timeline_items;
  PERFORM pg_temp.put('note', 'g1', ARRAY['person:1']);
  UPDATE crm_external_ids SET remote_deleted_at = now(), merged_into_remote_id = '2' WHERE connection_id = c AND object = 'person' AND remote_id = '1';
  PERFORM pg_temp.eq('merged', pg_temp.words('note', 'g1') || pg_temp.asked('note'), '0g1');
  UPDATE crm_external_ids SET remote_deleted_at = NULL, merged_into_remote_id = NULL WHERE connection_id = c;
  -- a task a person finished or edited: exactly as they left it when a choice or the end of the connection takes it off; when the record
  -- itself may not be seen any more, the words of the CRM go and theirs stay
  UPDATE crm_connections SET status = 'active', settings = '{}' WHERE id = c;
  PERFORM crm_note_records('tp-a', c, o2, '[{"remote_id": "1"}, {"remote_id": "2"}]') FROM unnest(ARRAY['deal', 'person', 'company']) o2;
  FOREACH kase IN ARRAY ARRAY['filter', 'private on', 'private off', 'other pipeline', 'ended', 'the engine'] LOOP
    DELETE FROM crm_timeline_items; DELETE FROM tasks;
    PERFORM pg_temp.eq(kase || ': written', (SELECT count(pg_temp.put('activity', k, all_names, true)) FROM unnest(ARRAY['p1', 'p2', 'p3', 'p4', 'p5', 'p6']) k), 0::bigint);
    UPDATE tasks SET status = 'completed' WHERE id = crm_timeline_id(c, 'activity', 'p1', 'task');
    UPDATE tasks SET status = 'completed', title = 'Mine' WHERE id = crm_timeline_id(c, 'activity', 'p2', 'task');
    UPDATE tasks SET description = 'Typed' WHERE id = crm_timeline_id(c, 'activity', 'p3', 'task');
    UPDATE tasks SET due_date = '2027-01-01' WHERE id = crm_timeline_id(c, 'activity', 'p4', 'task');
    UPDATE tasks SET title = 'Mine too' WHERE id = crm_timeline_id(c, 'activity', 'p6', 'task');
    before := (SELECT jsonb_object_agg(k.metadata->>'crm_remote_id', to_jsonb(k)) FROM tasks k);
    CASE kase
      WHEN 'filter' THEN UPDATE crm_connections SET settings = settings || '{"pull_filter_remote_id": "7"}' WHERE id = c;
      WHEN 'private on' THEN UPDATE crm_connections SET settings = settings || '{"pull_private_records": true}' WHERE id = c;
      WHEN 'private off' THEN UPDATE crm_connections SET settings = settings - 'pull_private_records' WHERE id = c;
      WHEN 'other pipeline' THEN UPDATE crm_connections SET settings = settings || '{"pull_pipeline_remote_ids": ["2"]}' WHERE id = c;
      WHEN 'ended' THEN UPDATE crm_connections SET status = 'disconnected' WHERE id = c; UPDATE crm_connections SET status = 'active' WHERE id = c;
      WHEN 'the engine' THEN PERFORM * FROM crm_sync_timeline('tp-a', c, 'activity', (SELECT jsonb_agg(jsonb_build_object('key', k, 'names', to_jsonb(all_names), 'remove', true, 'cause', 'choice'))
        FROM unnest(ARRAY['p1', 'p2', 'p3', 'p4', 'p5', 'p6']) k), '{}');
    END CASE;
    FOR x IN SELECT k.*, k.metadata->>'crm_remote_id' AS ref FROM tasks k LOOP
      IF x.ref <> 'p5' AND to_jsonb(x) - 'ref' <> before->x.ref THEN RAISE EXCEPTION '%: % is not as it was: % %', kase, x.ref, to_jsonb(x), before->x.ref; END IF;
      IF x.ref = 'p5' AND (x.status <> 'cancelled' OR x.description IS NOT NULL) THEN RAISE EXCEPTION '%: nobody''s: %', kase, to_jsonb(x); END IF;
    END LOOP;
    -- read again and judged hidden by the same choice, or marked by it once more: still as it was
    PERFORM * FROM crm_sync_timeline('tp-a', c, 'activity', jsonb_build_array(jsonb_build_object('key', 'p1', 'names', to_jsonb(all_names), 'remove', true, 'waits', true)), '{}');
    PERFORM crm_leave_out_links('tp-a', c, 'deal', ARRAY['1'], false) WHERE kase = 'other pipeline';
    PERFORM pg_temp.eq(kase || ': still', (SELECT to_jsonb(k) FROM tasks k WHERE k.id = crm_timeline_id(c, 'activity', 'p1', 'task')), before->'p1');
    -- it names another record now, or is private itself
    PERFORM * FROM crm_sync_timeline('tp-a', c, 'activity', jsonb_build_array(jsonb_build_object('key', 'p1', 'names', '["deal:1"]'::jsonb, 'remove', true)), '{}');
    PERFORM * FROM crm_sync_timeline('tp-a', c, 'activity', jsonb_build_array(jsonb_build_object('key', 'p4', 'names', to_jsonb(all_names), 'remove', true, 'cause', 'record')), '{}');
    PERFORM * FROM crm_sync_timeline('tp-a', c, 'activity', jsonb_build_array(jsonb_build_object('key', 'p3', 'names', to_jsonb(all_names || 'person:2'::text), 'remove', true)), '{}');
    PERFORM pg_temp.eq(kase || ': the record', (SELECT string_agg(concat_ws('/', k.metadata->>'crm_remote_id', k.title, COALESCE(k.description, '-')), ' ' ORDER BY k.metadata->>'crm_remote_id') FROM tasks k WHERE k.metadata->>'crm_remote_id' IN ('p1', 'p3', 'p4')),
      'p1/Activity in Acme CRM/- p3/Activity in Acme CRM/- p4/Activity in Acme CRM/-');
    -- the record itself
    PERFORM crm_leave_out_links('tp-a', c, 'deal', ARRAY['1']);
    PERFORM pg_temp.eq(kase || ': all of it goes', (SELECT string_agg(concat_ws('/', k.metadata->>'crm_remote_id', k.status, k.title, COALESCE(k.description, '-'), COALESCE(k.due_date::date::text, '-'), COALESCE(k.contact_id::text, '-'), COALESCE(k.metadata->>'crm_deal_id', '-')), ' ' ORDER BY k.metadata->>'crm_remote_id') FROM tasks k),
      'p1/completed/Activity in Acme CRM/-/-/-/- p2/completed/Activity in Acme CRM/-/-/-/- p3/cancelled/Activity in Acme CRM/-/-/-/- p4/cancelled/Activity in Acme CRM/-/-/-/- p5/cancelled/Activity in Acme CRM/-/-/-/- p6/cancelled/Activity in Acme CRM/-/-/-/-');
    -- and back: the words of the CRM where nobody typed since
    UPDATE tasks SET title = 'Later' WHERE id = crm_timeline_id(c, 'activity', 'p2', 'task');
    UPDATE crm_connections SET settings = settings - 'pull_pipeline_remote_ids' - 'pull_filter_remote_id' WHERE id = c;
    PERFORM crm_note_records('tp-a', c, 'deal', '[{"remote_id": "1"}]');
    PERFORM pg_temp.put('activity', k, all_names, true) FROM unnest(ARRAY['p1', 'p2', 'p3', 'p4', 'p5', 'p6']) k;
    PERFORM pg_temp.eq(kase || ': back', (SELECT string_agg(concat_ws('/', k.metadata->>'crm_remote_id', k.status, replace(k.title, 'words-activity-', 'w-'), replace(k.description, 'words-activity-', 'w-'), k.due_date::date, k.contact_id IS NOT NULL, (SELECT i2.words_off FROM crm_timeline_items i2 WHERE i2.object = 'activity' AND i2.remote_id = k.metadata->>'crm_remote_id')), ' ' ORDER BY k.metadata->>'crm_remote_id') FROM tasks k),
      'p1/completed/w-p1./w-p1./2026-12-09/t/f p2/completed/Later/w-p2./2026-12-09/t/f p3/pending/w-p3./w-p3./2026-12-09/t/f p4/pending/w-p4./w-p4./2026-12-09/t/f p5/pending/w-p5./w-p5./2026-12-09/t/f p6/pending/w-p6./w-p6./2026-12-09/t/f');
    -- what a person types is not written over while it is shown
    UPDATE tasks SET title = 'Mine', due_date = '2027-01-01', description = 'Typed' WHERE id = crm_timeline_id(c, 'activity', 'p5', 'task');
    PERFORM pg_temp.put('activity', 'p5', all_names, true);
    PERFORM pg_temp.eq(kase || ': typed', (SELECT title || due_date::date || description FROM tasks WHERE id = crm_timeline_id(c, 'activity', 'p5', 'task')), 'Mine2027-01-01Typed');
  END LOOP;
  UPDATE crm_connections SET settings = '{}' WHERE id = c;
  PERFORM crm_note_records('tp-a', c, o2, '[{"remote_id": "1"}, {"remote_id": "2"}]') FROM unnest(ARRAY['deal', 'person', 'company']) o2;
  -- others write the data of a task whole, also old data: what the sync knows of its words is not there
  DELETE FROM crm_timeline_items; DELETE FROM tasks;
  PERFORM pg_temp.put('activity', k, all_names, true) FROM unnest(ARRAY['p1', 'p2', 'p3']) k;
  UPDATE tasks SET metadata = '{"old": 1}';
  UPDATE tasks SET status = 'completed' WHERE id = crm_timeline_id(c, 'activity', 'p1', 'task');
  UPDATE tasks SET description = 'Typed' WHERE id = crm_timeline_id(c, 'activity', 'p2', 'task');
  PERFORM crm_leave_out_links('tp-a', c, 'deal', ARRAY['1']);
  UPDATE tasks SET metadata = '{"old": 1}' WHERE status = 'completed';
  PERFORM crm_note_records('tp-a', c, 'deal', '[{"remote_id": "1"}]');
  PERFORM pg_temp.put('activity', 'p1', all_names, true);
  PERFORM pg_temp.eq('words again', (SELECT status::text || title FROM tasks WHERE id = crm_timeline_id(c, 'activity', 'p1', 'task')), 'completedwords-activity-p1.');
  PERFORM pg_temp.put('activity', k, all_names, true) FROM unnest(ARRAY['p2', 'p3']) k;
  UPDATE tasks SET description = 'Typed', metadata = '{"old": 1}' WHERE id = crm_timeline_id(c, 'activity', 'p2', 'task');
  UPDATE crm_connections SET settings = settings || '{"pull_filter_remote_id": "8"}' WHERE id = c;
  PERFORM pg_temp.eq('told apart', (SELECT string_agg(status || COALESCE(description, '-'), ' ' ORDER BY id = crm_timeline_id(c, 'activity', 'p3', 'task')) FROM tasks WHERE status <> 'completed'), 'pendingTyped cancelled-');
  -- nothing known of its words: a person's on a choice, the sync's when it is the record
  PERFORM pg_temp.put('activity', 'p4', all_names, true);
  UPDATE crm_timeline_items SET synced = NULL WHERE remote_id = 'p4';
  UPDATE crm_connections SET settings = '{}' WHERE id = c;
  PERFORM pg_temp.eq('not known', (SELECT status::text || title FROM tasks WHERE id = crm_timeline_id(c, 'activity', 'p4', 'task')), 'pendingwords-activity-p4.');
  PERFORM crm_leave_out_links('tp-a', c, 'deal', ARRAY['1']);
  PERFORM pg_temp.eq('not known, the record', (SELECT status::text || title FROM tasks WHERE id = crm_timeline_id(c, 'activity', 'p4', 'task')), 'cancelledActivity in Acme CRM');
  PERFORM crm_note_records('tp-a', c, 'deal', '[{"remote_id": "1"}]');
  -- a question is taken until it is answered or put back; one nobody answered is asked again after half an hour, and ends
  DELETE FROM crm_timeline_items; DELETE FROM tasks;
  PERFORM * FROM crm_sync_timeline('tp-a', c, 'note', '[{"key": "q1", "names": ["deal:1"], "remove": true, "ask": true}]', NULL);
  FOR i IN 1..5 LOOP
    PERFORM pg_temp.eq('taken ' || i, (SELECT string_agg(q, ',') FROM crm_timeline_asked('tp-a', c, 'note', 200) q), 'q1');
    PERFORM pg_temp.eq('by one', (SELECT string_agg(q, ',') FROM crm_timeline_asked('tp-a', c, 'note', 200) q), NULL);
    UPDATE crm_timeline_items SET asked_at = asked_at - interval '29 minutes';
    PERFORM pg_temp.eq('not yet', (SELECT string_agg(q, ',') FROM crm_timeline_asked('tp-a', c, 'note', 200) q), NULL);
    UPDATE crm_timeline_items SET asked_at = asked_at - interval '2 minutes';
  END LOOP;
  -- what is put back keeps its place; what changed meanwhile is asked for at once
  PERFORM * FROM crm_sync_timeline('tp-a', c, 'note', '[{"key": "q2", "names": ["deal:1"], "remove": true, "ask": true}, {"key": "q3", "names": ["deal:1"], "remove": true, "ask": true}]', NULL);
  FOR i IN 1..2 LOOP
    PERFORM pg_temp.eq('its place', (SELECT q FROM crm_timeline_asked('tp-a', c, 'note', 1) q), 'q2');
    PERFORM crm_timeline_answered('tp-a', c, 'note', '{}', '{}', ARRAY['q2']);
  END LOOP;
  PERFORM * FROM crm_timeline_asked('tp-a', c, 'note', 9);
  PERFORM crm_leave_out_links('tp-a', c, 'deal', ARRAY['1']);
  PERFORM crm_note_records('tp-a', c, 'deal', '[{"remote_id": "1"}]');
  PERFORM pg_temp.eq('at once', pg_temp.asked('note'), 'q1,q2,q3');
  DELETE FROM crm_timeline_items WHERE remote_id <> 'q1'; UPDATE crm_timeline_items SET tries = 5;
  PERFORM pg_temp.eq('it ends', (SELECT string_agg(q, ',') FROM crm_timeline_asked('tp-a', c, 'note', 200) q), NULL);
  DELETE FROM crm_timeline_items;
  -- deleted there: a finished task stays finished, the CRM's words go
  DELETE FROM crm_timeline_items; DELETE FROM tasks;
  PERFORM pg_temp.put('activity', 'p1', all_names, true);
  UPDATE tasks SET status = 'completed';
  PERFORM * FROM crm_sync_timeline('tp-a', c, 'activity', '[{"key": "p1", "remove": true}]', '{}');
  PERFORM pg_temp.eq('gone there', (SELECT status::text || title FROM tasks), 'completedActivity in Acme CRM');
  -- a setting that says nothing of what may be seen takes nothing off
  UPDATE crm_connections SET status = 'active' WHERE id = c;
  PERFORM crm_note_records('tp-a', c, 'deal', '[{"remote_id": "1"}]');
  PERFORM pg_temp.put('note', 'n1', ARRAY['deal:1']);
  stamp := (SELECT timeline_choice_at FROM crm_connections WHERE id = c);
  UPDATE crm_connections SET settings = settings || '{"watch_signals": true}', paused = true WHERE id = c;
  PERFORM pg_temp.eq('stays', pg_temp.words('note', 'n1'), 1);
  PERFORM pg_temp.eq('no stamp', (SELECT timeline_choice_at FROM crm_connections WHERE id = c), stamp);
END $$;
ROLLBACK;
