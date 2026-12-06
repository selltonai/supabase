\set ON_ERROR_STOP on

-- 509 (PLAN_CRM_FOLD_IN G1, G2; C44, D18): companies of imported and synced deals stay out of the paid Signals scope
-- until their import or connection is ticked. Run with tests/run-crm-signals-scope-contract.sh. Everything rolls back.
BEGIN;
SET LOCAL TIME ZONE 'UTC';
INSERT INTO organization (id, name) VALUES ('sig-a', 'A'), ('sig-b', 'B');
INSERT INTO "user" (id, email) VALUES ('sig-u1', 'ada@example.com');
INSERT INTO user_organizations (user_id, organization_id, role) VALUES ('sig-u1', 'sig-a', 'org:admin');
INSERT INTO crm_providers (provider, display_name, is_crm) VALUES ('acme_crm', 'Acme CRM', true);

CREATE FUNCTION pg_temp.co(p_name text, p_org text DEFAULT 'sig-a') RETURNS uuid LANGUAGE sql AS $$
  INSERT INTO companies (organization_id, name, website) VALUES (p_org, p_name, lower(p_name) || '.example.com') RETURNING id $$;
CREATE FUNCTION pg_temp.deal(p_company uuid, p_source text, p_org text DEFAULT 'sig-a') RETURNS uuid LANGUAGE plpgsql AS $$
DECLARE v uuid;
BEGIN
  INSERT INTO deals (organization_id, company_id, name, stage, source_kind, pipeline_id)
  VALUES (p_org, p_company, 'Deal', 'LEAD', p_source, ensure_crm_default_pipeline(p_org)) RETURNING id INTO v;
  RETURN v;
END $$;
CREATE FUNCTION pg_temp.linked(p_deal uuid, p_connection uuid, p_run uuid, p_org text DEFAULT 'sig-a') RETURNS void LANGUAGE sql AS $$
  INSERT INTO crm_external_ids (organization_id, connection_id, object, sellton_id, remote_id, created_run_id)
  VALUES (p_org, p_connection, 'deal', p_deal, p_deal::text, p_run) $$;
CREATE FUNCTION pg_temp.scope(p_org text DEFAULT 'sig-a') RETURNS text LANGUAGE sql AS $$
  SELECT string_agg(c.name, ',' ORDER BY c.name) FROM signal_scope_companies(p_org) s JOIN companies c ON c.id = s.company_id $$;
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
  csv uuid; run1 uuid; run2 uuid; imp1 uuid; imp2 uuid; imp_co uuid; c crm_connections; c2 crm_connections;
  play uuid; done uuid; lst uuid := gen_random_uuid(); x uuid; y uuid; ct uuid; d uuid; n int; v jsonb; before text; link bigint;
