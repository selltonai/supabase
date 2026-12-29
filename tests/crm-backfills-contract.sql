\set ON_ERROR_STOP on

-- 562 (PLAN_CRM_TWO_WAY_SIGNALS_AND_SYNC_2026_12_16.md section 19, lane A2): backfill previews and jobs (D88 to D94), the
-- manual push now (D97), names taken from the CRM (switch 13) and one signal written as a note now (switch 3). No vendor is
-- assumed: two made-up providers. Run with tests/run-crm-backfills-contract.sh. Everything rolls back.
BEGIN;
SET LOCAL TIME ZONE 'UTC';
-- what these fixtures may lack (stage has them)
CREATE TABLE IF NOT EXISTS company_signal_workspace (
  organization_id text NOT NULL, brain_signal_id bigint NOT NULL, company_id uuid,
  grade text NOT NULL DEFAULT 'not_graded', created_at timestamptz NOT NULL DEFAULT now(),
  PRIMARY KEY (organization_id, brain_signal_id));

INSERT INTO organization (id, name) VALUES ('bf-a', 'A'), ('bf-b', 'B');
INSERT INTO "user" (id, email) VALUES ('bf-u1', 'ada@example.com'), ('bf-u2', 'ben@example.com');
INSERT INTO user_organizations (user_id, organization_id, role) VALUES ('bf-u1', 'bf-a', 'org:admin'), ('bf-u2', 'bf-b', 'org:admin');
INSERT INTO crm_providers (provider, display_name, is_crm) VALUES ('acme_crm', 'Acme CRM', true), ('other_crm', 'Other CRM', true)
ON CONFLICT (provider) DO NOTHING;

CREATE FUNCTION pg_temp.co(p_name text, p_org text DEFAULT 'bf-a') RETURNS uuid LANGUAGE sql AS $$
  INSERT INTO companies (organization_id, name) VALUES (p_org, p_name) RETURNING id $$;
CREATE FUNCTION pg_temp.person(p_name text, p_org text DEFAULT 'bf-a') RETURNS uuid LANGUAGE sql AS $$
  INSERT INTO contacts (organization_id, name, email) VALUES (p_org, p_name, lower(replace(p_name, ' ', '.')) || '@example.com')
  RETURNING id $$;
CREATE FUNCTION pg_temp.link(p_object text, p_id uuid, p_connection uuid, p_org text DEFAULT 'bf-a') RETURNS void LANGUAGE sql AS $$
  INSERT INTO crm_external_ids (organization_id, connection_id, object, sellton_id, remote_id)
  VALUES (p_org, p_connection, p_object, p_id, p_object || ':' || p_id::text) $$;
CREATE FUNCTION pg_temp.task(p_deal uuid, p_type text, p_status text DEFAULT 'pending', p_meta jsonb DEFAULT '{}')
RETURNS uuid LANGUAGE sql AS $$
  INSERT INTO tasks (organization_id, deal_id, title, task_type, status, metadata)
  VALUES ('bf-a', p_deal, 'T', p_type::task_type, p_status::task_status, p_meta) RETURNING id $$;
CREATE FUNCTION pg_temp.waiting(p_connection uuid, p_switch text) RETURNS text LANGUAGE sql AS $$
  SELECT count(*)::text FROM crm_sync_outbox o
   WHERE o.connection_id = p_connection AND o.status = 'waiting' AND o.fields @> ARRAY['backfill:' || p_switch] $$;
CREATE FUNCTION pg_temp.expect(p_what text, p_got text, p_want text) RETURNS void LANGUAGE plpgsql AS $$
BEGIN IF p_got IS DISTINCT FROM p_want THEN RAISE EXCEPTION '%: got %, want %', p_what, p_got, p_want; END IF; END $$;
CREATE FUNCTION pg_temp.refused(p_what text, p_sql text, p_detail text) RETURNS void LANGUAGE plpgsql AS $$
DECLARE d text;
BEGIN
  BEGIN EXECUTE p_sql; EXCEPTION WHEN OTHERS THEN GET STACKED DIAGNOSTICS d = PG_EXCEPTION_DETAIL; END;
  IF d IS DISTINCT FROM p_detail THEN RAISE EXCEPTION '%: got %, want %', p_what, d, p_detail; END IF;
END $$;

