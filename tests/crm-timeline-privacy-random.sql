-- Disposable database only, after 511 and tests/fixtures/crm-timeline-bootstrap.sql. Rolled back. 250 runs (more with PGOPTIONS="-c laneb.runs=1000"): what may be seen
-- changes at any step, between any two writes. After every step nothing of what names an unseen record is anywhere; at the end, once
-- what is asked for was read, everything of what may be seen is there.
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

CREATE TABLE pg_temp.remote (object text, key text, names text[], task boolean, PRIMARY KEY (object, key));
CREATE FUNCTION pg_temp.seen(p_names text[]) RETURNS boolean LANGUAGE sql STABLE AS $$
  SELECT NOT EXISTS (SELECT 1 FROM unnest(p_names) m WHERE NOT EXISTS (SELECT 1 FROM crm_external_ids x
    WHERE x.connection_id = pg_temp.id('c') AND x.object || ':' || x.remote_id = m
      AND x.private_remote_at IS NULL AND x.remote_deleted_at IS NULL AND x.tombstoned_at IS NULL))
$$;
DO $$
DECLARE
  c uuid; run integer; step integer; k integer; o2 text; key1 text; nm text[]; w record; i record; what text; shown integer := 0; hidden integer := 0; ended boolean; flips integer := 0; begun timestamptz;
  runs integer := COALESCE(NULLIF(current_setting('laneb.runs', true), ''), '250')::int;
