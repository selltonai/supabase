-- Disposable database only, after 511 and tests/fixtures/crm-timeline-bootstrap.sql. Rolled back.
-- docs/CONTRACT_CRM.md 9.18 (511): pulled notes and activities, their tasks, what Sellton has no place for.
BEGIN;
SET LOCAL TIME ZONE 'UTC';
INSERT INTO organization(id) VALUES ('tl-a'), ('tl-b') ON CONFLICT DO NOTHING;
INSERT INTO "user"(id, email) VALUES ('tl-u1', 'ada@example.com'), ('tl-u2', 'bo@example.com'), ('tl-u9', 'out@example.com') ON CONFLICT DO NOTHING;
INSERT INTO user_organizations(user_id, organization_id, role) VALUES ('tl-u1', 'tl-a', 'org:admin'), ('tl-u2', 'tl-a', 'org:member');
INSERT INTO crm_providers (provider, display_name, is_crm) VALUES ('acme_crm', 'Acme CRM', true);
CREATE FUNCTION pg_temp.eq(p_what text, p_a anyelement, p_b anyelement) RETURNS void LANGUAGE plpgsql AS $$
BEGIN IF p_a IS DISTINCT FROM p_b THEN RAISE EXCEPTION '%: % is not %', p_what, p_a, p_b; END IF; END $$;
CREATE TABLE pg_temp.ids (name text PRIMARY KEY, id uuid);
SET CONSTRAINTS ALL IMMEDIATE;
-- what the engine passes: here every row names the deal d1, and it was judged under the settings as they are
CREATE FUNCTION pg_temp.tl(p_org text, p_c uuid, p_object text, p_rows jsonb)
RETURNS TABLE (key text, sellton_id uuid, task_id uuid, written integer, skip_reason text) LANGUAGE sql AS $$
  SELECT * FROM crm_sync_timeline(p_org, p_c, p_object,
    (SELECT COALESCE(jsonb_agg(CASE WHEN e ? 'names' OR e ? 'remove' THEN e ELSE e || '{"names": ["deal:d1"]}' END ORDER BY n), '[]') FROM jsonb_array_elements(p_rows) WITH ORDINALITY q(e, n)),
    (SELECT settings FROM crm_connections WHERE id = p_c))
$$;

DO $$
DECLARE
  a text := 'tl-a'; c uuid; co uuid; co2 uuid; ct uuid; pl uuid; st uuid; d uuid; d2 uuid; other uuid; r record; x jsonb; n integer; act timestamptz; big text;
