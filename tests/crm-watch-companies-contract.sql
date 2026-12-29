\set ON_ERROR_STOP on

-- 557 (PLAN_CRM_TWO_WAY_SIGNALS_AND_SYNC_2026_12_16.md, lane A): the switches of a CRM connection (section 19), every CRM
-- company watched for signals (build 1), a graded signal as a note on the CRM company (build 2), the push pipeline's
-- `from` in the sweep (D96), the reason a finished outbox row keeps (D95) and the list of what Sellton wrote (D98).
-- No vendor is assumed: two made-up providers. Run with tests/run-crm-watch-companies-contract.sh. Everything rolls back.
BEGIN;
SET LOCAL TIME ZONE 'UTC';
INSERT INTO organization (id, name) VALUES ('wc-a', 'A'), ('wc-b', 'B');
INSERT INTO "user" (id, email) VALUES ('wc-u1', 'ada@example.com'), ('wc-u2', 'ben@example.com');
INSERT INTO user_organizations (user_id, organization_id, role) VALUES ('wc-u1', 'wc-a', 'org:admin'), ('wc-u2', 'wc-b', 'org:admin');
INSERT INTO crm_providers (provider, display_name, is_crm) VALUES ('acme_crm', 'Acme CRM', true), ('other_crm', 'Other CRM', true)
ON CONFLICT (provider) DO NOTHING;

CREATE FUNCTION pg_temp.co(p_name text, p_org text DEFAULT 'wc-a', p_site boolean DEFAULT true) RETURNS uuid LANGUAGE sql AS $$
  INSERT INTO companies (organization_id, name, website)
  VALUES (p_org, p_name, CASE WHEN p_site THEN lower(p_name) || '.example.com' END) RETURNING id $$;
CREATE FUNCTION pg_temp.link(p_object text, p_id uuid, p_connection uuid, p_org text DEFAULT 'wc-a') RETURNS void LANGUAGE sql AS $$
  INSERT INTO crm_external_ids (organization_id, connection_id, object, sellton_id, remote_id)
  VALUES (p_org, p_connection, p_object, p_id, p_object || ':' || p_id::text) $$;
CREATE FUNCTION pg_temp.scope(p_org text DEFAULT 'wc-a') RETURNS text LANGUAGE sql AS $$
  SELECT COALESCE(string_agg(c.name, ',' ORDER BY c.name), '') FROM signal_scope_companies(p_org) s JOIN companies c ON c.id = s.company_id $$;
CREATE FUNCTION pg_temp.sig(p_id bigint, p_company uuid, p_grade text, p_org text DEFAULT 'wc-a',
                            p_via text DEFAULT 'poll', p_at timestamptz DEFAULT now()) RETURNS void LANGUAGE sql AS $$
  INSERT INTO company_signals (brain_signal_id, company_domain, title, received_via) VALUES (p_id, 'x.example.com', 'S' || p_id, p_via)
  ON CONFLICT (brain_signal_id) DO NOTHING;
  INSERT INTO company_signal_workspace (organization_id, brain_signal_id, company_id, grade, created_at)
  VALUES (p_org, p_id, p_company, p_grade, p_at) $$;
CREATE FUNCTION pg_temp.notes(p_connection uuid) RETURNS text LANGUAGE sql AS $$
  SELECT COALESCE(string_agg(n.source_key, ',' ORDER BY n.source_key::bigint), '') FROM crm_system_notes n WHERE n.connection_id = p_connection $$;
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
  c crm_connections; cb crm_connections; s jsonb; v jsonb; n int; a uuid; b uuid; nosite uuid; gone uuid; tomb uuid;
  lone uuid; inplay uuid; other uuid; play uuid; d1 uuid; d2 uuid; pl uuid; ob bigint; r record;
