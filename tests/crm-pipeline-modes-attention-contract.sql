\set ON_ERROR_STOP on

-- 513 (CRM C2 and C3, F2 and F3): pipeline modes and the needs-attention list. Run with
-- tests/run-crm-pipeline-modes-contract.sh. Everything rolls back.
BEGIN;
SET LOCAL TIME ZONE 'UTC';

CREATE FUNCTION pg_temp.refused(p_sql TEXT, p_state TEXT, p_detail TEXT) RETURNS TEXT
LANGUAGE plpgsql AS $$
DECLARE
  v_state TEXT;
  v_detail TEXT;
  v_hint TEXT;
BEGIN
  BEGIN
    EXECUTE p_sql;
  EXCEPTION WHEN OTHERS THEN
    GET STACKED DIAGNOSTICS v_state = RETURNED_SQLSTATE, v_detail = PG_EXCEPTION_DETAIL, v_hint = PG_EXCEPTION_HINT;
    IF v_state <> p_state OR COALESCE(v_detail, '') <> COALESCE(p_detail, '') THEN
      RAISE EXCEPTION 'expected % % for [%], got % % %', p_state, p_detail, LEFT(p_sql, 200), v_state, v_detail, SQLERRM;
    END IF;
    RETURN COALESCE(v_hint, '');
  END;
  RAISE EXCEPTION 'expected % % for [%], got no error', p_state, p_detail, LEFT(p_sql, 200);
END;
$$;
CREATE FUNCTION pg_temp.eq(p_got ANYELEMENT, p_want ANYELEMENT, p_what TEXT) RETURNS VOID
LANGUAGE plpgsql AS $$
BEGIN
  IF p_got IS DISTINCT FROM p_want THEN
    RAISE EXCEPTION '%: got %, want %', p_what, p_got, p_want;
  END IF;
END;
$$;
CREATE FUNCTION pg_temp.p(p_name TEXT, p_org TEXT DEFAULT 'org_md_a') RETURNS UUID
LANGUAGE sql AS $$ SELECT id FROM public.pipelines WHERE organization_id = p_org AND name = p_name $$;
CREATE FUNCTION pg_temp.mode_of(p_name TEXT, p_org TEXT DEFAULT 'org_md_a') RETURNS TEXT
LANGUAGE sql AS $$ SELECT mode || ' ' || followups_enabled FROM public.pipelines WHERE organization_id = p_org AND name = p_name $$;

-- 1. What 513 made of the pipelines that existed: no switch changed ------------------------------------------------------
DO $$
BEGIN
  PERFORM pg_temp.eq(pg_temp.mode_of('Sales', 'org_modes_old'), 'nurture true', '1 on = nurture');
  PERFORM pg_temp.eq(pg_temp.mode_of('Own off', 'org_modes_old'), 'engage false', '1 own off = engage');
  PERFORM pg_temp.eq(pg_temp.mode_of('Pulled', 'org_modes_old'), 'monitor false', '1 pulled off = monitor');
  PERFORM pg_temp.eq(pg_temp.mode_of('Pulled on', 'org_modes_old'), 'nurture true', '1 switched on by a person stays on');
  PERFORM pg_temp.eq(pg_temp.mode_of('Imported', 'org_modes_old'), 'monitor false', '1 imported off = monitor');
END $$;

INSERT INTO public.organization (id, name) VALUES ('org_md_a', 'Modes A'), ('org_md_b', 'Modes B');
INSERT INTO public."user" (id, email) VALUES ('u_md', 'md1@example.com'), ('u_md_2', 'md2@example.com'), ('u_md_out', 'md3@example.com');
INSERT INTO public.user_organizations (user_id, organization_id) VALUES
  ('u_md', 'org_md_a'), ('u_md_2', 'org_md_a'), ('u_md_out', 'org_md_b');

-- 2. New pipelines, and the two ways a mode changes ------------------------------------------------------------------------
DO $$
DECLARE
  v public.pipelines;
  q TEXT;
