-- Disposable database only, after 511 and tests/fixtures/crm-timeline-bootstrap.sql. Rolled back. A connection with 50,000 notes
-- and 10,000 tasks: all of it is taken off in one step; a list of a million links is compared and marked in parts.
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
  c uuid; b timestamptz; ms numeric; n integer; a jsonb; run uuid; worst numeric := 0; calls integer := 0; big uuid;
BEGIN
  PERFORM pg_temp.make();
  c := pg_temp.id('c');
  INSERT INTO deal_activities (id, deal_id, organization_id, activity_type, actor, title, metadata)
  SELECT crm_timeline_id(c, 'note', 'n' || i, 'deal'), pg_temp.of('deal', 1), 'tp-a', 'note', 'system', 'T', '{"content": "words"}' FROM generate_series(1, 50000) i;
  INSERT INTO contact_activities (id, contact_id, organization_id, activity_type, title, description)
  SELECT crm_timeline_id(c, 'note', 'n' || i, 'person'), pg_temp.of('person', 1), 'tp-a', 'note', 'T', 'words' FROM generate_series(1, 50000) i;
  INSERT INTO tasks (id, organization_id, title, status, task_type, assigned_to_user_id, metadata)
  SELECT crm_timeline_id(c, 'activity', 'a' || i, 'task'), 'tp-a', 'words', 'pending', 'crm_task', 'tp-u1', '{}' FROM generate_series(1, 10000) i;
  INSERT INTO crm_external_ids (organization_id, connection_id, object, sellton_id, remote_id, last_pulled_at, field_hash)
  SELECT 'tp-a', c, 'note', gen_random_uuid(), 'n' || i, now(), 'h' FROM generate_series(1, 50000) i;
  INSERT INTO crm_timeline_items (connection_id, object, remote_id, organization_id, shown) SELECT c, 'note', 'n' || i, 'tp-a', true FROM generate_series(1, 50000) i;
  INSERT INTO crm_timeline_items (connection_id, object, remote_id, organization_id, shown, synced) SELECT c, 'activity', 'a' || i, 'tp-a', true, crm_task_words('words', NULL, NULL) FROM generate_series(1, 10000) i;
  INSERT INTO crm_timeline_names SELECT c, 'note', 'n' || i, 'deal:1' FROM generate_series(1, 50000) i;
  INSERT INTO crm_timeline_names SELECT c, 'activity', 'a' || i, 'deal:1' FROM generate_series(1, 10000) i;
  ANALYZE crm_timeline_items; ANALYZE crm_timeline_names; ANALYZE deal_activities; ANALYZE contact_activities; ANALYZE tasks; ANALYZE crm_external_ids;
  b := clock_timestamp();
  UPDATE crm_connections SET status = 'disconnected' WHERE id = c;
  ms := extract(epoch FROM clock_timestamp() - b) * 1000;
  RAISE NOTICE '60000 items are off in % ms', round(ms);
  IF ms > 7000 THEN RAISE EXCEPTION 'too slow: % ms', ms; END IF;
  IF EXISTS (SELECT 1 FROM deal_activities WHERE metadata::text LIKE '%words%') OR EXISTS (SELECT 1 FROM contact_activities WHERE description = 'words')
     OR EXISTS (SELECT 1 FROM tasks WHERE title = 'words' OR status = 'pending') THEN RAISE EXCEPTION 'left'; END IF;
  b := clock_timestamp();
  UPDATE crm_connections SET status = 'active' WHERE id = c;
  RAISE NOTICE 'open again: % ms', round(extract(epoch FROM clock_timestamp() - b) * 1000);

  -- the id list of a million people, 15,000 of them gone, each with a note
  INSERT INTO organization(id) VALUES ('tp-b');
  INSERT INTO crm_connections (organization_id, provider, status, auth_type) VALUES ('tp-b', 'acme_crm', 'active', 'oauth') RETURNING id INTO big;
  INSERT INTO crm_external_ids (organization_id, connection_id, object, sellton_id, remote_id, created_at)
  SELECT 'tp-b', big, 'pipeline', gen_random_uuid(), 'p' || i, now() - interval '1 day' FROM generate_series(1, 1000000) i;
  INSERT INTO crm_timeline_items (connection_id, object, remote_id, organization_id, shown) SELECT big, 'note', 'n' || i, 'tp-b', true FROM generate_series(985001, 1000000) i;
  INSERT INTO crm_timeline_names SELECT big, 'note', 'n' || i, 'person:p' || i FROM generate_series(985001, 1000000) i;
  ALTER TABLE crm_external_ids DISABLE TRIGGER USER;   -- a million rows of a fixture
  UPDATE crm_external_ids SET object = 'person' WHERE connection_id = big;
  ALTER TABLE crm_external_ids ENABLE TRIGGER USER;
  INSERT INTO crm_sync_runs (organization_id, connection_id, mode, objects, started_at) VALUES ('tp-b', big, 'reconcile', '{person}', now() - interval '1 hour') RETURNING id INTO run;
  INSERT INTO crm_reconcile_seen (run_id, object, remote_id) SELECT run, 'person', 'p' || i FROM generate_series(1, 985000) i;
  ANALYZE crm_external_ids; ANALYZE crm_reconcile_seen; ANALYZE crm_timeline_items; ANALYZE crm_timeline_names;
  b := clock_timestamp();
  a := crm_reconcile_end('tp-b', big, run, 'person', 0.02, 1, 1);
  RAISE NOTICE 'the comparison: % ms', round(extract(epoch FROM clock_timestamp() - b) * 1000);
  LOOP
    b := clock_timestamp();
    a := crm_reconcile_end('tp-b', big, run, 'person', 0.02, 1);
    ms := extract(epoch FROM clock_timestamp() - b) * 1000; worst := GREATEST(worst, ms); calls := calls + 1;
    EXIT WHEN NOT COALESCE((a->>'more')::boolean, false) OR calls > 20;
  END LOOP;
  RAISE NOTICE '1000000 links, 15000 gone: % calls, worst % ms', calls, round(worst);
  SELECT count(*) INTO n FROM crm_external_ids WHERE connection_id = big AND remote_deleted_at IS NOT NULL;
  IF n <> 15000 OR (SELECT count(*) FROM crm_sync_issues WHERE connection_id = big) <> 15000 OR EXISTS (SELECT 1 FROM crm_timeline_items WHERE connection_id = big AND shown) THEN RAISE EXCEPTION 'marked: %', n; END IF;
  IF worst > 7000 THEN RAISE EXCEPTION 'a call takes % ms', worst; END IF;
END $$;
ROLLBACK;