DO $$
DECLARE
  c crm_connections; cb crm_connections; d1 uuid; d2 uuid; open_call uuid; done_call uuid; look uuid; pushed uuid;
  draft uuid; other_deal uuid; acme uuid; beta uuid; gamma uuid; ann uuid; bo uuid; gone uuid; s jsonb; n int;
  pipe uuid; early uuid; late uuid; synced uuid; before uuid; taken uuid;
BEGIN
  c := crm_connect('bf-a', 'acme_crm', '1', 'api_token', '{}', 'bf-u1');
  cb := crm_connect('bf-b', 'other_crm', '2', 'api_token', '{}', 'bf-u2');
  UPDATE crm_connections SET status = 'active', paused = false WHERE id IN (c.id, cb.id);

  -- 1. switch 5: the open tasks of linked deals, never pushed --------------------------------------------------------
  d1 := gen_random_uuid(); d2 := gen_random_uuid(); other_deal := gen_random_uuid();
  PERFORM pg_temp.link('deal', d1, c.id); PERFORM pg_temp.link('deal', d2, c.id);
  open_call := pg_temp.task(d1, 'call');
  draft := pg_temp.task(d2, 'nurture_reminder', 'pending', '{"reason": "quiet_deal"}');
  done_call := pg_temp.task(d1, 'call', 'completed');                                       -- finished
  look := pg_temp.task(d1, 'nurture_reminder', 'pending', '{"reason": "cold_decide"}');    -- a look-at-this task
  PERFORM pg_temp.task(other_deal, 'manual_outreach');                                      -- deal not linked
  PERFORM pg_temp.task(d1, 'review_draft');                                                 -- not a pushed kind
  pushed := pg_temp.task(d2, 'add_contact');
  PERFORM pg_temp.link('activity', pushed, c.id);                                           -- pushed already
  s := crm_backfill_preview('bf-a', c.id, 'push_tasks');
  PERFORM pg_temp.expect('tasks count', s->>'count', '2');
  PERFORM pg_temp.expect('tasks objects', s->'objects'->>'activity', '2');
  PERFORM pg_temp.expect('no budget known', s->>'day_budget', NULL);
  INSERT INTO crm_api_budget (organization_id, connection_id, day, remote_day_budget) VALUES ('bf-a', c.id, current_date, 150000);
  PERFORM pg_temp.expect('budget known', crm_backfill_preview('bf-a', c.id, 'push_tasks')->>'day_budget', '150000');
  PERFORM pg_temp.refused('a switch with no backfill', $q$SELECT crm_backfill_preview('bf-a', '$q$ || c.id || $q$', 'push_signals')$q$, 'no_backfill');
  PERFORM pg_temp.refused('another workspace', $q$SELECT crm_backfill_preview('bf-b', '$q$ || c.id || $q$', 'push_tasks')$q$, 'connection_not_found');

  -- off: refused (D95 off stops only)
  PERFORM crm_set_connection_switch('bf-a', c.id, 'push_tasks', false, 'bf-u1');
  PERFORM pg_temp.refused('switched off', $q$SELECT crm_backfill_start('bf-a', '$q$ || c.id || $q$', 'push_tasks', 'backfill', 'bf-u1')$q$, 'switched_off');
  PERFORM crm_set_connection_switch('bf-a', c.id, 'push_tasks', true, 'bf-u1');
  s := crm_backfill_start('bf-a', c.id, 'push_tasks', 'backfill', 'bf-u1');
  PERFORM pg_temp.expect('running', s->>'status', 'running');
  PERFORM pg_temp.expect('total', s->>'total', '2');
  PERFORM pg_temp.expect('queued at once', s->>'queued', '2');
  PERFORM pg_temp.expect('marked rows', pg_temp.waiting(c.id, 'push_tasks'), '2');
  SELECT count(*) INTO n FROM crm_sync_outbox WHERE connection_id = c.id AND object = 'activity' AND operation = 'create'
     AND sellton_id IN (open_call, draft);
  PERFORM pg_temp.expect('the two tasks', n::text, '2');
  PERFORM pg_temp.expect('one job a switch', crm_backfill_start('bf-a', c.id, 'push_tasks', 'manual', 'bf-u1')->>'id', s->>'id');
  PERFORM pg_temp.expect('queue twice adds nothing', crm_backfill_queue('bf-a')::text, '0');
  SELECT count(*) INTO n FROM crm_sync_audit WHERE connection_id = c.id AND field = 'backfill:push_tasks' AND actor_user_id = 'bf-u1';
  PERFORM pg_temp.expect('audit of the start', n::text, '1');
  s := crm_backfill_status('bf-a', c.id);
  PERFORM pg_temp.expect('status waiting', s->0->>'waiting', '2');
  PERFORM pg_temp.expect('status sent', s->0->>'sent', '0');

  -- stop: the rows that wait only for it end as done, nothing is deleted
  s := crm_backfill_stop('bf-a', c.id, 'push_tasks', 'bf-u1');
  PERFORM pg_temp.expect('stopped', s->>'status', 'stopped');
  PERFORM pg_temp.expect('nothing waits', pg_temp.waiting(c.id, 'push_tasks'), '0');
  SELECT count(*) INTO n FROM crm_sync_outbox WHERE connection_id = c.id AND error_code = 'backfill_stopped' AND status = 'done';
  PERFORM pg_temp.expect('ended as stopped', n::text, '2');
  PERFORM pg_temp.expect('stop with none running', crm_backfill_stop('bf-a', c.id, 'push_tasks', 'bf-u1')::text, NULL);

  -- 2. switch 8: every linked company and person once, at most 500 waiting, done when nothing is left --------------
  acme := pg_temp.co('Acme'); beta := pg_temp.co('Beta'); ann := pg_temp.person('Ann Lee'); bo := pg_temp.person('Bo');
  gone := pg_temp.person('Gone');
  PERFORM pg_temp.link('company', acme, c.id); PERFORM pg_temp.link('company', beta, c.id);
  PERFORM pg_temp.link('person', ann, c.id); PERFORM pg_temp.link('person', bo, c.id); PERFORM pg_temp.link('person', gone, c.id);
  UPDATE crm_external_ids SET tombstoned_at = now() WHERE sellton_id = gone;
  PERFORM pg_temp.expect('fill count', crm_backfill_preview('bf-a', c.id, 'push_fill_blanks')->>'count', '4');
  INSERT INTO crm_sync_outbox (organization_id, connection_id, object, sellton_id, operation, fields)
  SELECT 'bf-a', c.id, 'company', gen_random_uuid(), 'update', ARRAY['backfill:push_tasks'] FROM generate_series(1, 497);
  s := crm_backfill_start('bf-a', c.id, 'push_fill_blanks', 'manual', 'bf-u1');
  PERFORM pg_temp.expect('room for three', s->>'queued', '3');
  PERFORM pg_temp.expect('full', crm_backfill_queue('bf-a')::text, '0');
  DELETE FROM crm_sync_outbox WHERE connection_id = c.id AND fields = ARRAY['backfill:push_tasks'] AND status = 'waiting';
  PERFORM pg_temp.expect('the last one', crm_backfill_queue('bf-a')::text, '1');
  PERFORM pg_temp.expect('fill rows have no fields but the mark', (SELECT string_agg(DISTINCT array_to_string(fields, ','), ';')
     FROM crm_sync_outbox WHERE connection_id = c.id AND status = 'waiting'), 'backfill:push_fill_blanks');
  PERFORM pg_temp.expect('still running', crm_backfill_status('bf-a', c.id)->0->>'status', 'running');
  UPDATE crm_sync_outbox SET status = 'done', finished_at = now() WHERE connection_id = c.id AND status = 'waiting';
  PERFORM crm_backfill_queue('bf-a');
  s := crm_backfill_status('bf-a', c.id);
  PERFORM pg_temp.expect('done', s->0->>'status', 'done');
  PERFORM pg_temp.expect('all sent', s->0->>'sent', '4');

  -- 3. switch 10 (D96): the earlier deals of the push pipeline ------------------------------------------------------
  pipe := ensure_crm_default_pipeline('bf-a');
  PERFORM pg_temp.expect('no pipeline, nothing', crm_backfill_preview('bf-a', c.id, 'push_pipeline')->>'count', '0');
  PERFORM pg_temp.refused('no push pipeline', $q$SELECT crm_backfill_start('bf-a', '$q$ || c.id || $q$', 'push_pipeline', 'backfill', 'bf-u1')$q$, 'no_push_pipeline');
  INSERT INTO deals (organization_id, company_id, name, pipeline_id, created_at)
  VALUES ('bf-a', acme, 'Before the connection', pipe, now() - interval '10 days') RETURNING id INTO before;
  UPDATE crm_connections SET created_at = now() - interval '5 days', settings = settings || jsonb_build_object('push_pipeline_id', pipe)
   WHERE id = c.id;
  INSERT INTO deals (organization_id, company_id, name, pipeline_id, created_at)
  VALUES ('bf-a', pg_temp.co('Early Co'), 'Early', pipe, now() - interval '2 days') RETURNING id INTO early;
  INSERT INTO deals (organization_id, company_id, name, pipeline_id, created_at, source_kind)
  VALUES ('bf-a', beta, 'From the CRM', pipe, now() - interval '2 days', 'crm_sync') RETURNING id INTO synced;
  PERFORM pg_temp.expect('no from stamp: the sweep sends them, nothing to add',
                         crm_backfill_preview('bf-a', c.id, 'push_pipeline')->>'count', '0');
  PERFORM crm_set_connection_switch('bf-a', c.id, 'push_pipeline', true, 'bf-u1');
  INSERT INTO deals (organization_id, company_id, name, pipeline_id, created_at)
  VALUES ('bf-a', pg_temp.co('Late Co'), 'Late', pipe, now() + interval '1 second') RETURNING id INTO late;
  s := crm_backfill_preview('bf-a', c.id, 'push_pipeline');
  PERFORM pg_temp.expect('one earlier deal', s->>'count', '1');
  s := crm_backfill_start('bf-a', c.id, 'push_pipeline', 'backfill', 'bf-u1');
  SELECT count(*) INTO n FROM crm_sync_outbox WHERE connection_id = c.id AND object = 'deal' AND sellton_id = early
     AND operation = 'create' AND fields = ARRAY['backfill:push_pipeline'];
  PERFORM pg_temp.expect('the early deal goes', n::text, '1');
  -- the switch's pipeline taken away: the queue stops the job
  UPDATE crm_connections SET settings = settings - 'push_pipeline_id' WHERE id = c.id;
  PERFORM crm_backfill_queue('bf-a');
  PERFORM pg_temp.expect('stopped by the switch', (SELECT stop_reason FROM crm_backfills WHERE id = (s->>'id')::uuid), 'switched_off');

  -- 4. a disconnect ends a running job ------------------------------------------------------------------------------
  PERFORM pg_temp.task(d1, 'call');
  s := crm_backfill_start('bf-a', c.id, 'push_tasks', 'manual', 'bf-u1');
  PERFORM pg_temp.expect('a new job', s->>'status', 'running');
  UPDATE crm_connections SET paused = true WHERE id = c.id;
  PERFORM crm_backfill_queue('bf-a');
  PERFORM pg_temp.expect('a pause waits', (SELECT status FROM crm_backfills WHERE id = (s->>'id')::uuid), 'running');
  UPDATE crm_connections SET status = 'disconnected' WHERE id = c.id;
  PERFORM crm_backfill_queue('bf-a');
  PERFORM pg_temp.expect('ended', (SELECT status FROM crm_backfills WHERE id = (s->>'id')::uuid), 'ended');
  UPDATE crm_connections SET status = 'active', paused = false WHERE id = c.id;

  -- 5. switch 13: names taken from the open rename_not_applied issues ---------------------------------------------
  gamma := pg_temp.co('Gamma Old');
  PERFORM pg_temp.link('company', gamma, c.id);
  INSERT INTO crm_sync_issues (organization_id, connection_id, object, remote_id, kind, reason, sellton_id) VALUES
    ('bf-a', c.id, 'company', 'r1', 'rename_not_applied', 'the source calls it Gamma New', gamma),
    ('bf-a', c.id, 'company', 'r2', 'rename_not_applied', 'the source calls it Acme', beta),          -- taken by Acme
    ('bf-a', c.id, 'person', 'r3', 'rename_not_applied', 'the source calls them Ann Marie Lee', ann),
    ('bf-a', c.id, 'person', 'r4', 'rename_not_applied', 'the source calls them Bobby', bo),
    ('bf-a', c.id, 'company', 'r5', 'name_collision', 'something else', acme);
  INSERT INTO crm_field_maps (organization_id, connection_id, object, map_kind, remote_key, sellton_key, direction, wins)
  VALUES ('bf-a', c.id, 'person', 'field', 'name', 'name', 'pull', 'sellton');                         -- people keep their names
  s := crm_take_names_preview('bf-a', c.id);
  PERFORM pg_temp.expect('names count', s::text, '{"count": 2, "people": 0, "companies": 2}');
  DELETE FROM crm_field_maps WHERE connection_id = c.id;
  PERFORM pg_temp.expect('with people', crm_take_names_preview('bf-a', c.id)->>'count', '4');
  s := crm_take_names('bf-a', c.id, 'bf-u1');
  PERFORM pg_temp.expect('taken', s->>'taken', '3');
  PERFORM pg_temp.expect('kept (collision)', s->>'kept', '1');
  PERFORM pg_temp.expect('company renamed', (SELECT name FROM companies WHERE id = gamma), 'Gamma New');
  PERFORM pg_temp.expect('collision kept', (SELECT name FROM companies WHERE id = beta), 'Beta');
  PERFORM pg_temp.expect('person renamed', (SELECT name || '|' || firstname || '|' || lastname FROM contacts WHERE id = ann),
                         'Ann Marie Lee|Ann|Marie Lee');
  PERFORM pg_temp.expect('one word', (SELECT name || '|' || firstname FROM contacts WHERE id = bo), 'Bobby|Bobby');
  PERFORM pg_temp.expect('collision stays listed', crm_take_names_preview('bf-a', c.id)->>'count', '1');
  PERFORM pg_temp.expect('other kinds untouched', (SELECT (resolved_at IS NULL)::text FROM crm_sync_issues WHERE remote_id = 'r5'), 'true');
  PERFORM pg_temp.expect('link stamped as pulled',
     (SELECT (last_pulled_at IS NOT NULL)::text FROM crm_external_ids WHERE sellton_id = gamma AND connection_id = c.id), 'true');
  PERFORM pg_temp.expect('a done job row', (SELECT status || ' ' || queued FROM crm_backfills WHERE switch = 'apply_names'), 'done 3');

  -- 6. switch 3: one signal as a note now ---------------------------------------------------------------------------
  INSERT INTO company_signals (brain_signal_id, company_domain) VALUES (9001, 'a.example.com'), (9002, 'b.example.com'),
    (9003, 'c.example.com') ON CONFLICT DO NOTHING;
  taken := pg_temp.co('Not Linked');
  INSERT INTO company_signal_workspace (organization_id, brain_signal_id, company_id, grade) VALUES
    ('bf-a', 9001, acme, 'none'), ('bf-a', 9002, taken, 'central'), ('bf-b', 9003, pg_temp.co('B Co', 'bf-b'), 'relevant');
  PERFORM pg_temp.refused('off', $q$SELECT crm_signal_note_now('bf-a', '$q$ || c.id || $q$', 9001, 'bf-u1')$q$, 'switched_off');
  PERFORM crm_set_connection_switch('bf-a', c.id, 'push_signals', true, 'bf-u1');
  PERFORM pg_temp.refused('not linked', $q$SELECT crm_signal_note_now('bf-a', '$q$ || c.id || $q$', 9002, 'bf-u1')$q$, 'not_linked');
  PERFORM pg_temp.refused('another workspace', $q$SELECT crm_signal_note_now('bf-a', '$q$ || c.id || $q$', 9003, 'bf-u1')$q$, 'not_this_workspace');
  -- the daily 3 of 557 are used on Acme: the button still writes
  INSERT INTO crm_system_notes (organization_id, connection_id, kind, object, record_id, source_key)
  SELECT 'bf-a', c.id, 'signal', 'company', acme, 'x' || g FROM generate_series(1, 3) g;
  s := crm_signal_note_now('bf-a', c.id, 9001, 'bf-u1');
  PERFORM pg_temp.expect('queued', s->>'queued', 'true');
  SELECT count(*) INTO n FROM crm_sync_outbox WHERE connection_id = c.id AND object = 'note' AND sellton_id = (s->>'note_id')::uuid
     AND status = 'waiting';
  PERFORM pg_temp.expect('one outbox row', n::text, '1');
  PERFORM pg_temp.refused('twice', $q$SELECT crm_signal_note_now('bf-a', '$q$ || c.id || $q$', 9001, 'bf-u1')$q$, 'already_written');
  s := crm_signal_note_status('bf-a', c.id, ARRAY[acme, taken], ARRAY[9001, 9002]::bigint[]);
  PERFORM pg_temp.expect('linked', s->>'linked', jsonb_build_array(acme)::text);
  PERFORM pg_temp.expect('written', s->>'written', '[9001]');
END $$;

ROLLBACK;
\echo 'crm-backfills-contract: ok'