BEGIN
  SELECT id INTO csv FROM crm_ensure_csv_connection('sig-a');
  INSERT INTO crm_sync_runs (organization_id, connection_id, mode) VALUES ('sig-a', csv, 'first_import') RETURNING id INTO run1;
  INSERT INTO crm_sync_runs (organization_id, connection_id, mode) VALUES ('sig-a', csv, 'first_import') RETURNING id INTO run2;
  INSERT INTO crm_imports (organization_id, kind, object, status, run_id, options) VALUES ('sig-a', 'import', 'deal', 'done', run1, '{"start_follow_ups": false}') RETURNING id INTO imp1;
  INSERT INTO crm_imports (organization_id, kind, object, status, run_id) VALUES ('sig-a', 'import', 'deal', 'done', run2) RETURNING id INTO imp2;
  INSERT INTO crm_imports (organization_id, kind, object, status) VALUES ('sig-a', 'import', 'company', 'done') RETURNING id INTO imp_co;
  c := crm_connect('sig-a', 'acme_crm', '1', 'api_token', '{}', 'sig-u1');
  INSERT INTO organization_settings (organization_id, general_settings) VALUES ('sig-a', jsonb_build_object('signals', jsonb_build_object('list_ids', jsonb_build_array(lst))))
  ON CONFLICT (organization_id) DO UPDATE SET general_settings = EXCLUDED.general_settings;
  INSERT INTO campaigns (organization_id, name, status) VALUES ('sig-a', 'Active', 'active') RETURNING id INTO play;
  INSERT INTO campaigns (organization_id, name, status) VALUES ('sig-a', 'Done', 'completed') RETURNING id INTO done;

  -- 1. every other reason counts as before, each company with an imported or synced deal beside it where it can have one
  PERFORM pg_temp.deal(pg_temp.co('k_play'), 'play');
  PERFORM pg_temp.deal(pg_temp.co('k_signal'), 'signal');
  PERFORM pg_temp.deal(pg_temp.co('k_inbound'), 'inbound');
  PERFORM pg_temp.deal(pg_temp.co('k_manual'), 'manual');
  x := pg_temp.co('k_null'); d := pg_temp.deal(x, 'manual');
  ALTER TABLE deals ALTER COLUMN source_kind DROP NOT NULL;
  UPDATE deals SET source_kind = NULL WHERE id = d;
  x := pg_temp.co('r_active'); PERFORM pg_temp.linked(pg_temp.deal(x, 'import'), csv, run1);
  INSERT INTO campaign_companies (campaign_id, company_id, organization_id) VALUES (play, x, 'sig-a');
  x := pg_temp.co('r_blocked'); PERFORM pg_temp.linked(pg_temp.deal(x, 'import'), csv, run2);
  INSERT INTO campaign_companies (campaign_id, company_id, organization_id, blocked_by_icp) VALUES (play, x, 'sig-a', true);
  x := pg_temp.co('r_finished'); PERFORM pg_temp.linked(pg_temp.deal(x, 'import'), csv, run2);
  INSERT INTO campaign_companies (campaign_id, company_id, organization_id) VALUES (done, x, 'sig-a');
  x := pg_temp.co('r_list'); PERFORM pg_temp.linked(pg_temp.deal(x, 'import'), csv, run1);
  INSERT INTO crm_list_members (organization_id, list_id, company_id) VALUES ('sig-a', lst, x);
  x := pg_temp.co('r_listperson'); PERFORM pg_temp.linked(pg_temp.deal(x, 'crm_sync'), c.id, NULL);
  INSERT INTO contacts (organization_id, name) VALUES ('sig-a', 'P') RETURNING id INTO ct;
  INSERT INTO company_contacts (organization_id, company_id, contact_id) VALUES ('sig-a', x, ct);
  INSERT INTO crm_list_members (organization_id, list_id, contact_id) VALUES ('sig-a', lst, ct);
  -- a deal made in Sellton, linked to the connection (pushed), stays a reason of its own
  x := pg_temp.co('k_pushed'); PERFORM pg_temp.linked(pg_temp.deal(x, 'play'), c.id, NULL);
  -- the only reason is an import or a sync
  PERFORM pg_temp.linked(pg_temp.deal(pg_temp.co('i_one'), 'import'), csv, run1);
  x := pg_temp.co('i_closed'); d := pg_temp.deal(x, 'import'); PERFORM pg_temp.linked(d, csv, run1);
  UPDATE deals SET stage = 'WON', closed_at = now() WHERE id = d;
  PERFORM pg_temp.linked(pg_temp.deal(pg_temp.co('i_two'), 'import'), csv, run2);
  PERFORM pg_temp.linked(pg_temp.deal(pg_temp.co('s_one'), 'crm_sync'), c.id, NULL);
  PERFORM pg_temp.deal(pg_temp.co('i_nolink'), 'import');
  PERFORM pg_temp.deal(pg_temp.co('s_nolink'), 'crm_sync');
  -- the same company, an imported Won deal and an open one of a person
  x := pg_temp.co('k_both'); d := pg_temp.deal(x, 'import'); PERFORM pg_temp.linked(d, csv, run2);
  UPDATE deals SET stage = 'WON', closed_at = now() WHERE id = d;
  PERFORM pg_temp.deal(x, 'manual');
  before := 'k_both,k_inbound,k_manual,k_null,k_play,k_pushed,k_signal,r_active,r_list,r_listperson';
  PERFORM pg_temp.expect('nothing ticked', pg_temp.scope(), before);
  -- 441's own function: the finished play's company is what a confirmation adds, the imported deal does not hide it
  PERFORM pg_temp.expect('finished plays waiting',
    (SELECT string_agg(co.name, ',') FROM signal_finished_play_companies('sig-a') f JOIN companies co ON co.id = f.company_id), 'r_finished');
  INSERT INTO brain_signal_cursor (environment) VALUES ('finished_plays:sig-a');
  PERFORM pg_temp.expect('stamped', pg_temp.scope(), replace(before, 'r_active,', 'r_active,r_finished,'));
  PERFORM pg_temp.expect('finished plays none', (SELECT count(*)::text FROM signal_finished_play_companies('sig-a')), '0');
  DELETE FROM brain_signal_cursor;

  -- 2. what a tick would add: the count and the past reads
  PERFORM pg_temp.expect('imp1 counts', (SELECT count(*) || '/' || count(*) FILTER (WHERE NOT watched) FROM signal_crm_watch_companies('sig-a', import_id => imp1)), '4/2');
  PERFORM pg_temp.expect('imp2 counts', (SELECT count(*) || '/' || count(*) FILTER (WHERE NOT watched) FROM signal_crm_watch_companies('sig-a', import_id => imp2)), '4/3');
  PERFORM pg_temp.expect('connection counts', (SELECT count(*) || '/' || count(*) FILTER (WHERE NOT watched) FROM signal_crm_watch_companies('sig-a', connection_id => c.id)), '3/1');
  PERFORM pg_temp.expect('csv is no CRM', (SELECT count(*)::text FROM signal_crm_watch_companies('sig-a', connection_id => csv)), '0');
  PERFORM pg_temp.expect('neither', (SELECT count(*)::text FROM signal_crm_watch_companies('sig-a')), '0');
  PERFORM pg_temp.expect('both', (SELECT count(*)::text FROM signal_crm_watch_companies('sig-a', imp1, c.id)), '0');
  PERFORM pg_temp.expect('other workspace', (SELECT count(*)::text FROM signal_crm_watch_companies('sig-b', import_id => imp1)), '0');
  PERFORM pg_temp.expect('other workspace, connection', (SELECT count(*)::text FROM signal_crm_watch_companies('sig-b', connection_id => c.id)), '0');
  UPDATE companies SET signals_history_read_at = now() WHERE name = 'i_one' AND organization_id = 'sig-a';
  PERFORM pg_temp.expect('past reads', (SELECT count(*) FILTER (WHERE NOT watched AND signals_history_read_at IS NULL)::text FROM signal_crm_watch_companies('sig-a', import_id => imp1)), '1');
  UPDATE companies SET website = NULL WHERE name = 'i_closed' AND organization_id = 'sig-a';
  PERFORM pg_temp.expect('no domain', (SELECT count(*) FROM signal_crm_watch_companies('sig-a', import_id => imp1)) || '/' || (SELECT count(*) FROM signal_crm_watch_companies('sig-a', import_id => imp1, include_without_domain => true)), '3/4');
  UPDATE companies SET website = 'i-closed.example.com' WHERE name = 'i_closed' AND organization_id = 'sig-a';

  -- 3. one import ticked: its companies, no other
  IF NOT crm_set_import_signals('sig-a', imp1, true, 'sig-u1') THEN RAISE EXCEPTION 'tick'; END IF;
  SELECT options INTO v FROM crm_imports WHERE id = imp1;
  IF v->>'signals' <> 'true' OR v->>'signals_by' <> 'sig-u1' OR NOT v ? 'signals_at' OR v->>'start_follow_ups' <> 'false' THEN RAISE EXCEPTION 'options %', v; END IF;
  PERFORM pg_temp.expect('imp1 ticked', pg_temp.scope(), 'i_closed,i_one,' || before);
  PERFORM pg_temp.expect('imp1 all watched', (SELECT count(*) FILTER (WHERE NOT watched)::text FROM signal_crm_watch_companies('sig-a', import_id => imp1)), '0');
  -- undone: out, and it cannot be ticked again, only taken back
  UPDATE crm_imports SET status = 'undone' WHERE id = imp1;
  PERFORM pg_temp.expect('undone', pg_temp.scope(), before);
  PERFORM pg_temp.expect('undone counts', (SELECT count(*)::text FROM signal_crm_watch_companies('sig-a', import_id => imp1)), '0');
  PERFORM pg_temp.refused('undone tick', format('SELECT crm_set_import_signals(''sig-a'', %L, true, ''sig-u1'')', imp1), 'import_undone');
  IF crm_set_import_signals('sig-a', imp1, false, 'sig-u1') THEN RAISE EXCEPTION 'untick'; END IF;
  UPDATE crm_imports SET status = 'done' WHERE id = imp1;
  PERFORM pg_temp.expect('unticked', pg_temp.scope(), before);
  IF crm_set_import_signals('sig-a', imp2, NULL, 'sig-u1') THEN RAISE EXCEPTION 'null is off'; END IF;
  PERFORM pg_temp.refused('no person', format('SELECT crm_set_import_signals(''sig-a'', %L, true, '' '')', imp2), 'actor_required');
  PERFORM pg_temp.refused('companies', format('SELECT crm_set_import_signals(''sig-a'', %L, true, ''sig-u1'')', imp_co), 'not_a_deal_import');
  PERFORM pg_temp.refused('other workspace', format('SELECT crm_set_import_signals(''sig-b'', %L, true, ''sig-u1'')', imp2), 'import_not_found');
  -- an import's value that is no true is off; an import with no run adds nothing
  UPDATE crm_imports SET options = '{"signals": "yes"}' WHERE id = imp2;
  PERFORM pg_temp.expect('not true', pg_temp.scope(), before);
  UPDATE crm_imports SET options = '{"signals": true}', run_id = NULL WHERE id = imp2;
  PERFORM pg_temp.expect('no run', pg_temp.scope(), before);
  UPDATE crm_imports SET options = '{}', run_id = run2 WHERE id = imp2;

  -- 4. the connection ticked (a made-up vendor), paused, disconnected; another workspace's tick; the csv row's own setting
  PERFORM crm_set_connection_settings('sig-a', c.id, '{"watch_signals": true}');
  PERFORM pg_temp.expect('connection ticked', pg_temp.scope(), before || ',s_one');
  PERFORM crm_set_connection_paused('sig-a', c.id, true);
  UPDATE crm_connections SET status = 'needs_reconnect' WHERE id = c.id;
  PERFORM pg_temp.expect('paused, needs reconnect', pg_temp.scope(), before || ',s_one');
  PERFORM crm_set_connection_settings('sig-a', c.id, '{"watch_signals": null}');
  PERFORM pg_temp.expect('connection unticked', pg_temp.scope(), before);
  PERFORM crm_set_connection_settings('sig-a', c.id, '{"watch_signals": true}');
  -- a deal deleted in the CRM, or one whose link is a tombstone, keeps no company in the paid scope and is in no count;
  -- a deal that is there again counts again; a company with another live synced deal stays
  SELECT e.id INTO link FROM crm_external_ids e JOIN deals d2 ON d2.id = e.sellton_id JOIN companies co ON co.id = d2.company_id
   WHERE e.connection_id = c.id AND co.name = 's_one';
  UPDATE crm_external_ids SET remote_deleted_at = now() WHERE id = link;
  PERFORM pg_temp.expect('deleted in the CRM', pg_temp.scope(), before);
  PERFORM pg_temp.expect('deleted, counts', (SELECT count(*)::text FROM signal_crm_watch_companies('sig-a', connection_id => c.id)), '2');
  UPDATE crm_external_ids SET remote_deleted_at = NULL, tombstoned_at = now() WHERE id = link;
  PERFORM pg_temp.expect('tombstone', pg_temp.scope(), before);
  PERFORM pg_temp.expect('tombstone, counts', (SELECT count(*)::text FROM signal_crm_watch_companies('sig-a', connection_id => c.id)), '2');
  UPDATE crm_external_ids SET tombstoned_at = NULL WHERE id = link;
  PERFORM pg_temp.expect('there again', pg_temp.scope(), before || ',s_one');
  SELECT co.id INTO x FROM companies co WHERE co.name = 's_one' AND co.organization_id = 'sig-a';
  UPDATE deals SET stage = 'WON', closed_at = now() WHERE company_id = x;
  d := pg_temp.deal(x, 'crm_sync'); PERFORM pg_temp.linked(d, c.id, NULL);
  UPDATE crm_external_ids SET remote_deleted_at = now() WHERE id = link;
  PERFORM pg_temp.expect('another live deal', pg_temp.scope(), before || ',s_one');
  UPDATE crm_external_ids SET remote_deleted_at = NULL WHERE id = link;

  PERFORM crm_disconnect('sig-a', c.id, 'sig-u1');
  PERFORM pg_temp.expect('disconnected', pg_temp.scope(), before);
  -- the same account connected again is the same row with its links, and not its tick; the other settings stay
  c2 := crm_connect('sig-a', 'acme_crm', '1', 'api_token', '{"pull_filter_remote_id": "7"}', 'sig-u1');
  IF c2.id <> c.id OR c2.settings ? 'watch_signals' OR c2.settings->>'pull_filter_remote_id' <> '7' THEN RAISE EXCEPTION 'reconnected: %', c2.settings; END IF;
  PERFORM pg_temp.expect('reconnected', pg_temp.scope(), before);
  PERFORM crm_set_connection_settings('sig-a', c.id, '{"watch_signals": true}');
  PERFORM pg_temp.expect('ticked again', pg_temp.scope(), before || ',s_one');
  -- connecting an open row again, or a token that ran out, is no disconnect
  c2 := crm_connect('sig-a', 'acme_crm', '1', 'api_token', '{}', 'sig-u1');
  UPDATE crm_connections SET status = 'needs_reconnect' WHERE id = c.id;
  UPDATE crm_connections SET status = 'active' WHERE id = c.id;
  PERFORM pg_temp.expect('still ticked', pg_temp.scope(), before || ',s_one');
  -- a tick written while disconnected does not come alive either
  PERFORM crm_disconnect('sig-a', c.id, 'sig-u1');
  UPDATE crm_connections SET settings = settings || '{"watch_signals": true}' WHERE id = c.id;
  c2 := crm_connect('sig-a', 'acme_crm', '1', 'api_token', '{}', 'sig-u1');
  PERFORM pg_temp.expect('written while disconnected', pg_temp.scope(), before);
  PERFORM crm_disconnect('sig-a', c.id, 'sig-u1');
  UPDATE crm_connections SET settings = '{"watch_signals": true}' WHERE id = csv;
  PERFORM pg_temp.expect('the csv row ticks nothing', pg_temp.scope(), before);
  x := pg_temp.co('b_import', 'sig-b'); PERFORM pg_temp.deal(x, 'import', 'sig-b');
  y := pg_temp.co('b_manual', 'sig-b'); PERFORM pg_temp.deal(y, 'manual', 'sig-b');
  PERFORM pg_temp.expect('workspace b', pg_temp.scope('sig-b'), 'b_manual');
  PERFORM pg_temp.expect('workspace a', pg_temp.scope(), before);

  -- 5. service role only
  SELECT count(*) INTO n FROM pg_proc p WHERE p.proname IN ('signal_scope_companies', 'crm_set_import_signals', 'signal_crm_watch_companies')
    AND (has_function_privilege('anon', p.oid, 'EXECUTE') OR has_function_privilege('authenticated', p.oid, 'EXECUTE')
         OR NOT has_function_privilege('service_role', p.oid, 'EXECUTE'));
  IF n <> 0 THEN RAISE EXCEPTION 'rights: %', n; END IF;