BEGIN
  PERFORM public.ensure_crm_default_pipeline('org_md_a');
  PERFORM public.ensure_crm_default_pipeline('org_md_b');
  PERFORM pg_temp.eq(pg_temp.mode_of('Sales'), 'nurture true', '2 the default pipeline');
  PERFORM public.create_crm_pipeline('org_md_a', 'u_md', 'Upsell', 'upsell', '[{"name":"A","meaning":"lead"}]');
  PERFORM pg_temp.eq(pg_temp.mode_of('Upsell'), 'nurture true', '2 a pipeline made by hand');
  INSERT INTO public.pipelines (organization_id, name, source) VALUES ('org_md_a', 'Import', 'import');
  PERFORM pg_temp.eq(pg_temp.mode_of('Import'), 'monitor false', '2 an imported pipeline starts on monitor');
  PERFORM * FROM public.crm_sync_pipelines('org_md_a', '[{"key":"1","name":"Pulled","active":true}]', NULL);
  PERFORM pg_temp.eq(pg_temp.mode_of('Pulled'), 'monitor false', '2 a pulled pipeline starts on monitor');
  PERFORM pg_temp.eq((SELECT mode_set_at FROM public.pipelines WHERE id = pg_temp.p('Pulled')), NULL::TIMESTAMPTZ, '2 nobody chose yet');

  v := public.set_crm_pipeline_mode('org_md_a', pg_temp.p('Pulled'), 'u_md', 'suggest');
  PERFORM pg_temp.eq(v.mode || ' ' || v.followups_enabled, 'suggest false', '2 suggest');
  PERFORM pg_temp.eq(v.mode_set_by_user_id::TEXT, 'u_md', '2 who chose');
  PERFORM pg_temp.eq(v.mode_set_at, NOW(), '2 when');
  v := public.set_crm_pipeline_mode('org_md_a', pg_temp.p('Pulled'), 'u_md', 'engage');
  PERFORM pg_temp.eq(v.followups_enabled, FALSE, '2 engage has no scheduled follow-up');
  v := public.set_crm_pipeline_mode('org_md_a', pg_temp.p('Pulled'), 'u_md', 'nurture');
  PERFORM pg_temp.eq(v.followups_enabled, TRUE, '2 nurture has');
  -- the old switch
  PERFORM public.update_crm_pipeline('org_md_a', pg_temp.p('Pulled'), 'u_md', '{"followups_enabled": false}');
  PERFORM pg_temp.eq(pg_temp.mode_of('Pulled'), 'monitor false', '2 the switch off on a pulled pipeline = back to monitor');
  PERFORM public.update_crm_pipeline('org_md_a', pg_temp.p('Upsell'), 'u_md', '{"followups_enabled": false}');
  PERFORM pg_temp.eq(pg_temp.mode_of('Upsell'), 'engage false', '2 the switch off on an own pipeline = engage');
  PERFORM public.update_crm_pipeline('org_md_a', pg_temp.p('Upsell'), 'u_md', '{"followups_enabled": true}');
  PERFORM public.update_crm_pipeline('org_md_a', pg_temp.p('Pulled'), 'u_md', '{"followups_enabled": true}');
  PERFORM pg_temp.eq(pg_temp.mode_of('Pulled'), 'nurture true', '2 the switch on = nurture');
  PERFORM public.set_crm_pipeline_mode('org_md_a', pg_temp.p('Pulled'), 'u_md', 'monitor');
  PERFORM public.update_crm_pipeline('org_md_a', pg_temp.p('Pulled'), 'u_md', '{"name": "Pulled", "followups_enabled": false}');
  PERFORM pg_temp.eq(pg_temp.mode_of('Pulled'), 'monitor false', '2 off again changes nothing');
  PERFORM public.update_crm_pipeline('org_md_a', pg_temp.p('Pulled'), 'u_md', '{"sort_order": 3}');
  PERFORM pg_temp.eq(pg_temp.mode_of('Pulled'), 'monitor false', '2 another key changes nothing');

  -- stored as told, or refused
  INSERT INTO public.pipelines (organization_id, name, source, followups_enabled) VALUES
    ('org_md_a', 'Told on', 'crm_sync', TRUE), ('org_md_a', 'Told off', 'import', FALSE), ('org_md_a', 'Own told off', 'sellton', FALSE);
  INSERT INTO public.pipelines (organization_id, name, mode) VALUES ('org_md_a', 'Told mode', 'suggest');
  PERFORM pg_temp.eq(pg_temp.mode_of('Told on'), 'nurture true', '2 told on is on');
  PERFORM pg_temp.eq(pg_temp.mode_of('Told off'), 'monitor false', '2 told off, imported');
  PERFORM pg_temp.eq(pg_temp.mode_of('Own told off'), 'engage false', '2 told off, own');
  PERFORM pg_temp.eq(pg_temp.mode_of('Told mode'), 'suggest false', '2 told a mode');
  PERFORM pg_temp.refused('INSERT INTO public.pipelines (organization_id, name, mode, followups_enabled) VALUES (''org_md_a'', ''X'', ''monitor'', TRUE)', '23514', 'mode_followups_conflict');
  PERFORM pg_temp.refused('INSERT INTO public.pipelines (organization_id, name, mode, followups_enabled) VALUES (''org_md_a'', ''X'', ''nurture'', FALSE)', '23514', 'mode_followups_conflict');
  PERFORM pg_temp.refused(FORMAT('UPDATE public.pipelines SET mode = ''suggest'', followups_enabled = TRUE WHERE id = %L', pg_temp.p('Own told off')), '23514', 'mode_followups_conflict');
  UPDATE public.pipelines SET mode = 'nurture', followups_enabled = TRUE WHERE id = pg_temp.p('Own told off');
  PERFORM pg_temp.eq(pg_temp.mode_of('Own told off'), 'nurture true', '2 both and agreeing');

  q := 'SELECT public.set_crm_pipeline_mode(%L, %L, %L, %L)';
  PERFORM pg_temp.refused(FORMAT(q, 'org_md_a', pg_temp.p('Sales'), 'u_md', 'loud'), '22023', 'mode_invalid');
  PERFORM pg_temp.refused(FORMAT(q, 'org_md_a', pg_temp.p('Sales'), 'u_md', NULL), '22023', 'mode_invalid');
  PERFORM pg_temp.refused(FORMAT(q, 'org_md_a', pg_temp.p('Sales'), NULL, 'engage'), '23514', 'person_required');
  PERFORM pg_temp.refused(FORMAT(q, 'org_md_a', pg_temp.p('Sales'), 'u_md_out', 'engage'), '23514', 'person_required');
  PERFORM pg_temp.refused(FORMAT(q, 'org_md_b', pg_temp.p('Sales'), 'u_md_out', 'engage'), 'P0002', 'pipeline_not_found');
  UPDATE public.pipelines SET state = 'archived' WHERE id = pg_temp.p('Import');
  PERFORM pg_temp.refused(FORMAT(q, 'org_md_a', pg_temp.p('Import'), 'u_md', 'engage'), '23514', 'pipeline_archived');
END $$;