BEGIN
  INSERT INTO crm_connections (organization_id, provider, status, auth_type, created_by) VALUES (a, 'acme_crm', 'active', 'oauth', 'tl-u1') RETURNING id INTO c;
  INSERT INTO companies (organization_id, name) VALUES (a, 'Birch') RETURNING id INTO co;
  INSERT INTO companies (organization_id, name) VALUES (a, 'Cedar') RETURNING id INTO co2;
  INSERT INTO companies (organization_id, name) VALUES ('tl-b', 'Other') RETURNING id INTO other;
  INSERT INTO contacts (organization_id, name) VALUES (a, 'Mia') RETURNING id INTO ct;
  INSERT INTO company_contacts (organization_id, company_id, contact_id) VALUES (a, co, ct);
  SELECT p.pipeline_id INTO pl FROM crm_sync_pipelines(a, '[{"key": "1", "name": "Sales"}]', c) p;
  SELECT s.stage_id INTO st FROM crm_sync_pipeline_stages(a, jsonb_build_array(jsonb_build_object('key', '1', 'pipeline_id', pl, 'name', 'Intro', 'position', 0, 'meaning', 'lead', 'probability', 10))) s;
  SELECT k.deal_id INTO d FROM crm_sync_deals(a, c, NULL, jsonb_build_array(jsonb_build_object('key', 'd1', 'company_id', co, 'contact_ids', jsonb_build_array(ct), 'pipeline_id', pl, 'pipeline_stage_id', st, 'name', 'Birch', 'status', 'open'))) k;
  SELECT k.deal_id INTO d2 FROM crm_sync_deals(a, c, NULL, jsonb_build_array(jsonb_build_object('key', 'd2', 'company_id', co2, 'contact_ids', '[]'::jsonb, 'pipeline_id', pl, 'pipeline_stage_id', st, 'name', 'Cedar', 'status', 'open'))) k;
  IF d IS NULL OR d2 IS NULL THEN RAISE EXCEPTION 'the deals'; END IF;
  INSERT INTO pg_temp.ids VALUES ('c', c), ('co', co), ('co2', co2), ('ct', ct), ('d', d), ('d2', d2);
  UPDATE deals SET last_activity_at = '2026-01-01' WHERE id IN (d, d2);
  INSERT INTO crm_external_ids (organization_id, connection_id, object, sellton_id, remote_id) VALUES (a, c, 'deal', d, 'd1') ON CONFLICT DO NOTHING;

  -- a note at three places, read again, changed, moved, taken away
  FOR n IN 1..2 LOOP
    SELECT * INTO r FROM pg_temp.tl(a, c, 'note', jsonb_build_array(jsonb_build_object('key', 'n1', 'deal_id', d, 'contact_id', ct, 'company_id', co,
      'title', 'Note in Acme CRM by Ana', 'content', 'They asked for a price', 'at', '2026-11-03T10:00:00Z', 'author_user_id', 'tl-u1', 'meta', jsonb_build_object('author', 'Ana'))));
    IF r.skip_reason IS NOT NULL OR r.written <> 3 OR r.sellton_id <> crm_timeline_id(c, 'note', 'n1', 'deal') THEN RAISE EXCEPTION 'written: %', to_jsonb(r); END IF;
  END LOOP;
  SELECT to_jsonb(v) INTO x FROM deal_activities v WHERE deal_id = d AND activity_type = 'note';
  IF x->>'actor' <> 'system' OR x->>'actor_user_id' <> 'tl-u1' OR x->>'contact_id' IS NOT NULL OR (x->>'bumps_last_activity')::boolean
     OR (x->>'created_at')::timestamptz <> '2026-11-03 10:00+00' OR x->'metadata'->>'content' <> 'They asked for a price' OR x->'metadata'->>'author' <> 'Ana'
     OR x->'metadata'->>'crm_connection_id' <> c::text OR x->'metadata'->>'source' <> 'crm_connect' THEN RAISE EXCEPTION 'the deal row: %', x; END IF;
  PERFORM pg_temp.eq('one each', (SELECT count(*) FROM contact_activities WHERE contact_id = ct AND activity_type = 'note' AND user_id = 'tl-u1')
                              + (SELECT count(*) FROM company_activities WHERE company_id = co AND created_by_user_id = 'system'), 2::bigint);
  IF (SELECT count(*) FROM contact_notes) > 0 THEN RAISE EXCEPTION 'contact_notes feed the writer'; END IF;
  PERFORM pg_temp.eq('the clock', (SELECT last_activity_at FROM deals WHERE id = d), '2026-01-01'::timestamptz);
  PERFORM * FROM pg_temp.tl(a, c, 'note', jsonb_build_array(jsonb_build_object('key', 'n1', 'deal_id', d2, 'title', 'T', 'content', 'changed', 'at', '2031-01-01T00:00:00Z')));
  IF (SELECT count(*) FROM deal_activities WHERE metadata->>'crm_remote_id' = 'n1') <> 1 OR (SELECT deal_id FROM deal_activities WHERE metadata->>'crm_remote_id' = 'n1') <> d2
     OR EXISTS (SELECT 1 FROM contact_activities) OR EXISTS (SELECT 1 FROM company_activities) THEN RAISE EXCEPTION 'moved'; END IF;
  IF (SELECT created_at FROM deal_activities WHERE metadata->>'crm_remote_id' = 'n1') > now() THEN RAISE EXCEPTION 'in the future'; END IF;
  SELECT * INTO r FROM pg_temp.tl(a, c, 'note', '[{"key": "n1", "remove": true}]');
  IF r.skip_reason IS NOT NULL OR EXISTS (SELECT 1 FROM deal_activities WHERE metadata->>'crm_remote_id' = 'n1') THEN RAISE EXCEPTION 'taken away: %', to_jsonb(r); END IF;

  -- the caps, another workspace's records and people, a bad row next to a good one
  big := repeat('x', 30000);
  PERFORM * FROM pg_temp.tl(a, c, 'note', jsonb_build_array(jsonb_build_object('key', 'n2', 'deal_id', d, 'title', repeat('t', 500), 'content', big)));
  IF (SELECT length(metadata->>'content') FROM deal_activities WHERE metadata->>'crm_remote_id' = 'n2') <> 20000
     OR (SELECT length(title) FROM deal_activities WHERE metadata->>'crm_remote_id' = 'n2') <> 300 THEN RAISE EXCEPTION 'caps'; END IF;
  SELECT jsonb_agg(to_jsonb(q) ORDER BY q.key) INTO x FROM pg_temp.tl(a, c, 'note', jsonb_build_array(
    jsonb_build_object('key', 'n3', 'company_id', other, 'content', 'x'), jsonb_build_object('key', 'n4', 'deal_id', 'not-a-uuid'),
    jsonb_build_object('key', 'n5', 'company_id', co, 'content', 'fine', 'author_user_id', 'tl-u9'))) q;
  IF x->0->>'skip_reason' <> 'not_stored' OR x->1->>'skip_reason' NOT LIKE 'refused:22P02%' OR x->2->>'skip_reason' IS NOT NULL THEN RAISE EXCEPTION 'rows: %', x; END IF;
  IF EXISTS (SELECT 1 FROM company_activities WHERE company_id = other) THEN RAISE EXCEPTION 'another workspace'; END IF;
  BEGIN
    PERFORM * FROM pg_temp.tl('tl-b', c, 'note', '[]');
    RAISE EXCEPTION 'another workspace''s connection';
  EXCEPTION WHEN SQLSTATE 'P0002' THEN NULL;
  END;
  BEGIN
    PERFORM * FROM pg_temp.tl(a, c, 'deal', '[]');
    RAISE EXCEPTION 'a deal';
  EXCEPTION WHEN invalid_parameter_value THEN NULL;
  END;