END;
$$;
ROLLBACK;

-- 6. the rollback gives 441 back (every deal counts again) and 509 applies again over it
BEGIN;
\ir ../migrations/next-release/rollback/509_signals-scope-imported-deals.rollback.sql
INSERT INTO organization (id, name) VALUES ('sig-r', 'R');
INSERT INTO companies (organization_id, name, website) VALUES ('sig-r', 'imported', 'imported.example.com');
INSERT INTO deals (organization_id, company_id, name, stage, source_kind, pipeline_id)
SELECT 'sig-r', id, 'Deal', 'LEAD', 'import', ensure_crm_default_pipeline('sig-r') FROM companies WHERE organization_id = 'sig-r';
DO $$ BEGIN
  IF (SELECT count(*) FROM signal_scope_companies('sig-r')) <> 1 THEN RAISE EXCEPTION 'rollback: 441 is not back'; END IF;
  IF to_regprocedure('signal_crm_watch_companies(text, uuid, uuid, boolean)') IS NOT NULL
     OR to_regprocedure('crm_connection_tick_ends()') IS NOT NULL
     OR to_regprocedure('crm_set_import_signals(text, uuid, boolean, text)') IS NOT NULL THEN RAISE EXCEPTION 'rollback: a function is left'; END IF;
END $$;
\ir ../migrations/next-release/509_signals-scope-imported-deals.sql
\ir ../migrations/next-release/509_signals-scope-imported-deals.sql
DO $$ BEGIN
  IF (SELECT count(*) FROM signal_scope_companies('sig-r')) <> 0 THEN RAISE EXCEPTION 'applied again: the imported deal counts'; END IF;
END $$;
ROLLBACK;