BEGIN
  c := crm_connect('wc-a', 'acme_crm', '1', 'api_token', '{}', 'wc-u1');
  cb := crm_connect('wc-b', 'other_crm', '2', 'api_token', '{}', 'wc-u2');

  -- 1. the admin keys gain three (D3); a switch is not set through the generic setter's patch of one key
  PERFORM pg_temp.expect('keys', array_to_string(crm_connection_admin_keys(), ','),
    'import_scope,mostly_private_ok,pull_activity_tasks,pull_filter_remote_id,pull_filters,pull_pipeline_remote_ids,pull_private_records,push_pipeline_id,switches,watch_signals');
  PERFORM pg_temp.refused('unknown key', format('SELECT crm_set_connection_settings(%L, %L, %L)', 'wc-a', c.id, '{"push_signals": true}'), 'unknown_setting');

  -- 2. defaults (D90): unset reads as the default; nothing is stamped
  PERFORM pg_temp.expect('defaults', concat_ws(',', crm_switch_on('{}', 'watch_companies')::text, crm_switch_on('{}', 'push_signals')::text,
    crm_switch_on('{}', 'push_touches')::text, crm_switch_on('{}', 'push_tasks')::text, crm_switch_on('{}', 'push_deal_changes')::text,
    crm_switch_on('{}', 'push_record_edits')::text, crm_switch_on('{}', 'push_fill_blanks')::text, crm_switch_on('{}', 'push_person_notes')::text,
    crm_switch_on('{}', 'apply_names')::text, crm_switch_on('{}', 'no_such_switch')::text),
    'false,false,false,true,true,true,true,true,true,false');
  PERFORM pg_temp.expect('no stamp', crm_switch_from('{}', 'push_tasks')::text, NULL);
  PERFORM pg_temp.expect('bad time', crm_switch_from('{"switches": {"push_tasks": {"on": true, "from": "soon"}}}', 'push_tasks')::text, NULL);

  -- 3. the writer: refusals, stamps, audit with who (D89), the same state again writes nothing
  PERFORM pg_temp.refused('unknown switch', format('SELECT crm_set_connection_switch(%L, %L, %L, true, %L)', 'wc-a', c.id, 'push_all', 'wc-u1'), 'unknown_switch');
  PERFORM pg_temp.refused('another workspace', format('SELECT crm_set_connection_switch(%L, %L, %L, true, %L)', 'wc-b', c.id, 'push_signals', 'wc-u2'), 'connection_not_found');
  PERFORM pg_temp.refused('future start', format('SELECT crm_set_connection_switch(%L, %L, %L, true, %L, now() + interval ''1 day'')', 'wc-a', c.id, 'push_signals', 'wc-u1'), 'from_not_allowed');
  PERFORM pg_temp.refused('31 days back', format('SELECT crm_set_connection_switch(%L, %L, %L, true, %L, now() - interval ''31 days'')', 'wc-a', c.id, 'push_signals', 'wc-u1'), 'from_not_allowed');
  PERFORM pg_temp.refused('no backfill here', format('SELECT crm_set_connection_switch(%L, %L, %L, true, %L, now() - interval ''1 day'')', 'wc-a', c.id, 'push_tasks', 'wc-u1'), 'from_not_allowed');
  s := crm_set_connection_switch('wc-a', c.id, 'push_tasks', true, 'wc-u1');
  PERFORM pg_temp.expect('default on again: unchanged', (s ? 'switches')::text, 'false');
  SELECT count(*) INTO n FROM crm_sync_audit WHERE connection_id = c.id;
  PERFORM pg_temp.expect('no audit for no change', n::text, '0');
  s := crm_set_connection_switch('wc-a', c.id, 'push_tasks', false, 'wc-u1');
  PERFORM pg_temp.expect('off', crm_switch_on(s, 'push_tasks')::text, 'false');
  PERFORM pg_temp.expect('off has no from', crm_switch_from(s, 'push_tasks')::text, NULL);
  PERFORM pg_temp.expect('by', s #>> '{switches,push_tasks,by}', 'wc-u1');
  s := crm_set_connection_switch('wc-a', c.id, 'push_tasks', true, 'wc-u1');
  PERFORM pg_temp.expect('on again from now', crm_switch_from(s, 'push_tasks')::text, now()::text);
  PERFORM pg_temp.expect('audit', (SELECT string_agg(field || ':' || before_value || '>' || split_part(after_value, ' ', 1) || ':' || direction || ':' || actor_user_id, ';' ORDER BY id)
                                     FROM crm_sync_audit WHERE connection_id = c.id),
    'switch:push_tasks:on>off:admin:wc-u1;switch:push_tasks:off>on:admin:wc-u1');
  PERFORM pg_temp.expect('switch rows are not in the written list', (SELECT count(*) FROM crm_written_list('wc-a', c.id))::text, '0');
  -- a whole switches object through the generic setter is an admin key (D3), and the others stay as they were
  s := crm_set_connection_settings('wc-a', c.id, jsonb_build_object('watch_signals', true));
  PERFORM pg_temp.expect('switches kept by the setter', crm_switch_on(s, 'push_tasks')::text, 'true');

  -- 4. build 1: every CRM company with the switch on and confirmed (D6, D11)
  a := pg_temp.co('a_linked'); PERFORM pg_temp.link('company', a, c.id);
  nosite := pg_temp.co('b_nosite', 'wc-a', false); PERFORM pg_temp.link('company', nosite, c.id);
  gone := pg_temp.co('c_gone'); PERFORM pg_temp.link('company', gone, c.id);
  UPDATE crm_external_ids SET remote_deleted_at = now() WHERE sellton_id = gone;
  tomb := pg_temp.co('d_tomb'); PERFORM pg_temp.link('company', tomb, c.id);
  UPDATE crm_external_ids SET tombstoned_at = now() WHERE sellton_id = tomb;
  lone := pg_temp.co('e_lone');                                                   -- not linked
  inplay := pg_temp.co('f_inplay'); PERFORM pg_temp.link('company', inplay, c.id);
  INSERT INTO campaigns (organization_id, name, status) VALUES ('wc-a', 'Active', 'active') RETURNING id INTO play;
  INSERT INTO campaign_companies (organization_id, campaign_id, company_id) VALUES ('wc-a', play, inplay);
  other := pg_temp.co('g_other', 'wc-b'); PERFORM pg_temp.link('company', other, cb.id, 'wc-b');
  PERFORM pg_temp.expect('before the tick', pg_temp.scope(), 'f_inplay');
  v := signal_crm_watch_estimate('wc-a', c.id);
  PERFORM pg_temp.expect('estimate', v::text,
    '{"linked": 3, "to_add": 1, "never_read": 1, "with_website": 2, "already_watched": 1, "without_website": 1}');
  PERFORM pg_temp.expect('company scope before', (SELECT string_agg(co.name || ':' || s2.switched_on::text || ':' || s2.watched::text, ',' ORDER BY co.name)
                                                   FROM signal_crm_company_scope('wc-a', NULL, true) s2 JOIN companies co ON co.id = s2.company_id),
    'a_linked:false:false,b_nosite:false:false,f_inplay:false:true');
  -- on without a confirm time: not counted
  UPDATE crm_connections SET settings = jsonb_set(settings, '{switches,watch_companies}', '{"on": true}') WHERE id = c.id;
  PERFORM pg_temp.expect('no confirm', pg_temp.scope(), 'f_inplay');
  s := crm_set_connection_switch('wc-a', c.id, 'watch_companies', true, 'wc-u1');
  PERFORM pg_temp.expect('after the tick', pg_temp.scope(), 'a_linked,f_inplay');
  PERFORM pg_temp.expect('without a website counted', (SELECT count(*) FROM signal_scope_companies('wc-a', true))::text, '3');
  PERFORM pg_temp.expect('company scope after', (SELECT string_agg(co.name || ':' || s2.switched_on::text, ',' ORDER BY co.name)
                                                  FROM signal_crm_company_scope('wc-a') s2 JOIN companies co ON co.id = s2.company_id),
    'a_linked:true,f_inplay:true');
  PERFORM pg_temp.expect('the other workspace', pg_temp.scope('wc-b'), '');
  PERFORM crm_set_connection_paused('wc-a', c.id, true);
  PERFORM pg_temp.expect('paused keeps it', pg_temp.scope(), 'a_linked,f_inplay');
  PERFORM crm_set_connection_paused('wc-a', c.id, false);
  -- deleted in the CRM later: out at the next read (D11)
  UPDATE crm_external_ids SET remote_deleted_at = now() WHERE sellton_id = a;
  PERFORM pg_temp.expect('deleted later', pg_temp.scope(), 'f_inplay');
  UPDATE crm_external_ids SET remote_deleted_at = NULL WHERE sellton_id = a;
  -- off: out from the next poll, nothing deleted (D15)
  s := crm_set_connection_switch('wc-a', c.id, 'watch_companies', false, 'wc-u1');
  PERFORM pg_temp.expect('off', pg_temp.scope(), 'f_inplay');
  PERFORM pg_temp.expect('links stay', (SELECT count(*) FROM crm_external_ids WHERE connection_id = c.id AND object = 'company')::text, '5');
  s := crm_set_connection_switch('wc-a', c.id, 'watch_companies', true, 'wc-u1');
  UPDATE crm_connections SET status = 'disconnected' WHERE id = c.id;
  PERFORM pg_temp.expect('disconnected', pg_temp.scope(), 'f_inplay');
  UPDATE crm_connections SET status = 'active' WHERE id = c.id;
  -- the other workspace with its own provider (no vendor assumed)
  PERFORM crm_set_connection_switch('wc-b', cb.id, 'watch_companies', true, 'wc-u2');
  PERFORM pg_temp.expect('second provider', pg_temp.scope('wc-b'), 'g_other');

  -- 5. build 2: signals onto the CRM company (D19 to D29)
  PERFORM pg_temp.expect('off: nothing queued', crm_signal_notes_queue('wc-a')::text, '0');
  PERFORM pg_temp.sig(1, a, 'relevant', 'wc-a', 'poll', now() - interval '2 days');   -- before the tick
  s := crm_set_connection_switch('wc-a', c.id, 'push_signals', true, 'wc-u1');
  PERFORM pg_temp.sig(2, a, 'central');
  PERFORM pg_temp.sig(3, a, 'relevant');
  PERFORM pg_temp.sig(4, a, 'none');
  PERFORM pg_temp.sig(5, a, 'not_graded');
  PERFORM pg_temp.sig(6, a, 'relevant', 'wc-a', 'history');
  PERFORM pg_temp.sig(7, a, 'relevant');
  PERFORM pg_temp.sig(8, a, 'relevant');                                            -- the fourth of the day
  PERFORM pg_temp.sig(9, lone, 'central');                                          -- not linked: never (D24)
  PERFORM pg_temp.sig(10, gone, 'central');                                         -- deleted there
  PERFORM pg_temp.sig(11, tomb, 'central');                                         -- merged away there
  PERFORM pg_temp.sig(12, other, 'central', 'wc-b');                                -- another workspace
  PERFORM pg_temp.expect('estimate 30 days', crm_signal_notes_estimate('wc-a', c.id, 30)::text, '{"days": 2, "signals": 5, "companies": 1}');
  PERFORM pg_temp.expect('queued', crm_signal_notes_queue('wc-a')::text, '3');
  PERFORM pg_temp.expect('the three oldest', pg_temp.notes(c.id), '2,3,7');
  PERFORM pg_temp.expect('outbox', (SELECT string_agg(o.object || ':' || o.operation, ',') FROM crm_sync_outbox o
                                     JOIN crm_system_notes n ON n.id = o.sellton_id WHERE o.connection_id = c.id), 'note:create,note:create,note:create');
  PERFORM pg_temp.expect('a job', (SELECT count(*) FROM crm_jobs WHERE organization_id = 'wc-a' AND kind = 'sync_push')::text, '1');
  PERFORM pg_temp.expect('twice: nothing more', crm_signal_notes_queue('wc-a')::text, '0');
  PERFORM pg_temp.expect('next day: the fourth', crm_signal_notes_queue('wc-a', now() + interval '1 day')::text, '1');
  PERFORM pg_temp.expect('all four', pg_temp.notes(c.id), '2,3,7,8');
  PERFORM pg_temp.expect('the other workspace: off', crm_signal_notes_queue('wc-b')::text, '0');
  PERFORM crm_set_connection_switch('wc-b', cb.id, 'push_signals', true, 'wc-u2');
  PERFORM pg_temp.expect('the other workspace: its own', crm_signal_notes_queue('wc-b')::text, '1');
  PERFORM pg_temp.expect('no cross-workspace rows', pg_temp.notes(c.id) || '|' || pg_temp.notes(cb.id), '2,3,7,8|12');
  -- off: nothing new, nothing deleted (D95); on again: from that moment
  PERFORM crm_set_connection_switch('wc-a', c.id, 'push_signals', false, 'wc-u1');
  PERFORM pg_temp.sig(13, a, 'central');
  PERFORM pg_temp.expect('off', crm_signal_notes_queue('wc-a', now() + interval '2 days')::text, '0');
  PERFORM pg_temp.expect('rows stay', (SELECT count(*) FROM crm_system_notes WHERE connection_id = c.id)::text, '4');
  -- a 30 day choice (D92): the earlier relevant signal comes too
  PERFORM crm_set_connection_switch('wc-a', c.id, 'push_signals', true, 'wc-u1', now() - interval '30 days');
  PERFORM pg_temp.expect('backfill', crm_signal_notes_queue('wc-a', now() + interval '2 days')::text, '2');
  PERFORM pg_temp.expect('backfill rows', pg_temp.notes(c.id), '1,2,3,7,8,13');
  -- a disconnected connection takes nothing
  PERFORM pg_temp.sig(14, a, 'central');
  UPDATE crm_connections SET status = 'disconnected' WHERE id = c.id;
  PERFORM pg_temp.expect('disconnected', crm_signal_notes_queue('wc-a', now() + interval '3 days')::text, '0');
  UPDATE crm_connections SET status = 'active' WHERE id = c.id;

  -- 6. D95: an outbox row that ends ok keeps the push's reason; without one, as before
  SELECT count(*) INTO n FROM crm_outbox_claim('wc-a', c.id, 100);
  FOR r IN SELECT id FROM crm_sync_outbox WHERE connection_id = c.id AND status = 'in_flight' ORDER BY id LOOP
    PERFORM crm_outbox_finish('wc-a', c.id, jsonb_build_array(jsonb_build_object('id', r.id, 'ok', true, 'remote_id', '',
      'reason', CASE WHEN r.id % 2 = 0 THEN 'switched_off' END)));
  END LOOP;
  PERFORM pg_temp.expect('reasons', (SELECT string_agg(COALESCE(error_code, '-'), ',' ORDER BY id) FROM crm_sync_outbox
                                      WHERE connection_id = c.id AND status = 'done'),
    (SELECT string_agg(CASE WHEN id % 2 = 0 THEN 'switched_off' ELSE '-' END, ',' ORDER BY id) FROM crm_sync_outbox
      WHERE connection_id = c.id AND status = 'done'));

  -- 7. D96: the sweep sends deals made after the push pipeline's from; no stamp reads as before
  pl := ensure_crm_default_pipeline('wc-a');
  UPDATE crm_connections SET created_at = now() - interval '10 days',
         settings = settings || jsonb_build_object('push_pipeline_id', pl) WHERE id = c.id;
  INSERT INTO deals (organization_id, company_id, name, stage, source_kind, pipeline_id, created_at)
  VALUES ('wc-a', a, 'Early', 'LEAD', 'manual', pl, now() - interval '5 days') RETURNING id INTO d1;
  INSERT INTO deals (organization_id, company_id, name, stage, source_kind, pipeline_id, created_at)
  VALUES ('wc-a', inplay, 'Late', 'LEAD', 'manual', pl, now() - interval '1 hour') RETURNING id INTO d2;
  DELETE FROM crm_sync_outbox WHERE connection_id = c.id;
  UPDATE crm_connections SET settings = jsonb_set(settings, '{switches,push_pipeline}',
         jsonb_build_object('on', true, 'at', now() - interval '2 days', 'from', now() - interval '2 days')) WHERE id = c.id;
  PERFORM crm_outbox_sweep('wc-a', c.id);
  PERFORM pg_temp.expect('from the stamp', (SELECT string_agg(sellton_id::text, ',') FROM crm_sync_outbox
                                             WHERE connection_id = c.id AND object = 'deal'), d2::text);
  DELETE FROM crm_sync_outbox WHERE connection_id = c.id;
  UPDATE crm_connections SET settings = settings #- '{switches,push_pipeline}' WHERE id = c.id;
  PERFORM crm_outbox_sweep('wc-a', c.id);
  PERFORM pg_temp.expect('no stamp: since the connection', (SELECT count(*) FROM crm_sync_outbox
                                                            WHERE connection_id = c.id AND object = 'deal')::text, '2');
  -- a new push pipeline chosen again stamps a new from (the writer never answers "unchanged" for it): two audit rows
  PERFORM crm_set_connection_switch('wc-a', c.id, 'push_pipeline', true, 'wc-u1');
  PERFORM crm_set_connection_switch('wc-a', c.id, 'push_pipeline', true, 'wc-u1');
  PERFORM pg_temp.expect('push_pipeline restamped', (SELECT count(*) FROM crm_sync_audit WHERE connection_id = c.id
                                                     AND field = 'switch:push_pipeline')::text, '2');

  -- 8. D98: the push rows only, newest first, paged
  INSERT INTO crm_sync_audit (organization_id, connection_id, object, sellton_id, field, after_value, direction)
  SELECT 'wc-a', c.id, 'note', gen_random_uuid(), 'body_text', 'n' || g, 'push' FROM generate_series(1, 3) g;
  INSERT INTO crm_sync_audit (organization_id, connection_id, object, sellton_id, field, after_value, direction)
  VALUES ('wc-a', c.id, 'company', a, 'name', 'pulled', 'pull');
  PERFORM pg_temp.expect('written', (SELECT string_agg(after_value, ',' ORDER BY id DESC) FROM crm_written_list('wc-a', c.id)), 'n3,n2,n1');
  SELECT min(id) INTO ob FROM crm_written_list('wc-a', c.id, 2);
  PERFORM pg_temp.expect('page two', (SELECT string_agg(after_value, ',') FROM crm_written_list('wc-a', c.id, 2, ob)), 'n1');
  PERFORM pg_temp.expect('other workspace sees none', (SELECT count(*) FROM crm_written_list('wc-b', c.id))::text, '0');

  -- 9. the poll's Brain and history marks keep updated_at (the CRM sweep would read them as Sellton's change); a real
  --    change still moves it. A stand-in for update_companies_updated_at, with the clock, sorts before 557's trigger.
  EXECUTE 'CREATE FUNCTION public.wc_touch() RETURNS trigger LANGUAGE plpgsql AS $f$ BEGIN NEW.updated_at := clock_timestamp(); RETURN NEW; END $f$';
  EXECUTE 'CREATE TRIGGER aa_wc_touch BEFORE UPDATE ON public.companies FOR EACH ROW EXECUTE FUNCTION public.wc_touch()';
  UPDATE companies SET name = 'h_marks' WHERE id = a;
  SELECT updated_at INTO STRICT v FROM (SELECT to_jsonb(updated_at) AS updated_at FROM companies WHERE id = a) z;
  UPDATE companies SET brain_requested_at = now(), brain_company_id = 7, signals_history_skipped_at = now() WHERE id = a;
  PERFORM pg_temp.expect('marks keep updated_at', (SELECT to_jsonb(updated_at)::text FROM companies WHERE id = a), v::text);
  UPDATE companies SET name = 'h_marks_2', signals_history_read_at = now() WHERE id = a;
  PERFORM pg_temp.expect('a real change moves it', ((SELECT to_jsonb(updated_at)::text FROM companies WHERE id = a) <> v::text)::text, 'true');

  RAISE NOTICE 'crm-watch-companies-contract: all checks passed';
END $$;

ROLLBACK;