END $$;

-- an activity with a task (D19)
DO $$
DECLARE
  a text := 'tl-a'; c uuid := (SELECT id FROM pg_temp.ids WHERE name = 'c'); d uuid := (SELECT id FROM pg_temp.ids WHERE name = 'd');
  co uuid := (SELECT id FROM pg_temp.ids WHERE name = 'co'); ct uuid := (SELECT id FROM pg_temp.ids WHERE name = 'ct'); t jsonb; r record; k jsonb; n integer;
BEGIN
  t := jsonb_build_object('title', 'Call Mia', 'description', 'the price', 'due_at', '2026-12-09T09:00:00Z', 'assigned_to_user_id', 'tl-u1', 'contact_id', ct, 'company_id', co, 'deal_id', d);
  FOR n IN 1..2 LOOP
    SELECT * INTO r FROM pg_temp.tl(a, c, 'activity', jsonb_build_array(jsonb_build_object('key', 'a1', 'title', 'x', 'task', t)));
    IF r.task_id IS NULL OR r.sellton_id <> r.task_id OR r.skip_reason IS NOT NULL THEN RAISE EXCEPTION 'the task: %', to_jsonb(r); END IF;
  END LOOP;
  SELECT to_jsonb(v) INTO k FROM tasks v WHERE id = r.task_id;
  IF k->>'task_type' <> 'crm_task' OR k->>'status' <> 'pending' OR k->>'deal_id' IS NOT NULL OR k->>'assigned_to_user_id' <> 'tl-u1' OR k->>'contact_id' <> ct::text
     OR k->'metadata'->>'crm_deal_id' <> d::text OR k->'metadata'->>'no_draft' <> 'true' OR k->>'created_by_user_id' IS NOT NULL THEN RAISE EXCEPTION 'task: %', k; END IF;
  IF EXISTS (SELECT 1 FROM deal_activities WHERE metadata->>'crm_remote_id' = 'a1') THEN RAISE EXCEPTION 'an open one has no row'; END IF;
  INSERT INTO crm_external_ids (organization_id, connection_id, object, sellton_id, remote_id) VALUES (a, c, 'activity', r.task_id, 'a1');
  -- another owner there; then nobody here
  PERFORM * FROM pg_temp.tl(a, c, 'activity', jsonb_build_array(jsonb_build_object('key', 'a1', 'task', t || '{"assigned_to_user_id": "tl-u2", "title": "Call Mia now"}')));
  PERFORM pg_temp.eq('changed', (SELECT title || assigned_to_user_id FROM tasks WHERE id = r.task_id), 'Call Mia nowtl-u2');
  PERFORM pg_temp.eq('nothing to send', crm_task_sweep(a, c), 0);
  -- a person completes it here: one push, once
  UPDATE tasks SET status = 'completed', completed_at = now() WHERE id = r.task_id;
  PERFORM pg_temp.eq('sent', crm_task_sweep(a, c), 1);
  PERFORM pg_temp.eq('once', crm_task_sweep(a, c), 0);
  IF NOT EXISTS (SELECT 1 FROM crm_sync_outbox WHERE connection_id = c AND object = 'activity' AND sellton_id = r.task_id AND operation = 'update' AND fields = '{done}') THEN RAISE EXCEPTION 'the outbox'; END IF;
  -- read before the push: it stays completed; then done there; opened there again: no second push, not opened here
  PERFORM * FROM pg_temp.tl(a, c, 'activity', jsonb_build_array(jsonb_build_object('key', 'a1', 'task', t)));
  PERFORM * FROM pg_temp.tl(a, c, 'activity', jsonb_build_array(jsonb_build_object('key', 'a1', 'deal_id', d, 'content', 'done', 'task', t || '{"done": true}')));
  PERFORM * FROM pg_temp.tl(a, c, 'activity', jsonb_build_array(jsonb_build_object('key', 'a1', 'task', t)));
  PERFORM pg_temp.eq('completed', (SELECT status::text || (metadata->>'remote_done') FROM tasks WHERE id = r.task_id), 'completedtrue');
  PERFORM pg_temp.eq('no fight', crm_task_sweep(a, c), 0);
  -- done there first: completed here, a row on the deal, nothing to send, the deal's clock stands
  PERFORM * FROM pg_temp.tl(a, c, 'activity', jsonb_build_array(jsonb_build_object('key', 'a2', 'task', t)));
  SELECT * INTO r FROM pg_temp.tl(a, c, 'activity', jsonb_build_array(jsonb_build_object('key', 'a2', 'deal_id', d, 'title', 'Done', 'content', 'x', 'task', t || '{"done": true, "done_at": "2026-12-01T08:00:00Z"}')));
  INSERT INTO crm_external_ids (organization_id, connection_id, object, sellton_id, remote_id) VALUES (a, c, 'activity', r.task_id, 'a2');
  PERFORM pg_temp.eq('done there', (SELECT status::text FROM tasks WHERE id = r.task_id), 'completed');
  PERFORM pg_temp.eq('its time', (SELECT completed_at FROM tasks WHERE id = r.task_id), '2026-12-01 08:00+00'::timestamptz);
  PERFORM pg_temp.eq('nothing to send', crm_task_sweep(a, c), 0);
  PERFORM pg_temp.eq('the row', (SELECT count(*) FROM deal_activities WHERE metadata->>'crm_remote_id' = 'a2'), 1::bigint);
  PERFORM pg_temp.eq('the clock', (SELECT last_activity_at FROM deals WHERE id = d), '2026-01-01'::timestamptz);
  IF EXISTS (SELECT 1 FROM deal_activities WHERE activity_type IN ('task_created', 'task_completed')) THEN RAISE EXCEPTION 'the deal was told of the task'; END IF;
  -- a person a pulled note or task names does not become a person of the deal (457, 459: a reply of theirs is routed by it)
  PERFORM * FROM pg_temp.tl(a, c, 'note', jsonb_build_array(jsonb_build_object('key', 'n8', 'deal_id', (SELECT id FROM pg_temp.ids WHERE name = 'd2'), 'contact_id', ct, 'content', 'x')));
  PERFORM * FROM pg_temp.tl(a, c, 'activity', jsonb_build_array(jsonb_build_object('key', 'a8', 'task', t || jsonb_build_object('deal_id', (SELECT id FROM pg_temp.ids WHERE name = 'd2')))));
  IF crm_deal_has_contact((SELECT id FROM pg_temp.ids WHERE name = 'd2'), ct) THEN RAISE EXCEPTION 'on the deal by a pulled note'; END IF;
  -- gone there: its rows go, an open task is cancelled, a completed one stays
  PERFORM * FROM pg_temp.tl(a, c, 'activity', '[{"key": "a8", "remove": true}, {"key": "a2", "remove": true}]');
  PERFORM pg_temp.eq('gone', (SELECT string_agg(status::text, ',' ORDER BY metadata->>'crm_remote_id') FROM tasks WHERE metadata->>'crm_remote_id' IN ('a2', 'a8')), 'completed,cancelled');
  -- what the sync closed the sync opens again; what a person closed stays closed
  PERFORM * FROM pg_temp.tl(a, c, 'activity', jsonb_build_array(jsonb_build_object('key', 'a6', 'task', t)));
  PERFORM * FROM pg_temp.tl(a, c, 'activity', '[{"key": "a6", "content": "x", "task": {"done": false}}]');
  PERFORM pg_temp.eq('off', (SELECT status::text FROM tasks WHERE metadata->>'crm_remote_id' = 'a6'), 'cancelled');
  PERFORM * FROM pg_temp.tl(a, c, 'activity', jsonb_build_array(jsonb_build_object('key', 'a6', 'task', t)));
  PERFORM pg_temp.eq('on again', (SELECT status::text || (metadata ? 'closed_by_sync') FROM tasks WHERE metadata->>'crm_remote_id' = 'a6'), 'pendingfalse');
  PERFORM * FROM pg_temp.tl(a, c, 'activity', '[{"key": "a6", "remove": true}]');
  PERFORM * FROM pg_temp.tl(a, c, 'activity', jsonb_build_array(jsonb_build_object('key', 'a6', 'task', t)));
  PERFORM pg_temp.eq('there again', (SELECT status::text FROM tasks WHERE metadata->>'crm_remote_id' = 'a6'), 'pending');
  UPDATE tasks SET status = 'cancelled' WHERE metadata->>'crm_remote_id' = 'a6';
  PERFORM * FROM pg_temp.tl(a, c, 'activity', jsonb_build_array(jsonb_build_object('key', 'a6', 'task', t)));
  PERFORM pg_temp.eq('a person''s', (SELECT status::text FROM tasks WHERE metadata->>'crm_remote_id' = 'a6'), 'cancelled');
  -- done here, but gone there: nothing is sent to what is not there
  PERFORM * FROM pg_temp.tl(a, c, 'activity', jsonb_build_array(jsonb_build_object('key', 'a7', 'task', t)));
  INSERT INTO crm_external_ids (organization_id, connection_id, object, sellton_id, remote_id, remote_deleted_at)
  VALUES (a, c, 'activity', crm_timeline_id(c, 'activity', 'a7', 'task'), 'a7', now());
  UPDATE tasks SET status = 'completed' WHERE id = crm_timeline_id(c, 'activity', 'a7', 'task');
  PERFORM pg_temp.eq('gone there', crm_task_sweep(a, c), 0);
  -- nobody here keeps it: no task, the row says so
  SELECT * INTO r FROM pg_temp.tl(a, c, 'activity', jsonb_build_array(jsonb_build_object('key', 'a9', 'deal_id', d, 'title', 'Open', 'content', 'x', 'task', t || '{"assigned_to_user_id": "tl-u9"}')));
  IF r.task_id IS NOT NULL OR r.written <> 1 THEN RAISE EXCEPTION 'a task of nobody: %', to_jsonb(r); END IF;
  -- a deal that is deleted takes its rows along
  DELETE FROM deals WHERE id = (SELECT id FROM pg_temp.ids WHERE name = 'd2');
  IF EXISTS (SELECT 1 FROM deal_activities WHERE metadata->>'crm_remote_id' = 'n8') THEN RAISE EXCEPTION 'the rows of a deleted deal'; END IF;
