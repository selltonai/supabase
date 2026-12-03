-- Disposable database only, after 511 and tests/fixtures/crm-timeline-bootstrap.sql. Rolled back.
-- docs/CONTRACT_CRM.md 9.15 (511): the moment a record may not be seen any more, nothing of a note or an activity that names it is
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
  INSERT INTO crm_connections (organization_id, provider, status, auth_type) VALUES ('tp-a', 'acme_crm', 'active', 'oauth') RETURNING id INTO c;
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
      'description', w, 'assigned_to_user_id', 'tp-u1', 'deal_id', d, 'contact_id', p, 'company_id', k));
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
CREATE FUNCTION pg_temp.asked(p_object text) RETURNS text LANGUAGE sql AS $$
  SELECT COALESCE(string_agg(q, ',' ORDER BY q), '') FROM crm_timeline_asked('tp-a', pg_temp.id('c'), p_object, 200) q
$$;

DO $$
DECLARE
  c uuid; kase text; n integer; i integer; t uuid; x record; all_names text[] := ARRAY['deal:1', 'person:1', 'company:1'];
BEGIN
  PERFORM pg_temp.make();
  c := pg_temp.id('c');
  FOREACH kase IN ARRAY ARRAY['private deal', 'private person', 'private company', 'deleted there', 'deleted here', 'link gone', 'filter', 'private on', 'private off', 'other pipeline', 'ended'] LOOP
    PERFORM pg_temp.eq(kase || ': a note', pg_temp.put('note', 'n1', all_names), NULL);
    PERFORM pg_temp.eq(kase || ': a task', pg_temp.put('activity', 'a1', all_names, true), NULL);
    PERFORM pg_temp.eq(kase || ': a row', pg_temp.put('activity', 'a2', all_names), NULL);
    PERFORM pg_temp.eq(kase || ': another''s', pg_temp.put('note', 'n2', ARRAY['deal:2', 'person:2']), NULL);
    PERFORM pg_temp.eq(kase || ': at all places', pg_temp.words('note', 'n1') * 100 + pg_temp.words('activity', 'a1') * 10 + pg_temp.words('activity', 'a2'), 313);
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
    SELECT k.status::text AS status, k.title, k.description, k.contact_id, k.company_id, k.metadata INTO x FROM tasks k WHERE k.id = t;
    IF x.status <> 'cancelled' OR x.description IS NOT NULL OR x.contact_id IS NOT NULL OR x.company_id IS NOT NULL OR x.metadata ? 'crm_deal_id' OR x.title <> 'Activity in Acme CRM' THEN
      RAISE EXCEPTION '%: the task: %', kase, to_jsonb(x); END IF;
    IF EXISTS (SELECT 1 FROM crm_external_ids WHERE connection_id = c AND object IN ('note', 'activity') AND remote_id IN ('n1', 'a1', 'a2') AND field_hash IS NOT NULL) THEN RAISE EXCEPTION '%: the hash', kase; END IF;
    n := CASE WHEN kase IN ('filter', 'private on', 'private off', 'other pipeline', 'ended') THEN 0 ELSE 1 END;
    PERFORM pg_temp.eq(kase || ': what names others', pg_temp.words('note', 'n2'), n * 2);
    -- not written while it may not be seen, whatever the caller thought
    IF kase NOT IN ('ended', 'filter', 'private on', 'private off') THEN
      PERFORM pg_temp.eq(kase || ': not written', pg_temp.put('note', 'n1', all_names), 'parent_not_pulled');
      PERFORM pg_temp.eq(kase || ': none', pg_temp.words('note', 'n1'), 0);
    END IF;
    FOR i IN 1..6 LOOP PERFORM pg_temp.asked('note'); PERFORM pg_temp.asked('activity'); END LOOP;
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
      PERFORM pg_temp.eq(kase || ': asked for again', pg_temp.asked('note') || ' ' || pg_temp.asked('activity'), CASE n WHEN 1 THEN 'n1 a1,a2' ELSE 'n1,n2 a1,a2' END);
    END IF;
  END LOOP;
  PERFORM pg_temp.put('note', 'n1', all_names);
  PERFORM pg_temp.put('note', 'n2', ARRAY['deal:2', 'person:2']);
  PERFORM pg_temp.eq('written: asked no more', pg_temp.asked('note'), '');
  -- judged under other settings than there are now
  PERFORM pg_temp.eq('another choice', pg_temp.put('note', 'n1', ARRAY['deal:1'], false, '{"pull_private_records": true}'), 'parent_not_pulled');
  PERFORM pg_temp.eq('taken off and asked for', pg_temp.words('note', 'n1') || pg_temp.asked('note'), '0n1');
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
  -- the lists are read in full after the connection was ended
  INSERT INTO crm_sync_cursors (organization_id, connection_id, object, cursor, since_watermark, object_done) VALUES ('tp-a', c, 'note', 'x', 'w', true), ('tp-a', c, 'deal', 'x', 'w', true)
    ON CONFLICT (connection_id, object) DO UPDATE SET cursor = 'x', since_watermark = 'w', object_done = true;
  UPDATE crm_connections SET status = 'disconnected' WHERE id = c;
  PERFORM pg_temp.eq('in full', (SELECT string_agg(object || COALESCE(since_watermark, '-') || COALESCE(cursor, '-') || object_done, ' ' ORDER BY object) FROM crm_sync_cursors WHERE connection_id = c AND object IN ('note', 'deal')), 'dealwxtrue note--false');
  -- a setting that says nothing of what may be seen takes nothing off
  UPDATE crm_connections SET status = 'active' WHERE id = c;
  PERFORM crm_note_records('tp-a', c, 'deal', '[{"remote_id": "1"}]');
  PERFORM pg_temp.put('note', 'n1', ARRAY['deal:1']);
  UPDATE crm_connections SET settings = settings || '{"watch_signals": true}', paused = true WHERE id = c;
  PERFORM pg_temp.eq('stays', pg_temp.words('note', 'n1'), 1);
END $$;
ROLLBACK;