BEGIN
  PERFORM setseed(0.511);
  PERFORM pg_temp.make();
  c := pg_temp.id('c');
  FOR run IN 1..runs LOOP
    DELETE FROM pg_temp.remote;
    DELETE FROM crm_timeline_items;
    DELETE FROM deal_activities; DELETE FROM contact_activities; DELETE FROM company_activities; DELETE FROM tasks;
    DELETE FROM crm_external_ids WHERE connection_id = c AND object IN ('note', 'activity');
    UPDATE crm_external_ids SET private_remote_at = NULL, remote_deleted_at = NULL, tombstoned_at = NULL WHERE connection_id = c;
    INSERT INTO crm_external_ids (organization_id, connection_id, object, sellton_id, remote_id) SELECT 'tp-a', c, x.kind, x.sellton_id, x.n::text FROM pg_temp.world x ON CONFLICT DO NOTHING;
    UPDATE crm_connections SET status = 'active', settings = '{}' WHERE id = c;
    begun := (SELECT q.timeline_choice_at FROM crm_connections q WHERE q.id = c);
    FOR k IN 1..4 LOOP
      o2 := CASE WHEN k <= 2 THEN 'note' ELSE 'activity' END;
      nm := ARRAY(SELECT x.kind || ':' || x.n FROM pg_temp.world x WHERE random() < 0.35 ORDER BY x.kind, x.n);
      IF cardinality(nm) = 0 THEN nm := ARRAY['deal:1']; END IF;
      INSERT INTO pg_temp.remote VALUES (o2, o2 || k, nm, o2 = 'activity' AND random() < 0.5);
    END LOOP;
    FOR step IN 1..12 LOOP
      what := (ARRAY['write', 'write', 'write', 'hide', 'leave', 'note', 'tomb', 'cut', 'link', 'choice', 'end', 'ask', 'old choice', 'held back'])[1 + floor(random() * 14)::int];
      SELECT * INTO w FROM pg_temp.world ORDER BY random() LIMIT 1;
      SELECT * INTO i FROM pg_temp.remote ORDER BY random() LIMIT 1;
      ended := (SELECT status = 'disconnected' FROM crm_connections WHERE id = c);
      CASE what
        WHEN 'write' THEN IF NOT ended THEN PERFORM pg_temp.put(i.object, i.key, i.names, i.task); END IF;
        WHEN 'old choice' THEN IF NOT ended THEN PERFORM pg_temp.put(i.object, i.key, i.names, i.task, '{"pull_filter_remote_id": "old"}'); END IF; begun := NULL;   -- the choice was changed since
        WHEN 'held back' THEN IF NOT ended THEN PERFORM * FROM crm_sync_timeline('tp-a', c, i.object, jsonb_build_array(jsonb_build_object('key', i.key, 'names', to_jsonb(i.names), 'remove', true, 'ask', true)), '{}'); END IF;
        WHEN 'hide' THEN UPDATE crm_external_ids SET remote_deleted_at = CASE WHEN remote_deleted_at IS NULL THEN now() END WHERE connection_id = c AND object = w.kind AND remote_id = w.n::text;
        WHEN 'leave' THEN PERFORM crm_leave_out_links('tp-a', c, w.kind, ARRAY[w.n::text]);
        WHEN 'note' THEN IF NOT ended THEN PERFORM crm_note_records('tp-a', c, w.kind, jsonb_build_array(jsonb_build_object('remote_id', w.n::text))); END IF;
        WHEN 'tomb' THEN UPDATE crm_external_ids SET tombstoned_at = CASE WHEN tombstoned_at IS NULL THEN now() END WHERE connection_id = c AND object = w.kind AND remote_id = w.n::text;
        WHEN 'cut' THEN DELETE FROM crm_external_ids WHERE connection_id = c AND object = w.kind AND remote_id = w.n::text;
        WHEN 'link' THEN INSERT INTO crm_external_ids (organization_id, connection_id, object, sellton_id, remote_id) VALUES ('tp-a', c, w.kind, w.sellton_id, w.n::text) ON CONFLICT DO NOTHING;
        WHEN 'choice' THEN UPDATE crm_connections SET settings = (ARRAY['{}', '{"pull_private_records": true}', '{"pull_pipeline_remote_ids": ["1"]}', '{"pull_pipeline_remote_ids": ["2"]}'])[1 + floor(random() * 4)::int]::jsonb WHERE id = c;
        WHEN 'end' THEN UPDATE crm_connections SET status = CASE WHEN status = 'active' THEN 'disconnected' ELSE 'active' END WHERE id = c;
        WHEN 'ask' THEN PERFORM pg_temp.tried(i.object);
      END CASE;
      ended := (SELECT status = 'disconnected' FROM crm_connections WHERE id = c);
      FOR i IN SELECT r.*, pg_temp.seen(r.names) AS seen FROM pg_temp.remote r LOOP
        IF (ended OR NOT i.seen) AND pg_temp.words(i.object, i.key) > 0 THEN RAISE EXCEPTION 'run % step % %: % % is shown', run, step, what, i.object, i.key; END IF;
        IF NOT i.seen THEN flips := flips + 1; END IF;
      END LOOP;
    END LOOP;
    -- the connection is open; what is asked for is read by its id, and what never came is read by the list
    UPDATE crm_connections SET status = 'active' WHERE id = c;
    FOR i IN SELECT r.* FROM pg_temp.remote r WHERE NOT EXISTS (SELECT 1 FROM crm_timeline_items x WHERE x.object = r.object AND x.remote_id = r.key)
               OR (SELECT q.timeline_choice_at FROM crm_connections q WHERE q.id = c) IS DISTINCT FROM begun LOOP   -- the lists are read in full
      PERFORM pg_temp.put(i.object, i.key, i.names, i.task);
    END LOOP;
    UPDATE crm_timeline_items SET tries = 0, asked_at = NULL;   -- after five answers: the next weekly list
    FOREACH o2 IN ARRAY ARRAY['note', 'activity'] LOOP
      FOR key1 IN SELECT * FROM crm_timeline_asked('tp-a', c, o2, 200) LOOP
        SELECT * INTO i FROM pg_temp.remote r WHERE r.object = o2 AND r.key = key1;
        PERFORM pg_temp.put(i.object, i.key, i.names, i.task);
      END LOOP;
    END LOOP;
    FOR i IN SELECT r.*, pg_temp.seen(r.names) AS seen FROM pg_temp.remote r LOOP
      k := pg_temp.words(i.object, i.key);
      IF i.seen <> (k > 0) THEN RAISE EXCEPTION 'run %: % % (%) is % and at % places', run, i.object, i.key, i.names, CASE WHEN i.seen THEN 'seen' ELSE 'unseen' END, k; END IF;
      IF i.seen AND (SELECT NOT x.shown OR x.ask FROM crm_timeline_items x WHERE x.object = i.object AND x.remote_id = i.key) THEN RAISE EXCEPTION 'run %: the item of % %', run, i.object, i.key; END IF;
      IF i.seen AND (SELECT x.field_hash FROM crm_external_ids x WHERE x.connection_id = c AND x.object = i.object AND x.remote_id = i.key) IS NULL THEN RAISE EXCEPTION 'run %: no hash of % %', run, i.object, i.key; END IF;
      IF i.seen THEN shown := shown + 1; ELSE hidden := hidden + 1; END IF;
    END LOOP;
  END LOOP;
  RAISE NOTICE '% runs: % seen, % unseen at their ends, % times something unseen was looked for, % s', runs, shown, hidden, flips, round(extract(epoch FROM clock_timestamp() - now()));
  IF shown < runs / 2 OR hidden < runs / 2 THEN RAISE EXCEPTION 'the runs say little'; END IF;
END $$;
ROLLBACK;