END $$;

-- what Sellton has no place for
DO $$
DECLARE
  a text := 'tl-a'; c uuid := (SELECT id FROM pg_temp.ids WHERE name = 'c'); co uuid := (SELECT id FROM pg_temp.ids WHERE name = 'co'); co2 uuid := (SELECT id FROM pg_temp.ids WHERE name = 'co2');
  u timestamptz; n integer; run uuid; x crm_external_ids; big text := repeat('y', 8300); rec bigint;
BEGIN
  INSERT INTO crm_external_ids (organization_id, connection_id, object, sellton_id, remote_id, updated_at) VALUES
    (a, c, 'company', co, 'r1', '2026-01-01'), (a, c, 'company', co2, 'r2', '2026-01-01'), (a, c, 'company', gen_random_uuid(), 'r3', '2026-01-01');
  PERFORM pg_temp.eq('kept', crm_note_records(a, c, 'company', '[{"remote_id": "r1", "fields": {"k1": "red", "k2": {"value": 5}}}, {"remote_id": "r2"}, {"remote_id": "nope", "fields": {"a": 1}}]'), 1);
  SELECT * INTO x FROM crm_external_ids WHERE connection_id = c AND remote_id = 'r1';
  IF x.remote_fields <> '{"k1": "red", "k2": {"value": 5}}' OR x.updated_at <> '2026-01-01' THEN RAISE EXCEPTION 'kept: %', to_jsonb(x); END IF;
  PERFORM pg_temp.eq('the same', crm_note_records(a, c, 'company', '[{"remote_id": "r1", "fields": {"k2": {"value": 5}, "k1": "red"}}]'), 0);
  PERFORM pg_temp.eq('not told: stays', crm_note_records(a, c, 'company', '[{"remote_id": "r1"}]'), 0);
  PERFORM crm_note_records(a, c, 'company', jsonb_build_array(jsonb_build_object('remote_id', 'r1', 'fields', jsonb_build_object('k', big))));
  PERFORM pg_temp.eq('too large: none', (SELECT remote_fields FROM crm_external_ids WHERE connection_id = c AND remote_id = 'r1'), NULL::jsonb);
  BEGIN
    UPDATE crm_external_ids SET remote_fields = jsonb_build_object('k', big) WHERE connection_id = c AND remote_id = 'r1';
    RAISE EXCEPTION 'more than 8 KB';
  EXCEPTION WHEN check_violation THEN NULL;
  END;
  -- private there now: nothing is kept, until it may be seen again
  PERFORM crm_note_records(a, c, 'company', '[{"remote_id": "r1", "fields": {"k1": "red"}}, {"remote_id": "r2", "fields": {"k": 1}}, {"remote_id": "r3", "fields": {"k": 1}}]');
  PERFORM pg_temp.eq('left out', crm_leave_out_links(a, c, 'company', ARRAY['r1', 'nope']), 1);
  PERFORM pg_temp.eq('once', crm_leave_out_links(a, c, 'company', ARRAY['r1']), 0);
  SELECT * INTO x FROM crm_external_ids WHERE connection_id = c AND remote_id = 'r1';
  IF x.remote_fields IS NOT NULL OR x.private_remote_at IS NULL THEN RAISE EXCEPTION 'private: %', to_jsonb(x); END IF;
  PERFORM crm_note_records(a, c, 'company', '[{"remote_id": "r1"}]');
  PERFORM pg_temp.eq('seen again', (SELECT private_remote_at FROM crm_external_ids WHERE connection_id = c AND remote_id = 'r1'), NULL::timestamptz);
  -- gone with the record: deleted here, deleted there, another record's; and it cannot be written back
  PERFORM crm_note_records(a, c, 'company', '[{"remote_id": "r1", "fields": {"k1": "red"}}]');
  DELETE FROM companies WHERE id = co2;
  UPDATE crm_external_ids SET remote_deleted_at = now() WHERE connection_id = c AND remote_id = 'r3';
  UPDATE crm_external_ids SET sellton_id = gen_random_uuid() WHERE connection_id = c AND remote_id = 'r1';
  PERFORM crm_note_records(a, c, 'company', '[{"remote_id": "r2", "fields": {"k": 1}}, {"remote_id": "r3", "fields": {"k": 1}}]');
  IF EXISTS (SELECT 1 FROM crm_external_ids WHERE connection_id = c AND remote_fields IS NOT NULL) THEN RAISE EXCEPTION 'kept after the record went'; END IF;
  IF (SELECT tombstoned_at FROM crm_external_ids WHERE connection_id = c AND remote_id = 'r2') IS NULL THEN RAISE EXCEPTION 'no tombstone'; END IF;
  -- the staged copy
  INSERT INTO crm_sync_runs (organization_id, connection_id, mode, objects) VALUES (a, c, 'poll', '{company}') RETURNING id INTO run;
  PERFORM crm_stage_page(a, c, run, 'company', '[{"remote_id": "r1", "raw_hash": "h", "payload": {"name": "Birch", "other_fields": {"k1": "red"}}}]', NULL, NULL, true);
  SELECT id INTO rec FROM crm_sync_records WHERE run_id = run;
  IF NOT (SELECT payload ? 'other_fields' FROM crm_sync_records WHERE id = rec) THEN RAISE EXCEPTION 'cut too early'; END IF;
  UPDATE crm_sync_records SET outcome = 'skipped', skip_reason = 'run_ended', resolved_at = now() WHERE id = rec;
  PERFORM pg_temp.eq('cut', (SELECT payload FROM crm_sync_records WHERE id = rec), '{"name": "Birch"}'::jsonb);
  -- no word of a note or an activity stays in the staging, whatever became of it
  PERFORM crm_stage_page(a, c, run, o2, jsonb_build_array(jsonb_build_object('remote_id', 'w1', 'raw_hash', 'h', 'payload',
    jsonb_build_object('deal_remote_id', 'd9', 'body_text', 'private words', 'subject', 'private words', 'url', 'private words', 'body_html', 'private words', 'extra', jsonb_build_object('x', 'private words')))), NULL, NULL, true)
    FROM unnest(ARRAY['note', 'activity']) o2;
  UPDATE crm_sync_records SET outcome = 'skipped', skip_reason = 'not_stored', resolved_at = now() WHERE run_id = run AND remote_id = 'w1';
  IF EXISTS (SELECT 1 FROM crm_sync_records WHERE run_id = run AND payload::text LIKE '%private words%')
     OR (SELECT count(*) FROM crm_sync_records WHERE run_id = run AND payload->>'deal_remote_id' = 'd9') <> 2 THEN RAISE EXCEPTION 'words in the staging'; END IF;
  -- a connection that was ended: nothing is taken; 30 days later nothing is kept
  PERFORM crm_note_records(a, c, 'company', '[{"remote_id": "r1", "fields": {"k1": "red"}}]');
  UPDATE crm_connections SET status = 'disconnected', disconnected_at = now() - interval '28 days' WHERE id = c;
  PERFORM pg_temp.eq('ended', crm_note_records(a, c, 'company', '[{"remote_id": "r1", "fields": {"k1": "blue"}}]'), 0);
  PERFORM pg_temp.eq('not yet', purge_crm_remote_fields(), 0);
  PERFORM pg_temp.eq('then', purge_crm_remote_fields(now() + interval '25 hours'), 1);
  BEGIN
    PERFORM * FROM pg_temp.tl(a, c, 'note', '[]');
    RAISE EXCEPTION 'of an ended connection';
  EXCEPTION WHEN SQLSTATE 'P0002' THEN NULL;
  END;