-- 3. The first days after follow-ups go on ------------------------------------------------------------------------------------
INSERT INTO public.companies (id, organization_id, name)
SELECT ('c5130000-0000-4000-8000-' || LPAD(n::TEXT, 12, '0'))::UUID, 'org_md_a', 'Company ' || n FROM GENERATE_SERIES(1, 60) n;
INSERT INTO public.deals (id, organization_id, company_id, name, stage, owner_user_id, currency, pipeline_id, source_kind,
                          last_activity_at, nurture_enabled, next_nurture_at)
SELECT ('d5130000-0000-4000-8000-' || LPAD(n::TEXT, 12, '0'))::UUID, 'org_md_a', ('c5130000-0000-4000-8000-' || LPAD(n::TEXT, 12, '0'))::UUID,
       'Deal ' || n, 'LEAD', 'u_md', 'EUR', pg_temp.p('Upsell'), 'manual', NOW() - MAKE_INTERVAL(days => 200 - n),
       n <> 50, CASE WHEN n = 49 THEN NOW() + INTERVAL '90 days' WHEN n % 2 = 0 THEN NOW() - INTERVAL '60 days' END
FROM GENERATE_SERIES(1, 50) n;
DO $$
DECLARE
  v_updated TIMESTAMPTZ;
  n INTEGER;
  r JSONB;