END $$;

-- the admin's settings: pulled tasks too, off until somebody says so; all others as they were (508)
DO $$
DECLARE
  c uuid;
BEGIN
  PERFORM pg_temp.eq('the keys', crm_connection_admin_keys(), ARRAY['mostly_private_ok', 'pull_activity_tasks', 'pull_filter_remote_id',
    'pull_pipeline_remote_ids', 'pull_private_records', 'push_pipeline_id', 'watch_signals']);
  SELECT id INTO c FROM crm_connect('tl-b', 'acme_crm', '9', 'api_token', '{}', 'tl-u1');
  IF (SELECT settings ? 'pull_activity_tasks' FROM crm_connections WHERE id = c) THEN RAISE EXCEPTION 'on by itself'; END IF;
  PERFORM pg_temp.eq('on', crm_set_connection_settings('tl-b', c, '{"pull_activity_tasks": true}')->>'pull_activity_tasks', 'true');
  PERFORM pg_temp.eq('off', crm_set_connection_settings('tl-b', c, '{"pull_activity_tasks": null}') ? 'pull_activity_tasks', false);
  IF has_function_privilege('authenticated', 'crm_connection_admin_keys()', 'EXECUTE') THEN RAISE EXCEPTION 'grants'; END IF;
END $$;

-- the engine names the columns of a link it reads (Modal store.LINK_COLUMNS): all but the kept fields. A column that is new here is
-- new there.
DO $$
BEGIN
  PERFORM pg_temp.eq('the columns of a link', (SELECT string_agg(column_name::text, ',' ORDER BY column_name::text) FROM information_schema.columns
    WHERE table_schema = 'public' AND table_name = 'crm_external_ids' AND column_name <> 'remote_fields'),
    'archived_remote_at,connection_id,created_at,created_run_id,field_hash,id,last_pulled_at,last_pushed_at,merged_into_remote_id,object,opt_out_pushed_at,organization_id,owner_frozen_at,pending_associations,private_remote_at,remote_deleted_at,remote_id,remote_owner_id,remote_read_at,sellton_id,tombstoned_at,updated_at');