BEGIN
  DELETE FROM public.crm_followup_starts;
  PERFORM public.set_crm_pipeline_mode('org_md_a', pg_temp.p('Upsell'), 'u_md', 'engage');
  SELECT COUNT(*) INTO n FROM public.claim_crm_due_deals('org_md_a', NOW(), 500);
  PERFORM pg_temp.eq(n, 0, '3 nothing is due while the mode is engage');
  SET LOCAL session_replication_role = replica;
  UPDATE public.deals SET updated_at = NOW() - INTERVAL '5 days' WHERE pipeline_id = pg_temp.p('Upsell');
  SET LOCAL session_replication_role = origin;
  SELECT MAX(updated_at) INTO v_updated FROM public.deals WHERE pipeline_id = pg_temp.p('Upsell');
  PERFORM public.set_crm_pipeline_nurture_prefs('org_md_a', pg_temp.p('Upsell'), 'u_md', '{"early_days": 10, "later_days": 20}');
  PERFORM public.set_crm_pipeline_mode('org_md_a', pg_temp.p('Upsell'), 'u_md', 'nurture');
  -- the switch touches no deal, and until the deals are spread nothing of the pipeline is due, ever
  PERFORM pg_temp.eq((SELECT COUNT(*)::INTEGER FROM public.deals WHERE pipeline_id = pg_temp.p('Upsell') AND next_nurture_at > NOW()), 1, '3 no deal touched');
  PERFORM pg_temp.eq((SELECT COUNT(*)::INTEGER FROM public.claim_crm_due_deals('org_md_a', NOW() + INTERVAL '300 days', 500)), 0, '3 not due before the spread');
  r := public.crm_run_followup_starts(7);
  PERFORM pg_temp.eq((r->>'looked_at')::INTEGER, 7, '3 a batch');
  PERFORM pg_temp.eq((r->>'finished')::BOOLEAN, FALSE, '3 not finished');
  PERFORM pg_temp.eq((SELECT COUNT(*)::INTEGER FROM public.claim_crm_due_deals('org_md_a', NOW() + INTERVAL '300 days', 500)), 0, '3 not due in between');
  n := 0;
  WHILE NOT (r->>'finished')::BOOLEAN AND n < 20 LOOP
    r := public.crm_run_followup_starts(7);
    n := n + 1;
  END LOOP;
  PERFORM pg_temp.eq(n, 7, '3 forty-nine deals in seven batches, then the pass that finds none left');
  PERFORM pg_temp.eq((r->>'waiting')::INTEGER, 0, '3 none waits');
  PERFORM pg_temp.eq((public.crm_run_followup_starts())->>'pipeline_id', NULL::TEXT, '3 nothing left');
  PERFORM pg_temp.eq((SELECT COUNT(*)::INTEGER FROM public.deals WHERE pipeline_id = pg_temp.p('Upsell') AND updated_at > v_updated), 0, '3 updated_at stays');
  SELECT COUNT(*) INTO n FROM public.claim_crm_due_deals('org_md_a', NOW() + INTERVAL '9 days', 500);
  PERFORM pg_temp.eq(n, 0, '3 no draft before the pipeline''s days are over');
  SELECT COUNT(*) INTO n FROM public.deals WHERE pipeline_id = pg_temp.p('Upsell') AND next_nurture_at = NOW() + INTERVAL '10 days';
  PERFORM pg_temp.eq(n, 20, '3 twenty on the first day');
  SELECT COUNT(*) INTO n FROM public.deals WHERE pipeline_id = pg_temp.p('Upsell') AND next_nurture_at = NOW() + INTERVAL '11 days';
  PERFORM pg_temp.eq(n, 20, '3 twenty on the next');
  SELECT COUNT(*) INTO n FROM public.deals WHERE pipeline_id = pg_temp.p('Upsell') AND next_nurture_at = NOW() + INTERVAL '12 days';
  PERFORM pg_temp.eq(n, 8, '3 the rest');
  PERFORM pg_temp.eq((SELECT next_nurture_at FROM public.deals WHERE id = 'd5130000-0000-4000-8000-000000000001'), NOW() + INTERVAL '10 days', '3 the quietest first');
  PERFORM pg_temp.eq((SELECT next_nurture_at FROM public.deals WHERE id = 'd5130000-0000-4000-8000-000000000049'), NOW() + INTERVAL '90 days', '3 a later time stays');
  PERFORM pg_temp.eq((SELECT next_nurture_at FROM public.deals WHERE id = 'd5130000-0000-4000-8000-000000000050'), NOW() - INTERVAL '60 days', '3 a deal switched off is not touched');
  PERFORM pg_temp.eq((SELECT nurture_enabled FROM public.deals WHERE id = 'd5130000-0000-4000-8000-000000000050'), FALSE, '3 and stays off');
  PERFORM pg_temp.eq(COALESCE(current_setting('app.crm_keep_updated_at', TRUE), ''), '', '3 the switch is put back');
  PERFORM pg_temp.eq((SELECT COUNT(*)::INTEGER FROM public.crm_due_nurture_workspaces(NOW() + INTERVAL '10 days') WHERE organization_id = 'org_md_a'), 1, '3 due once they are spread');
  -- the same mode again spreads nothing anew
  UPDATE public.deals SET next_nurture_at = NOW() WHERE id = 'd5130000-0000-4000-8000-000000000002';
  PERFORM public.set_crm_pipeline_mode('org_md_a', pg_temp.p('Upsell'), 'u_md', 'nurture');
  PERFORM pg_temp.eq((SELECT next_nurture_at FROM public.deals WHERE id = 'd5130000-0000-4000-8000-000000000002'), NOW(), '3 the same mode again');
  PERFORM pg_temp.eq((SELECT COUNT(*)::INTEGER FROM public.crm_followup_starts WHERE finished_at IS NULL), 0, '3 no new start');
  -- off while a start is open: the start goes; on again: a new one
  PERFORM public.set_crm_pipeline_mode('org_md_a', pg_temp.p('Upsell'), 'u_md', 'suggest');
  PERFORM public.set_crm_pipeline_mode('org_md_a', pg_temp.p('Upsell'), 'u_md', 'nurture');
  PERFORM public.crm_run_followup_starts(7);
  PERFORM public.set_crm_pipeline_mode('org_md_a', pg_temp.p('Upsell'), 'u_md', 'monitor');
  PERFORM pg_temp.eq((SELECT COUNT(*)::INTEGER FROM public.crm_followup_starts WHERE pipeline_id = pg_temp.p('Upsell')), 0, '3 off: the start goes');
  PERFORM pg_temp.eq((SELECT COUNT(*)::INTEGER FROM public.claim_crm_due_deals('org_md_a', NOW() + INTERVAL '300 days', 500)), 0, '3 monitor: nothing due, ever');
  -- N1: a start done 30 days late counts from its first batch, never from when the switch was turned
  PERFORM public.set_crm_pipeline_mode('org_md_a', pg_temp.p('Upsell'), 'u_md', 'nurture');
  SET LOCAL session_replication_role = replica;
  UPDATE public.deals SET next_nurture_at = NOW() - INTERVAL '60 days' WHERE pipeline_id = pg_temp.p('Upsell');
  SET LOCAL session_replication_role = origin;
  UPDATE public.crm_followup_starts SET started_at = NOW() - INTERVAL '30 days' WHERE pipeline_id = pg_temp.p('Upsell');
  r := public.crm_run_followup_starts(7);
  PERFORM pg_temp.eq((SELECT MIN(next_nurture_at) FROM public.deals WHERE pipeline_id = pg_temp.p('Upsell') AND next_nurture_at > NOW()), NOW() + INTERVAL '10 days', '3 N1 the first day');
  -- and a gap of more than a day between two batches counts again, from the first deal
  UPDATE public.crm_followup_starts SET anchor_at = anchor_at - INTERVAL '30 days', first_at = first_at - INTERVAL '30 days' WHERE pipeline_id = pg_temp.p('Upsell');
  SET LOCAL session_replication_role = replica;
  UPDATE public.deals SET next_nurture_at = next_nurture_at - INTERVAL '30 days' WHERE pipeline_id = pg_temp.p('Upsell');
  SET LOCAL session_replication_role = origin;
  n := 0;
  LOOP
    r := public.crm_run_followup_starts(7);
    n := n + 1;
    EXIT WHEN (r->>'finished')::BOOLEAN OR n > 20;
  END LOOP;
  PERFORM pg_temp.eq((r->>'finished')::BOOLEAN, TRUE, '3 N1 finished');
  PERFORM pg_temp.eq((SELECT COUNT(*)::INTEGER FROM public.claim_crm_due_deals('org_md_a', NOW() + INTERVAL '9 days', 500)), 0, '3 N1 none due before the days are over');
  PERFORM pg_temp.eq((SELECT MAX(c)::INTEGER FROM (SELECT COUNT(*) AS c FROM public.deals WHERE pipeline_id = pg_temp.p('Upsell') AND nurture_enabled GROUP BY next_nurture_at) x) <= 20, TRUE, '3 N1 twenty a day');

  -- N3: a deal the cursor went past (no time, or one before the first day) is done before the start is finished
  PERFORM public.set_crm_pipeline_mode('org_md_a', pg_temp.p('Upsell'), 'u_md', 'suggest');
  PERFORM public.set_crm_pipeline_mode('org_md_a', pg_temp.p('Upsell'), 'u_md', 'nurture');
  FOR n IN 1..7 LOOP r := public.crm_run_followup_starts(7); END LOOP;
  SET LOCAL session_replication_role = replica;
  UPDATE public.deals SET next_nurture_at = NULL WHERE id = 'd5130000-0000-4000-8000-000000000001';
  UPDATE public.deals SET next_nurture_at = NOW() - INTERVAL '1 day' WHERE id = 'd5130000-0000-4000-8000-000000000002';
  SET LOCAL session_replication_role = origin;
  r := public.crm_run_followup_starts(7);
  PERFORM pg_temp.eq((r->>'finished')::BOOLEAN, FALSE, '3 N3 not finished while one is left');
  PERFORM pg_temp.eq((r->>'written')::INTEGER, 2, '3 N3 the two that were left');
  r := public.crm_run_followup_starts(7);
  PERFORM pg_temp.eq((r->>'finished')::BOOLEAN, TRUE, '3 N3 then finished');
  PERFORM pg_temp.eq((SELECT COUNT(*)::INTEGER FROM public.deals WHERE pipeline_id = pg_temp.p('Upsell') AND nurture_enabled
                      AND (next_nurture_at IS NULL OR next_nurture_at < NOW() + INTERVAL '10 days')), 0, '3 N3 none before the first day');

  -- without any new caller: 466's due read does the batches itself, so a pipeline never stays stopped
  PERFORM public.set_crm_pipeline_mode('org_md_a', pg_temp.p('Upsell'), 'u_md', 'engage');
  PERFORM public.set_crm_pipeline_mode('org_md_a', pg_temp.p('Upsell'), 'u_md', 'nurture');
  PERFORM * FROM public.crm_due_nurture_workspaces(NOW());
  PERFORM pg_temp.eq((SELECT COUNT(*)::INTEGER FROM public.crm_followup_starts WHERE finished_at IS NULL), 0, '3 the due read finished the start');
  PERFORM pg_temp.eq((SELECT COUNT(*)::INTEGER FROM public.claim_crm_due_deals('org_md_a', NOW() + INTERVAL '9 days', 500)), 0, '3 and nothing is due early');
  PERFORM pg_temp.eq((SELECT COUNT(*)::INTEGER FROM public.crm_due_nurture_workspaces(NOW() + INTERVAL '300 days') WHERE organization_id = 'org_md_a'), 1, '3 and it is due in time');
  -- a start whose batch fails never blocks the others: it goes to the back, nothing of it is due, and it is tried again
  PERFORM public.set_crm_pipeline_mode('org_md_a', pg_temp.p('Upsell'), 'u_md', 'engage');
  PERFORM public.set_crm_pipeline_mode('org_md_a', pg_temp.p('Upsell'), 'u_md', 'nurture');
  PERFORM public.set_crm_pipeline_mode('org_md_a', pg_temp.p('Told mode'), 'u_md', 'nurture');
  UPDATE public.crm_followup_starts SET started_at = NOW() - INTERVAL '1 hour' WHERE pipeline_id = pg_temp.p('Upsell');
  SET LOCAL session_replication_role = replica;
  UPDATE public.deals SET next_nurture_at = NOW() - INTERVAL '60 days' WHERE pipeline_id = pg_temp.p('Upsell');
  SET LOCAL session_replication_role = origin;
  EXECUTE 'CREATE FUNCTION pg_temp.boom() RETURNS TRIGGER LANGUAGE plpgsql AS $b$ BEGIN RAISE EXCEPTION ''boom''; END $b$';
  EXECUTE FORMAT('CREATE TRIGGER zz_boom BEFORE UPDATE ON public.deals FOR EACH ROW WHEN (OLD.pipeline_id = %L) EXECUTE FUNCTION pg_temp.boom()', pg_temp.p('Upsell'));
  r := public.crm_run_followup_starts();
  PERFORM pg_temp.eq(r->>'pipeline_id', pg_temp.p('Upsell')::TEXT, '3 the oldest first');
  PERFORM pg_temp.eq((r->>'failed')::BOOLEAN, TRUE, '3 it says it failed');
  PERFORM pg_temp.eq((SELECT tried_at IS NOT NULL AND finished_at IS NULL FROM public.crm_followup_starts WHERE pipeline_id = pg_temp.p('Upsell')), TRUE, '3 tried, open');
  PERFORM pg_temp.eq(COALESCE(current_setting('app.crm_keep_updated_at', TRUE), ''), '', '3 the switch is put back after a failure');
  PERFORM * FROM public.crm_due_nurture_workspaces(NOW());
  PERFORM pg_temp.eq((SELECT finished_at IS NOT NULL FROM public.crm_followup_starts WHERE pipeline_id = pg_temp.p('Told mode')), TRUE, '3 the other start is finished');
  PERFORM pg_temp.eq((SELECT COUNT(*)::INTEGER FROM public.claim_crm_due_deals('org_md_a', NOW(), 500)), 0, '3 nothing of the failing one is due');
  DROP TRIGGER zz_boom ON public.deals;
  PERFORM * FROM public.crm_due_nurture_workspaces(NOW());
  PERFORM pg_temp.eq((SELECT COUNT(*)::INTEGER FROM public.crm_followup_starts WHERE finished_at IS NULL), 0, '3 and it is finished once it can be');
  PERFORM public.set_crm_pipeline_mode('org_md_a', pg_temp.p('Upsell'), 'u_md', 'monitor');
  PERFORM pg_temp.refused('SELECT public.crm_run_followup_starts(0)', '22023', 'input_invalid');
  PERFORM pg_temp.refused('SELECT public.crm_run_followup_starts(2001)', '22023', 'input_invalid');
  DELETE FROM public.deals WHERE pipeline_id = pg_temp.p('Upsell');