END $$;

-- service role only
DO $$
DECLARE
  f record;
BEGIN
  FOR f IN SELECT p.oid::regprocedure AS sig, p.proname FROM pg_proc p JOIN pg_namespace s ON s.oid = p.pronamespace AND s.nspname = 'public'
            WHERE p.proname IN ('crm_poll_slot', 'crm_reconcile_slot', 'crm_schedule_due', 'crm_reconcile_page', 'crm_reconcile_end', 'crm_timeline_id', 'crm_timeline_lock', 'crm_timeline_choice', 'crm_timeline_take_off', 'crm_timeline_asked', 'crm_timeline_answered', 'crm_timeline_catch_up', 'crm_timeline_run_due', 'crm_timeline_stamp_choice', 'crm_task_words', 'crm_timeline_follow_link', 'crm_timeline_follow_connection',
                                'crm_sync_timeline', 'crm_task_sweep', 'crm_note_records', 'crm_leave_out_links', 'purge_crm_remote_fields') LOOP
    IF has_function_privilege('anon', f.sig, 'EXECUTE') OR has_function_privilege('authenticated', f.sig, 'EXECUTE')
       OR NOT has_function_privilege('service_role', f.sig, 'EXECUTE') THEN RAISE EXCEPTION 'grants of %', f.sig; END IF;
    IF pg_get_functiondef(f.sig) ~* 'pipedrive|hubspot' THEN RAISE EXCEPTION 'a vendor in %', f.sig; END IF;
  END LOOP;
  IF has_table_privilege('authenticated', 'crm_sync_schedule', 'SELECT') OR has_table_privilege('anon', 'crm_reconcile_seen', 'SELECT')
     OR has_table_privilege('authenticated', 'crm_timeline_items', 'SELECT') OR has_table_privilege('anon', 'crm_timeline_names', 'SELECT') OR has_table_privilege('authenticated', 'crm_timeline_due', 'SELECT') THEN RAISE EXCEPTION 'tables'; END IF;
END $$;
ROLLBACK;