END $$;

-- 4. Needs attention: one deal per rule, in Sales (nurture) ---------------------------------------------------------------------
INSERT INTO public.contacts (id, organization_id, name) VALUES ('a5130000-0000-4000-8000-000000000001', 'org_md_a', 'Mia Main');
INSERT INTO public.company_contacts (organization_id, company_id, contact_id)
SELECT 'org_md_a', ('c5130000-0000-4000-8000-' || LPAD(n::TEXT, 12, '0'))::UUID, 'a5130000-0000-4000-8000-000000000001' FROM GENERATE_SERIES(1, 12) n;
INSERT INTO public.campaigns (id, organization_id, name) VALUES ('e5130000-0000-4000-8000-000000000001', 'org_md_a', 'Play one');
INSERT INTO public.deals (id, organization_id, company_id, name, stage, owner_user_id, currency, pipeline_id, source_kind, goal,
                          primary_contact_id, created_at, last_activity_at, last_inbound_at, last_outbound_at, stage_updated_at)
SELECT ('d5130000-0000-4000-8000-' || LPAD(n::TEXT, 12, '0'))::UUID, 'org_md_a', ('c5130000-0000-4000-8000-' || LPAD(n::TEXT, 12, '0'))::UUID,
       'Deal ' || n, 'LEAD', CASE WHEN n = 9 THEN 'u_md_2' ELSE 'u_md' END, 'EUR', pg_temp.p('Sales'), 'manual', 'a goal',
       'a5130000-0000-4000-8000-000000000001', NOW() - INTERVAL '100 days', NOW() - MAKE_INTERVAL(hours => n), NOW() - INTERVAL '1 day',
       NOW() - INTERVAL '2 days', NOW() - INTERVAL '1 day'
FROM GENERATE_SERIES(1, 12) n;
UPDATE public.deals SET last_activity_at = NOW() - INTERVAL '1 hour' WHERE id = 'd5130000-0000-4000-8000-000000000001';   -- nothing wrong
UPDATE public.deals SET last_reply_sentiment = ' Negative ', last_activity_at = NOW() - INTERVAL '2 hours' WHERE id = 'd5130000-0000-4000-8000-000000000002';
UPDATE public.deals SET expected_close_date = CURRENT_DATE - 3, last_activity_at = NOW() - INTERVAL '3 hours' WHERE id = 'd5130000-0000-4000-8000-000000000003';
UPDATE public.deals SET last_outbound_at = NOW() - INTERVAL '15 days', last_inbound_at = NOW() - INTERVAL '20 days', last_activity_at = NOW() - INTERVAL '4 hours' WHERE id = 'd5130000-0000-4000-8000-000000000004';
UPDATE public.deals SET last_activity_at = NOW() - INTERVAL '29 days' WHERE id = 'd5130000-0000-4000-8000-000000000005';
UPDATE public.deals SET primary_contact_id = NULL, last_activity_at = NOW() - INTERVAL '6 hours' WHERE id = 'd5130000-0000-4000-8000-000000000006';
UPDATE public.deals SET goal = '  ', last_activity_at = NOW() - INTERVAL '7 hours' WHERE id = 'd5130000-0000-4000-8000-000000000007';
UPDATE public.deals SET goal = NULL, source_campaign_id = 'e5130000-0000-4000-8000-000000000001', last_activity_at = NOW() - INTERVAL '8 hours' WHERE id = 'd5130000-0000-4000-8000-000000000008';   -- the play's goal
UPDATE public.deals SET expected_close_date = CURRENT_DATE - 1, last_activity_at = NOW() - INTERVAL '9 hours' WHERE id = 'd5130000-0000-4000-8000-000000000009';   -- another owner's
UPDATE public.deals SET expected_close_date = CURRENT_DATE - 1, snoozed_until = NOW() + INTERVAL '1 day', last_activity_at = NOW() - INTERVAL '10 hours' WHERE id = 'd5130000-0000-4000-8000-000000000010';   -- snoozed
UPDATE public.deals SET expected_close_date = CURRENT_DATE, last_outbound_at = NOW() - INTERVAL '13 days', last_inbound_at = NULL, last_activity_at = NOW() - INTERVAL '11 hours' WHERE id = 'd5130000-0000-4000-8000-000000000011';   -- not yet: today, 13 days; but no reply ever and 100 days old
UPDATE public.deals SET expected_close_date = CURRENT_DATE - 1, last_activity_at = NOW() - INTERVAL '12 hours' WHERE id = 'd5130000-0000-4000-8000-000000000012';
DO $$
DECLARE
  v_got TEXT;
  r RECORD;
  l RECORD;
  f JSONB;
BEGIN
  PERFORM public.ensure_crm_close_reasons('org_md_a');
  PERFORM public.update_crm_deal('d5130000-0000-4000-8000-000000000012', 'org_md_a', 'u_md', JSONB_BUILD_OBJECT('stage', 'WON',
    'close_reason_code', (SELECT x.code FROM public.close_reasons x WHERE x.organization_id = 'org_md_a' AND x.outcome = 'won'
                          AND x.is_active AND NOT x.is_system ORDER BY x.code LIMIT 1)));

  SELECT STRING_AGG(RIGHT(a.deal_id::TEXT, 2) || ':' || ARRAY_TO_STRING(a.reasons, '+'), ' ' ORDER BY a.n) INTO v_got
  FROM (SELECT x.*, ROW_NUMBER() OVER () AS n FROM public.crm_pipeline_attention('org_md_a', pg_temp.p('Sales'), 'u_md') x) a;
  PERFORM pg_temp.eq(v_got, '05:no_activity 11:health_at_risk 09:close_date_passed 07:goal_empty 06:no_main_person 04:no_reply 03:close_date_passed 02:health_at_risk', '4 the list, quietest first');

  -- the same at_risk as 468, deal by deal
  FOR r IN SELECT d.id FROM public.deals d WHERE d.organization_id = 'org_md_a' AND d.closed_at IS NULL AND d.snoozed_until IS NULL LOOP
    PERFORM pg_temp.eq((SELECT 'health_at_risk' = ANY (a.reasons) FROM public.crm_attention_deals a WHERE a.deal_id = r.id),
                       (SELECT h.state = 'at_risk' FROM public.crm_deal_health('org_md_a', ARRAY[r.id]) h), '4 health of ' || r.id);
  END LOOP;

  -- the facts
  SELECT x.facts INTO f FROM public.crm_pipeline_attention('org_md_a', pg_temp.p('Sales'), 'u_md') x WHERE x.deal_id = 'd5130000-0000-4000-8000-000000000004';
  PERFORM pg_temp.eq((f->>'days_since_we_wrote')::INTEGER, 15, '4 days since we wrote');
  PERFORM pg_temp.eq((f->>'no_reply_days')::INTEGER, 14, '4 the pipeline''s days');
  SELECT x.facts INTO f FROM public.crm_pipeline_attention('org_md_a', pg_temp.p('Sales'), 'u_md') x WHERE x.deal_id = 'd5130000-0000-4000-8000-000000000003';
  PERFORM pg_temp.eq((f->>'days_past_close')::INTEGER, 3, '4 days past the date');
  SELECT x.facts INTO f FROM public.crm_pipeline_attention('org_md_a', pg_temp.p('Sales'), 'u_md') x WHERE x.deal_id = 'd5130000-0000-4000-8000-000000000002';
  PERFORM pg_temp.eq(f->'health'->'reasons', '["last_reply_negative"]'::JSONB, '4 the health facts');

  -- the pipeline's own days
  PERFORM public.set_crm_pipeline_nurture_prefs('org_md_a', pg_temp.p('Sales'), 'u_md', '{"early_days": 20, "later_days": 40}');
  PERFORM pg_temp.eq((SELECT COUNT(*)::INTEGER FROM public.crm_pipeline_attention('org_md_a', pg_temp.p('Sales'), 'u_md') x WHERE x.reasons && ARRAY['no_reply', 'no_activity']), 0, '4 longer days, nothing due');
  PERFORM public.set_crm_pipeline_nurture_prefs('org_md_a', pg_temp.p('Sales'), 'u_md', '{"early_days": 14, "later_days": 28}');

  -- one reason, one owner
  PERFORM pg_temp.eq((SELECT COUNT(*)::INTEGER FROM public.crm_pipeline_attention('org_md_a', pg_temp.p('Sales'), 'u_md', NULL, 'close_date_passed')), 2, '4 one reason');
  PERFORM pg_temp.eq((SELECT STRING_AGG(RIGHT(x.deal_id::TEXT, 2), ',') FROM public.crm_pipeline_attention('org_md_a', pg_temp.p('Sales'), 'u_md_2', 'u_md_2') x), '09', '4 a member sees their own');

  -- pages
  v_got := '';
  SELECT * INTO l FROM public.crm_pipeline_attention('org_md_a', pg_temp.p('Sales'), 'u_md', NULL, NULL, NULL, NULL, 1);
  WHILE l.deal_id IS NOT NULL LOOP
    v_got := v_got || RIGHT(l.deal_id::TEXT, 2) || ' ';
    SELECT * INTO l FROM public.crm_pipeline_attention('org_md_a', pg_temp.p('Sales'), 'u_md', NULL, NULL, l.last_activity_at, l.deal_id, 1);
  END LOOP;
  PERFORM pg_temp.eq(v_got, '05 11 09 07 06 04 03 02 ', '4 page by page');

  -- the counts
  PERFORM pg_temp.eq((SELECT deal_count FROM public.crm_attention_counts('org_md_a', 'u_md') WHERE pipeline_id = pg_temp.p('Sales')), 8, '4 the count');
  PERFORM pg_temp.eq((SELECT deal_count FROM public.crm_attention_counts('org_md_a', 'u_md_2', 'u_md_2') WHERE pipeline_id = pg_temp.p('Sales')), 1, '4 a member''s count');
  PERFORM pg_temp.eq((SELECT COUNT(*)::INTEGER FROM public.crm_attention_counts('org_md_a', 'u_md') WHERE pipeline_id = pg_temp.p('Pulled')), 0, '4 no row on monitor');
  PERFORM pg_temp.eq((SELECT COUNT(*)::INTEGER FROM public.crm_attention_counts('org_md_b', 'u_md_out') WHERE deal_count > 0), 0, '4 another workspace');
  PERFORM pg_temp.eq((SELECT COUNT(*)::INTEGER FROM public.crm_attention_counts('org_md_a', 'u_md', NULL, pg_temp.p('Sales'))), 1, '4 one pipeline');

  -- set aside for a week, one person only
  PERFORM pg_temp.eq(public.dismiss_crm_attention('org_md_a', 'd5130000-0000-4000-8000-000000000005', 'u_md'), NOW() + INTERVAL '7 days', '4 a week');
  PERFORM public.dismiss_crm_attention('org_md_a', 'd5130000-0000-4000-8000-000000000005', 'u_md');
  PERFORM pg_temp.eq((SELECT deal_count FROM public.crm_attention_counts('org_md_a', 'u_md') WHERE pipeline_id = pg_temp.p('Sales')), 7, '4 gone for the person');
  PERFORM pg_temp.eq((SELECT deal_count FROM public.crm_attention_counts('org_md_a', 'u_md_2') WHERE pipeline_id = pg_temp.p('Sales')), 8, '4 not for the other');
  PERFORM pg_temp.eq((SELECT COUNT(*)::INTEGER FROM public.crm_pipeline_attention('org_md_a', pg_temp.p('Sales'), 'u_md')), 7, '4 gone from the list');
  UPDATE public.crm_attention_dismissals SET dismissed_until = NOW() - INTERVAL '1 minute';
  PERFORM pg_temp.eq((SELECT COUNT(*)::INTEGER FROM public.crm_pipeline_attention('org_md_a', pg_temp.p('Sales'), 'u_md')), 8, '4 back after a week');
  PERFORM public.dismiss_crm_attention('org_md_a', 'd5130000-0000-4000-8000-000000000004', 'u_md');
  PERFORM pg_temp.eq((SELECT COUNT(*)::INTEGER FROM public.crm_attention_dismissals), 1, '4 the old mark is cleared');
  PERFORM pg_temp.eq(public.dismiss_crm_attention('org_md_a', 'd5130000-0000-4000-8000-000000000004', 'u_md', FALSE, TRUE), NULL::TIMESTAMPTZ, '4 undo');
  PERFORM pg_temp.eq((SELECT COUNT(*)::INTEGER FROM public.crm_attention_dismissals), 0, '4 undone');
  PERFORM pg_temp.refused('SELECT public.dismiss_crm_attention(''org_md_a'', ''d5130000-0000-4000-8000-000000000004'', ''u_md_out'')', '23514', 'person_required');
  PERFORM pg_temp.refused('SELECT public.dismiss_crm_attention(''org_md_b'', ''d5130000-0000-4000-8000-000000000004'', ''u_md_out'')', 'P0002', 'deal_not_found');
  PERFORM pg_temp.refused('SELECT public.dismiss_crm_attention(''org_md_a'', ''d5130000-0000-4000-8000-000000000004'', ''u_md_2'', TRUE)', 'P0002', 'deal_not_found');
  -- fail closed: without p_only_own, or with NULL, another owner's deal is hidden
  PERFORM pg_temp.refused('SELECT public.dismiss_crm_attention(''org_md_a'', ''d5130000-0000-4000-8000-000000000004'', ''u_md_2'')', 'P0002', 'deal_not_found');
  PERFORM pg_temp.refused('SELECT public.dismiss_crm_attention(''org_md_a'', ''d5130000-0000-4000-8000-000000000004'', ''u_md_2'', NULL)', 'P0002', 'deal_not_found');
  PERFORM public.dismiss_crm_attention('org_md_a', 'd5130000-0000-4000-8000-000000000004', 'u_md_2', FALSE);

  -- the mode decides: suggest lists but never asks for a goal, monitor lists nothing
  PERFORM public.set_crm_pipeline_mode('org_md_a', pg_temp.p('Sales'), 'u_md', 'suggest');
  PERFORM pg_temp.eq((SELECT deal_count FROM public.crm_attention_counts('org_md_a', 'u_md') WHERE pipeline_id = pg_temp.p('Sales')), 7, '4 suggest: no goal rule');
  PERFORM public.set_crm_pipeline_mode('org_md_a', pg_temp.p('Sales'), 'u_md', 'monitor');
  PERFORM pg_temp.eq((SELECT COUNT(*)::INTEGER FROM public.crm_attention_counts('org_md_a', 'u_md') WHERE pipeline_id = pg_temp.p('Sales')), 0, '4 monitor');
  PERFORM pg_temp.eq((SELECT COUNT(*)::INTEGER FROM public.crm_pipeline_attention('org_md_a', pg_temp.p('Sales'), 'u_md')), 0, '4 monitor lists nothing');

  PERFORM pg_temp.refused(FORMAT('SELECT * FROM public.crm_pipeline_attention(%L, %L, %L)', 'org_md_b', pg_temp.p('Sales'), 'u_md_out'), 'P0002', 'pipeline_not_found');
  PERFORM pg_temp.refused(FORMAT('SELECT * FROM public.crm_pipeline_attention(%L, %L, %L, NULL, %L)', 'org_md_a', pg_temp.p('Sales'), 'u_md', 'odd'), '22023', 'input_invalid');
  PERFORM pg_temp.refused(FORMAT('SELECT * FROM public.crm_pipeline_attention(%L, %L, %L, NULL, NULL, NULL, NULL, 101)', 'org_md_a', pg_temp.p('Sales'), 'u_md'), '22023', 'input_invalid');
  PERFORM pg_temp.refused(FORMAT('SELECT * FROM public.crm_pipeline_attention(%L, %L, NULL)', 'org_md_a', pg_temp.p('Sales')), '22023', 'input_invalid');
END $$;

-- 5. Rights ------------------------------------------------------------------------------------------------------------------
DO $$
DECLARE
  f TEXT;
BEGIN
  FOREACH f IN ARRAY ARRAY['public.set_crm_pipeline_mode(text,uuid,text,text)',
    'public.crm_pipeline_attention(text,uuid,text,text,text,timestamptz,uuid,integer)',
    'public.crm_run_followup_starts(integer,timestamptz)', 'public.crm_attention_counts(text,text,text,uuid)', 'public.dismiss_crm_attention(text,uuid,text,boolean,boolean)'] LOOP
    IF HAS_FUNCTION_PRIVILEGE('anon', f, 'EXECUTE') OR HAS_FUNCTION_PRIVILEGE('authenticated', f, 'EXECUTE')
       OR NOT HAS_FUNCTION_PRIVILEGE('service_role', f, 'EXECUTE') THEN
      RAISE EXCEPTION 'rights of %', f;
    END IF;
  END LOOP;
  IF HAS_TABLE_PRIVILEGE('anon', 'public.crm_attention_deals', 'SELECT') OR HAS_TABLE_PRIVILEGE('authenticated', 'public.crm_attention_deals', 'SELECT')
     OR HAS_TABLE_PRIVILEGE('authenticated', 'public.crm_attention_dismissals', 'SELECT')
     OR HAS_TABLE_PRIVILEGE('authenticated', 'public.crm_followup_starts', 'SELECT') THEN
    RAISE EXCEPTION 'rights of the view or the table';
  END IF;
END $$;

ROLLBACK;
