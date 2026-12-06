-- Disposable database only, after 480 to 483, 486, 467, 473, 501, 502 and 503. Rolled back.
-- docs/CONTRACT_CRM.md 9.6 (503, P1's S7 to S12 and crm_sync_company_customers): pipelines, stages, offers, labels,
-- deals (create, update, close, reopen, owner, people, labels, skips), lines, customers; quiet; no outbox row; the
-- sweep leaves pulled records alone; a second workspace never reached.
BEGIN;
SET LOCAL TIME ZONE 'UTC';
INSERT INTO organization(id) VALUES ('crm-pd3-a'), ('crm-pd3-b'), ('crm-pd3-c') ON CONFLICT DO NOTHING;
INSERT INTO "user"(id, email) VALUES ('pd3-u1', 'ada@example.com'), ('pd3-u2', 'bea@example.com'), ('pd3-out', 'out@example.com')
ON CONFLICT DO NOTHING;
INSERT INTO user_organizations(user_id, organization_id, role) VALUES
  ('pd3-u1', 'crm-pd3-a', 'org:admin'), ('pd3-u2', 'crm-pd3-a', 'org:member'), ('pd3-out', 'crm-pd3-b', 'org:admin');

-- Stand-ins for the triggers of 352 and 353 (tasks and bells): which fired, and whether the bells were off.
CREATE TEMP TABLE pd3_fired (what text, deal_id uuid, quiet text);
CREATE FUNCTION pg_temp.pd3_fire() RETURNS trigger LANGUAGE plpgsql AS $$
BEGIN
  IF TG_NAME = 'zz_pd3_close' AND NOT (NEW.closed_at IS NOT NULL AND OLD.closed_at IS NULL) THEN RETURN NEW; END IF;
  IF TG_NAME = 'zz_pd3_owner' AND NEW.owner_user_id IS NOT DISTINCT FROM OLD.owner_user_id THEN RETURN NEW; END IF;
  INSERT INTO pd3_fired VALUES (TG_NAME, NEW.id, current_setting('app.crm_suppress_notifications', true));
  RETURN NEW;
END $$;
CREATE TRIGGER zz_pd3_close AFTER UPDATE OF closed_at ON deals FOR EACH ROW EXECUTE FUNCTION pg_temp.pd3_fire();
CREATE TRIGGER zz_pd3_owner AFTER UPDATE OF owner_user_id ON deals FOR EACH ROW EXECUTE FUNCTION pg_temp.pd3_fire();
CREATE TRIGGER zz_pd3_bell AFTER INSERT OR UPDATE OF owner_user_id, stage ON deals FOR EACH ROW EXECUTE FUNCTION pg_temp.pd3_fire();
-- the stage database's companies trigger (full_schema: update_companies_updated_at)
CREATE FUNCTION pg_temp.pd3_touch() RETURNS trigger LANGUAGE plpgsql AS $$ BEGIN NEW.updated_at := now(); RETURN NEW; END $$;
CREATE TRIGGER zz_pd3_touch BEFORE UPDATE ON companies FOR EACH ROW EXECUTE FUNCTION pg_temp.pd3_touch();

DO $$
DECLARE
  a text := 'crm-pd3-a'; b text := 'crm-pd3-b';
  c crm_connections; cb crm_connections; hs crm_connections; v_run uuid; v_runb uuid;
  r record; n integer; v jsonb; def uuid; p1 uuid; p2 uuid; p3 uuid; s1 uuid; s2 uuid; s3 uuid; sb uuid;
  o1 uuid; o2 uuid; ob uuid; l1 uuid; l2 uuid; own uuid; lb uuid;
  co1 uuid; co2 uuid; co3 uuid; co4 uuid; cob uuid; ct1 uuid; ct2 uuid; ct3 uuid;
  d1 uuid; d2 uuid; d3 uuid; d4 uuid; d5 uuid; db uuid; d deals; t timestamptz; rec deal_records; nm text; base jsonb;
BEGIN
  c := crm_connect(a, 'pipedrive', '8001', 'api_token', '{}', 'pd3-u1');
  cb := crm_connect(b, 'pipedrive', '8002', 'api_token', '{}', NULL);
  UPDATE crm_connections SET status = 'active' WHERE id IN (c.id, cb.id);
  INSERT INTO crm_sync_runs (organization_id, connection_id, mode, objects) VALUES (a, c.id, 'first_import', ARRAY['deal']) RETURNING id INTO v_run;
  INSERT INTO crm_sync_runs (organization_id, connection_id, mode, objects) VALUES (b, cb.id, 'first_import', ARRAY['deal']) RETURNING id INTO v_runb;

  -- S7 pipelines -----------------------------------------------------------------------------------------------------
  SELECT jsonb_object_agg(x.key, to_jsonb(x)) INTO v FROM crm_sync_pipelines(a, '[
    {"key":"1","name":"Sales","sort_order":1,"active":true},
    {"key":"2","name":"Partners","sort_order":2,"active":false},
    {"key":"3","name":"sales","sort_order":3,"active":true},
    {"key":"4","name":"  ","sort_order":4,"active":true}]') x;
  def := ensure_crm_default_pipeline(a);
  p1 := (v->'1'->>'pipeline_id')::uuid; p2 := (v->'2'->>'pipeline_id')::uuid; p3 := (v->'3'->>'pipeline_id')::uuid;
  IF v->'1'->>'name_used' <> 'Sales (Pipedrive)' OR NOT (v->'1'->>'created')::boolean THEN RAISE EXCEPTION 'pipeline 1: %', v->'1'; END IF;
  IF v->'3'->>'name_used' <> 'sales (Pipedrive 2)' OR p3 = p1 THEN RAISE EXCEPTION 'pipeline 3: %', v->'3'; END IF;
  IF v->'4'->>'skip_reason' <> 'no_name' OR v->'4'->>'pipeline_id' IS NOT NULL THEN RAISE EXCEPTION 'pipeline 4: %', v->'4'; END IF;
  IF p1 = def OR EXISTS (SELECT 1 FROM pipelines WHERE id IN (p1, p2) AND (source <> 'crm_sync' OR followups_enabled OR is_default OR kind <> 'new_business')) THEN
    RAISE EXCEPTION 'a pulled pipeline has the wrong shape';
  END IF;
  SELECT state INTO nm FROM pipelines WHERE id = p2;
  IF nm <> 'closed_to_new' THEN RAISE EXCEPTION 'an inactive remote pipeline: %', nm; END IF;
  -- a pull that stopped before its links: the empty pipeline is taken again; linked, a new one is made
  SELECT x.pipeline_id, x.created INTO r FROM crm_sync_pipelines(a, '[{"key":"2","name":"Partners","active":false}]') x;
  IF r.pipeline_id <> p2 OR r.created THEN RAISE EXCEPTION 'the left-over pipeline was not taken'; END IF;
  INSERT INTO crm_external_ids (organization_id, connection_id, object, sellton_id, remote_id) VALUES
    (a, c.id, 'pipeline', p1, '1'), (a, c.id, 'pipeline', p2, '2'), (a, c.id, 'pipeline', p3, '3');
  SELECT x.pipeline_id, x.created, x.name_used INTO r FROM crm_sync_pipelines(a, '[{"key":"9","name":"Partners","active":true}]') x;
  IF NOT r.created OR r.name_used <> 'Partners (Pipedrive)' THEN RAISE EXCEPTION 'a linked pipeline was taken: %', r; END IF;
  -- the words come from the connection's provider (503 alone: initcap; 505: the display name), or a plain number
  hs := crm_connect(a, 'hubspot', '9001', 'oauth', '{}', 'pd3-u1');
  SELECT x.name_used INTO nm FROM crm_sync_pipelines(a, '[{"key":"5","name":"Partners"}]', hs.id) x;
  IF lower(nm) <> 'partners (hubspot)' THEN RAISE EXCEPTION 'another provider''s word: %', nm; END IF;
  SELECT x.name_used INTO nm FROM crm_sync_pipelines(a, '[{"key":"6","name":"Sales"}]') x;
  IF nm <> 'Sales (2)' THEN RAISE EXCEPTION 'two open connections and none named: %', nm; END IF;
  SELECT x.name_used INTO nm FROM crm_sync_pipelines(a, jsonb_build_array(jsonb_build_object('key', '7', 'name', repeat('x', 90))), c.id) x;
  SELECT x.name_used INTO nm FROM crm_sync_pipelines(a, jsonb_build_array(jsonb_build_object('key', '8', 'name', repeat('x', 90)),
                                                                        jsonb_build_object('key', '9', 'name', repeat('x', 90))), c.id) x WHERE x.key = '9';
  IF length(nm) <> 80 OR nm NOT LIKE '%x (Pipedrive)' THEN RAISE EXCEPTION 'a long name: %', nm; END IF;
  BEGIN
    PERFORM crm_sync_pipelines(b, '[]', c.id);
    RAISE EXCEPTION 'workspace b named a''s connection';
  EXCEPTION WHEN no_data_found THEN NULL;
  END;
  PERFORM crm_disconnect(a, hs.id, NULL);
  SELECT x.pipeline_id INTO sb FROM crm_sync_pipelines(b, '[{"key":"1","name":"Only b","active":true}]') x;

  -- S8 stages --------------------------------------------------------------------------------------------------------
  SELECT jsonb_object_agg(x.key, to_jsonb(x)) INTO v FROM crm_sync_pipeline_stages(a, jsonb_build_array(
    jsonb_build_object('key', '11', 'pipeline_id', p1, 'stage_id', NULL, 'name', 'Qualified', 'position', 0, 'meaning', 'lead', 'probability', 15),
    jsonb_build_object('key', '12', 'pipeline_id', p1, 'stage_id', NULL, 'name', 'Demo', 'position', 1, 'meaning', 'presentation', 'probability', NULL),
    jsonb_build_object('key', '13', 'pipeline_id', p2, 'stage_id', NULL, 'name', 'New', 'position', 0, 'meaning', 'lead', 'probability', 10),
    jsonb_build_object('key', '14', 'pipeline_id', p1, 'stage_id', NULL, 'name', 'Bad', 'position', 5, 'meaning', 'nonsense', 'probability', 10),
    jsonb_build_object('key', '15', 'pipeline_id', sb, 'stage_id', NULL, 'name', 'Theirs', 'position', 0, 'meaning', 'lead', 'probability', 10))) x;
  s1 := (v->'11'->>'stage_id')::uuid; s2 := (v->'12'->>'stage_id')::uuid; s3 := (v->'13'->>'stage_id')::uuid;
  IF (SELECT probability FROM pipeline_stages WHERE id = s2) <> 50 OR (SELECT probability FROM pipeline_stages WHERE id = s1) <> 15 THEN
    RAISE EXCEPTION 'stage probabilities';
  END IF;
  IF v->'14'->>'skip_reason' NOT LIKE 'refused:23514%' OR v->'15'->>'skip_reason' <> 'pipeline_not_found' THEN RAISE EXCEPTION 'stage refusals: %', v; END IF;
  -- taken again before its links (no duplicate)
  SELECT x.stage_id, x.created INTO r FROM crm_sync_pipeline_stages(a, jsonb_build_array(
    jsonb_build_object('key', '11', 'pipeline_id', p1, 'name', 'Qualified', 'position', 0, 'meaning', 'lead', 'probability', 15))) x;
  IF r.stage_id <> s1 OR r.created THEN RAISE EXCEPTION 'the left-over stage was not taken'; END IF;
  INSERT INTO crm_external_ids (organization_id, connection_id, object, sellton_id, remote_id) VALUES
    (a, c.id, 'stage', s1, '11'), (a, c.id, 'stage', s2, '12'), (a, c.id, 'stage', s3, '13');
  -- the customer's meaning and probability stay; positions swap; a stage of another pipeline is refused
  UPDATE pipeline_stages SET meaning = 'negotiation', probability = 66 WHERE id = s2;
  INSERT INTO pipeline_stages (organization_id, pipeline_id, name, meaning, position, probability) VALUES (a, p1, 'Ours', 'agreement', 2, 90) RETURNING id INTO own;
  SELECT jsonb_object_agg(x.key, to_jsonb(x)) INTO v FROM crm_sync_pipeline_stages(a, jsonb_build_array(
    jsonb_build_object('key', '11', 'pipeline_id', p1, 'stage_id', s1, 'name', 'Qualified 2', 'position', 1, 'meaning', 'agreement', 'probability', 1),
    jsonb_build_object('key', '12', 'pipeline_id', p1, 'stage_id', s2, 'name', 'Demo', 'position', 0, 'meaning', 'lead', 'probability', 1),
    jsonb_build_object('key', '16', 'pipeline_id', p2, 'stage_id', s1, 'name', 'x', 'position', 3, 'meaning', 'lead', 'probability', 1))) x;
  IF v->'16'->>'skip_reason' <> 'stage_other_pipeline' OR (v->'11'->>'created')::boolean THEN RAISE EXCEPTION 'linked stages: %', v; END IF;
  SELECT string_agg(name || ':' || meaning || ':' || probability, ',' ORDER BY position) INTO nm FROM pipeline_stages WHERE pipeline_id = p1;
  IF nm <> 'Demo:negotiation:66,Qualified 2:lead:15,Ours:agreement:90' THEN RAISE EXCEPTION 'stages after the swap: %', nm; END IF;
  -- a given position held by a stage the remote does not know: numbered again, the remote's stage first
  PERFORM crm_sync_pipeline_stages(a, jsonb_build_array(
    jsonb_build_object('key', '12', 'pipeline_id', p1, 'stage_id', s2, 'name', 'Demo', 'position', 2, 'meaning', 'lead', 'probability', 1)));
  SET CONSTRAINTS ALL IMMEDIATE;
  SET CONSTRAINTS ALL DEFERRED;
  SELECT string_agg(name || position, ',' ORDER BY position) INTO nm FROM pipeline_stages WHERE pipeline_id = p1;
  IF nm <> 'Qualified 20,Demo1,Ours2' THEN RAISE EXCEPTION 'numbered again: %', nm; END IF;
  UPDATE pipeline_stages SET meaning = 'presentation', probability = 50 WHERE id = s2;

  -- S9 offers, S10 labels --------------------------------------------------------------------------------------------
  INSERT INTO offers (organization_id, name, price, currency) VALUES (a, 'Seat', 15, 'USD') RETURNING id INTO own;
  SELECT jsonb_object_agg(x.key, to_jsonb(x)) INTO v FROM crm_sync_offers(a, jsonb_build_array(
    jsonb_build_object('key', '21', 'name', 'seat', 'price', '99', 'currency', 'EUR', 'is_active', true),
    jsonb_build_object('key', '22', 'name', 'Setup', 'price', '200.50', 'currency', 'eur', 'is_active', true),
    jsonb_build_object('key', '23', 'name', 'Free', 'price', NULL, 'currency', 'EUR', 'is_active', false),
    jsonb_build_object('key', '24', 'name', 'No currency', 'price', '3', 'currency', NULL, 'is_active', true),
    jsonb_build_object('key', '25', 'offer_id', gen_random_uuid(), 'name', 'Gone', 'price', NULL))) x;
  o1 := (v->'22'->>'offer_id')::uuid; o2 := (v->'23'->>'offer_id')::uuid;
  IF (v->'21'->>'offer_id')::uuid <> own OR (v->'21'->>'created')::boolean OR (SELECT price FROM offers WHERE id = own) <> 15 THEN RAISE EXCEPTION 'offer by name: %', v->'21'; END IF;
  IF NOT EXISTS (SELECT 1 FROM offers WHERE id = o1 AND price = 200.50 AND currency = 'EUR' AND source = 'crm_sync') THEN RAISE EXCEPTION 'offer 22'; END IF;
  IF NOT EXISTS (SELECT 1 FROM offers WHERE id = o2 AND price IS NULL AND currency IS NULL AND NOT is_active) THEN RAISE EXCEPTION 'offer 23'; END IF;
  IF v->'24'->>'skip_reason' NOT LIKE 'refused:23514%' OR v->'25'->>'skip_reason' <> 'offer_not_found' THEN RAISE EXCEPTION 'offer refusals: %', v; END IF;
  PERFORM crm_sync_offers(a, jsonb_build_array(jsonb_build_object('key', '22', 'offer_id', o1, 'name', 'Renamed there', 'price', '210', 'currency', 'USD', 'is_active', false)));
  IF NOT EXISTS (SELECT 1 FROM offers WHERE id = o1 AND name = 'Setup' AND price = 210 AND currency = 'USD' AND NOT is_active) THEN RAISE EXCEPTION 'linked offer'; END IF;
  SELECT x.offer_id INTO ob FROM crm_sync_offers(b, '[{"key":"1","name":"Setup","price":"1","currency":"USD"}]') x;
  IF ob = o1 THEN RAISE EXCEPTION 'an offer of another workspace was matched'; END IF;

  SELECT jsonb_object_agg(x.key, to_jsonb(x)) INTO v FROM crm_sync_deal_labels(a, '[
    {"key":"deal:1","name":"Hot","color":"#FF0000"},{"key":"deal:2","name":"Cold","color":"green"},{"key":"deal:3","name":"hot"}]') x;
  l1 := (v->'deal:1'->>'label_id')::uuid; l2 := (v->'deal:2'->>'label_id')::uuid;
  IF (v->'deal:3'->>'label_id')::uuid <> l1 OR (v->'deal:3'->>'created')::boolean THEN RAISE EXCEPTION 'labels: %', v; END IF;
  IF NOT EXISTS (SELECT 1 FROM deal_labels WHERE id = l1 AND color = '#ff0000' AND source = 'crm_sync')
     OR (SELECT color FROM deal_labels WHERE id = l2) IS NOT NULL THEN RAISE EXCEPTION 'label colours'; END IF;
  SELECT x.label_id INTO lb FROM crm_sync_deal_labels(b, '[{"key":"deal:1","name":"Hot"}]') x;

  -- S11 deals --------------------------------------------------------------------------------------------------------
  INSERT INTO companies (organization_id, name) VALUES (a, 'Acme Pull') RETURNING id INTO co1;
  INSERT INTO companies (organization_id, name) VALUES (a, 'Beta Pull') RETURNING id INTO co2;
  INSERT INTO companies (organization_id, name) VALUES (a, 'Gamma Pull') RETURNING id INTO co3;
  INSERT INTO companies (organization_id, name) VALUES (a, 'Delta Pull') RETURNING id INTO co4;
  INSERT INTO companies (organization_id, name) VALUES (b, 'Theirs') RETURNING id INTO cob;
  INSERT INTO contacts (organization_id, name, email) VALUES (a, 'Ann', 'ann@example.com') RETURNING id INTO ct1;
  INSERT INTO contacts (organization_id, name, email) VALUES (a, 'Bo', 'bo@example.com') RETURNING id INTO ct2;
  INSERT INTO contacts (organization_id, name, email) VALUES (a, 'Cy elsewhere', 'cy@example.com') RETURNING id INTO ct3;
  INSERT INTO company_contacts (organization_id, company_id, contact_id) VALUES (a, co1, ct1), (a, co1, ct2);
  INSERT INTO crm_external_ids (organization_id, connection_id, object, sellton_id, remote_id, created_at, last_pulled_at)
  VALUES (a, c.id, 'company', co1, 'o-1', now() - interval '2 hours', now() - interval '2 hours'),
         (a, c.id, 'company', co2, 'o-2', now() - interval '2 hours', now() - interval '2 hours');
  UPDATE companies SET updated_at = now() - interval '3 hours' WHERE id IN (co1, co2, co3, co4);
  ALTER TABLE companies DISABLE TRIGGER zz_pd3_touch;
  UPDATE companies SET updated_at = now() - interval '3 hours' WHERE id IN (co1, co2, co3, co4);
  ALTER TABLE companies ENABLE TRIGGER zz_pd3_touch;

  SELECT jsonb_object_agg(x.key, to_jsonb(x)) INTO v FROM crm_sync_deals(a, c.id, v_run, jsonb_build_array(
    jsonb_build_object('key', 'd1', 'company_id', co1, 'contact_ids', jsonb_build_array(ct3, ct1, ct2), 'pipeline_id', p1, 'pipeline_stage_id', s2,
      'status', 'open', 'name', 'Acme deal', 'amount', '1000.50', 'currency', 'eur', 'owner_user_id', 'pd3-u1', 'write_owner', true,
      'expected_close_date', '2027-01-31', 'created_at', '2026-10-01T10:00:00Z', 'label_ids', jsonb_build_array(l1, lb)),
    jsonb_build_object('key', 'd2', 'company_id', co2, 'contact_ids', '[]'::jsonb, 'pipeline_id', p2, 'pipeline_stage_id', s3,
      'status', 'won', 'name', NULL, 'amount', NULL, 'currency', NULL, 'owner_user_id', 'pd3-out', 'write_owner', true,
      'created_at', '2026-01-01T10:00:00Z', 'closed_at', '2026-03-01T12:00:00Z'),
    jsonb_build_object('key', 'd3', 'company_id', co1, 'pipeline_id', p1, 'pipeline_stage_id', NULL, 'status', 'lost', 'amount', '5', 'currency', 'USD',
      'closed_at', '2026-02-01T12:00:00Z', 'close_reason_code', 'price', 'close_reason_text', 'Price'),
    jsonb_build_object('key', 'd4', 'company_id', co3, 'pipeline_id', p1, 'pipeline_stage_id', s1, 'status', 'lost',
      'close_reason_code', 'crm_reason', 'close_reason_text', 'Board said no'),
    jsonb_build_object('key', 'x1', 'company_id', cob, 'pipeline_id', p1, 'status', 'open'),
    jsonb_build_object('key', 'x2', 'company_id', co3, 'pipeline_id', sb, 'status', 'open'),
    jsonb_build_object('key', 'x3', 'company_id', co3, 'pipeline_id', p1, 'pipeline_stage_id', s3, 'status', 'open'),
    jsonb_build_object('key', 'x4', 'company_id', co3, 'pipeline_id', p1, 'status', 'deleted'),
    jsonb_build_object('key', 'x5', 'company_id', co3, 'pipeline_id', p1, 'status', 'open', 'currency', 'EURO'),
    jsonb_build_object('key', 'x6', 'company_id', co3, 'pipeline_id', p1, 'status', 'open', 'amount', '-1'),
    jsonb_build_object('key', 'x7', 'company_id', co3, 'pipeline_id', p1, 'status', 'open', 'amount', 'abc'),
    jsonb_build_object('key', 'x8', 'company_id', 'no-uuid', 'pipeline_id', p1, 'status', 'open'),
    jsonb_build_object('key', 'x9', 'company_id', co1, 'pipeline_id', p1, 'pipeline_stage_id', s1, 'status', 'open'),
    jsonb_build_object('key', 'xa', 'deal_id', gen_random_uuid(), 'company_id', co3, 'pipeline_id', p1, 'status', 'open'))) x;
  d1 := (v->'d1'->>'deal_id')::uuid; d2 := (v->'d2'->>'deal_id')::uuid; d3 := (v->'d3'->>'deal_id')::uuid; d4 := (v->'d4'->>'deal_id')::uuid;
  SELECT string_agg(x.key || '=' || (x.value->>'skip_reason'), ',' ORDER BY x.key) INTO nm FROM jsonb_each(v) x WHERE x.key LIKE 'x%' AND x.key <> 'x8';
  IF nm <> 'x1=company_not_found,x2=pipeline_not_found,x3=stage_not_in_pipeline,x4=bad_status,x5=bad_currency,x6=bad_amount,x7=bad_amount,x9=open_deal_in_pipeline,xa=deal_not_found' THEN
    RAISE EXCEPTION 'skips: %', nm;
  END IF;
  IF v->'x8'->>'skip_reason' NOT LIKE 'refused:22P02%' OR (v->'x9'->>'existing_deal_id')::uuid <> d1 THEN RAISE EXCEPTION 'x8 x9: % %', v->'x8', v->'x9'; END IF;
  IF NOT (v->'d1'->>'created')::boolean OR (v->'d1'->>'updated')::boolean THEN RAISE EXCEPTION 'd1 answer: %', v->'d1'; END IF;

  SELECT * INTO d FROM deals WHERE id = d1;
  IF d.stage <> 'PRESENTATION' OR d.pipeline_stage_id <> s2 OR d.pipeline_id <> p1 OR d.source_kind <> 'crm_sync' OR d.nurture_enabled OR d.amount <> 1000.50
     OR d.currency <> 'EUR' OR d.owner_user_id <> 'pd3-u1' OR d.expected_close_date <> '2027-01-31' OR d.created_at <> '2026-10-01T10:00:00Z'
     OR d.primary_contact_id <> ct1 OR d.name <> 'Acme deal' OR d.closed_by IS NOT NULL THEN RAISE EXCEPTION 'd1: %', to_jsonb(d); END IF;
  SELECT count(*) INTO n FROM deal_people WHERE deal_id = d1 AND added_by = 'crm_sync';
  IF n <> 3 THEN RAISE EXCEPTION 'd1 people: %', n; END IF;
  SELECT count(*) INTO n FROM deal_label_links WHERE deal_id = d1;
  IF n <> 1 THEN RAISE EXCEPTION 'd1 labels (b''s label must not pass): %', n; END IF;
  SELECT * INTO d FROM deals WHERE id = d2;
  IF d.stage <> 'WON' OR d.closed_at <> '2026-03-01T12:00:00Z' OR d.closed_by <> 'crm_sync' OR d.owner_user_id IS DISTINCT FROM 'pd3-u1' OR d.name <> 'Beta Pull'
     OR d.pipeline_stage_id <> s3 OR d.currency <> 'USD' THEN RAISE EXCEPTION 'd2: %', to_jsonb(d); END IF;
  IF NOT EXISTS (SELECT 1 FROM companies WHERE id = co2 AND is_customer AND customer_source = 'crm_sync' AND customer_since = '2026-03-01') THEN RAISE EXCEPTION 'd2 did not make a customer'; END IF;
  SELECT * INTO d FROM deals WHERE id = d3;
  IF d.close_reason_code <> 'price' OR d.close_reason_id IS NULL OR d.close_reason_text <> 'Price' THEN RAISE EXCEPTION 'd3: %', to_jsonb(d); END IF;
  SELECT * INTO d FROM deals WHERE id = d4;
  IF d.close_reason_code <> 'crm_reason' OR d.close_reason_text <> 'Board said no' OR d.closed_at IS NULL THEN RAISE EXCEPTION 'd4: %', to_jsonb(d); END IF;
  SELECT count(*) INTO n FROM crm_external_ids WHERE connection_id = c.id AND object = 'deal' AND created_run_id = v_run AND sellton_id IN (d1, d2, d3, d4);
  IF n <> 4 THEN RAISE EXCEPTION 'links of new deals: %', n; END IF;

  -- a pull that stopped before its own link write: updated, not made twice; the D33 guard does not see the pull
  SELECT x.deal_id, x.created, x.updated INTO r FROM crm_sync_deals(a, c.id, v_run, jsonb_build_array(
    jsonb_build_object('key', 'd3', 'company_id', co1, 'pipeline_id', p1, 'status', 'lost', 'amount', '7', 'currency', 'USD',
      'closed_at', '2026-02-01T12:30:00Z', 'close_reason_code', 'crm_reason', 'close_reason_text', NULL))) x;
  SELECT * INTO d FROM deals WHERE id = d3;
  IF r.deal_id <> d3 OR r.created OR NOT r.updated OR d.amount <> 7 THEN RAISE EXCEPTION 'd3 again: %', r; END IF;
  IF d.close_reason_code <> 'price' OR d.close_reason_text <> 'Price' OR d.closed_at <> '2026-02-01T12:00:00Z' THEN RAISE EXCEPTION 'd3 lost its reason or moved its close: %', to_jsonb(d); END IF;

  -- update: the remote wins; people added, none removed; labels replaced; owner only with write_owner; names kept blank
  base := jsonb_build_object('key', 'd1', 'deal_id', d1, 'company_id', co1, 'pipeline_id', p1, 'status', 'open', 'currency', 'USD');
  UPDATE deals SET stage_updated_at = now() - interval '5 days' WHERE id = d1;
  SELECT count(*) INTO n FROM deal_activities WHERE deal_id = d1;
  PERFORM crm_sync_deals(a, c.id, v_run, jsonb_build_array(base || jsonb_build_object('pipeline_stage_id', s1, 'amount', '2000', 'contact_ids', jsonb_build_array(ct2),
    'owner_user_id', 'pd3-u2', 'write_owner', false, 'label_ids', jsonb_build_array(l2), 'name', NULL, 'expected_close_date', NULL)));
  SELECT * INTO d FROM deals WHERE id = d1;
  IF d.stage <> 'LEAD' OR d.pipeline_stage_id <> s1 OR d.amount <> 2000 OR d.currency <> 'USD' OR d.owner_user_id <> 'pd3-u1' OR d.primary_contact_id <> ct2
     OR d.name <> 'Acme deal' OR d.expected_close_date IS NOT NULL OR d.stage_updated_at <> now() THEN RAISE EXCEPTION 'd1 updated: %', to_jsonb(d); END IF;
  SELECT count(*) INTO n FROM deal_people WHERE deal_id = d1;
  IF n <> 3 THEN RAISE EXCEPTION 'people removed'; END IF;
  SELECT string_agg(label_id::text, ',') INTO nm FROM deal_label_links WHERE deal_id = d1;
  IF nm <> l2::text THEN RAISE EXCEPTION 'labels not replaced: %', nm; END IF;
  SELECT count(*) INTO n FROM deal_activities WHERE deal_id = d1 AND activity_type = 'decision';
  IF n <> 0 THEN RAISE EXCEPTION 'the D33 guard saw the pull'; END IF;
  -- no label list, no people list, no stage: nothing of them changes
  PERFORM crm_sync_deals(a, c.id, v_run, jsonb_build_array(base || jsonb_build_object('amount', '2000', 'contact_ids', NULL)));
  SELECT * INTO d FROM deals WHERE id = d1;
  SELECT count(*) INTO n FROM deal_label_links WHERE deal_id = d1;
  IF d.stage <> 'LEAD' OR d.pipeline_stage_id <> s1 OR n <> 1 OR d.primary_contact_id <> ct2 THEN RAISE EXCEPTION 'a sparse row changed more than it sent'; END IF;

  -- owner (U6, D26): moved with write_owner, emptied by an unpaired or foreign owner; quiet
  DELETE FROM pd3_fired;
  PERFORM crm_sync_deals(a, c.id, v_run, jsonb_build_array(base || jsonb_build_object('amount', '2000', 'owner_user_id', 'pd3-u2', 'write_owner', true)));
  IF (SELECT owner_user_id FROM deals WHERE id = d1) <> 'pd3-u2' OR NOT EXISTS (SELECT 1 FROM pd3_fired WHERE what = 'zz_pd3_owner' AND deal_id = d1) THEN RAISE EXCEPTION 'owner not moved'; END IF;
  PERFORM crm_sync_deals(a, c.id, v_run, jsonb_build_array(base || jsonb_build_object('amount', '2000', 'owner_user_id', 'pd3-out', 'write_owner', true)));
  IF (SELECT owner_user_id FROM deals WHERE id = d1) IS DISTINCT FROM 'pd3-u2' THEN RAISE EXCEPTION 'a foreign owner'; END IF;

  -- another open deal in the pipeline refuses the move; then close, with the remote's time; then reopen
  SELECT x.deal_id INTO d5 FROM crm_sync_deals(a, c.id, v_run, jsonb_build_array(
    jsonb_build_object('key', 'd5', 'company_id', co1, 'pipeline_id', p3, 'status', 'open'))) x;
  SELECT x.skip_reason, x.existing_deal_id INTO r FROM crm_sync_deals(a, c.id, v_run, jsonb_build_array(
    jsonb_build_object('key', 'd5', 'deal_id', d5, 'company_id', co1, 'pipeline_id', p1, 'pipeline_stage_id', s1, 'status', 'open'))) x;
  IF r.skip_reason <> 'open_deal_in_pipeline' OR r.existing_deal_id <> d1 THEN RAISE EXCEPTION 'second open deal: %', r; END IF;
  PERFORM crm_sync_deals(a, c.id, v_run, jsonb_build_array(base || jsonb_build_object('status', 'lost', 'amount', '2000', 'pipeline_stage_id', s2,
    'closed_at', '2026-11-30T09:00:00Z', 'close_reason_code', 'timing', 'close_reason_text', 'Timing')));
  SELECT * INTO d FROM deals WHERE id = d1;
  IF d.stage <> 'LOST' OR d.closed_at <> '2026-11-30T09:00:00Z' OR d.stage_updated_at <> '2026-11-30T09:00:00Z' OR d.closed_by <> 'crm_sync'
     OR d.close_reason_code <> 'timing' OR d.pipeline_stage_id <> s2 THEN RAISE EXCEPTION 'd1 lost: %', to_jsonb(d); END IF;
  IF NOT EXISTS (SELECT 1 FROM pd3_fired WHERE what = 'zz_pd3_close' AND deal_id = d1) THEN RAISE EXCEPTION '352 would not cancel the deal''s tasks'; END IF;
  -- lost to won: the old outcome's reason goes
  PERFORM crm_sync_deals(a, c.id, v_run, jsonb_build_array(base || jsonb_build_object('status', 'won', 'amount', '2000', 'closed_at', '2026-12-01T09:00:00Z')));
  SELECT * INTO d FROM deals WHERE id = d1;
  IF d.stage <> 'WON' OR d.close_reason_code IS NOT NULL OR d.close_reason_text IS NOT NULL OR d.closed_at <> '2026-12-01T09:00:00Z' THEN RAISE EXCEPTION 'd1 won: %', to_jsonb(d); END IF;
  PERFORM crm_sync_deals(a, c.id, v_run, jsonb_build_array(base || jsonb_build_object('pipeline_stage_id', s2, 'amount', '2000')));
  SELECT * INTO d FROM deals WHERE id = d1;
  IF d.stage <> 'PRESENTATION' OR d.closed_at IS NOT NULL OR d.closed_by IS NOT NULL OR d.nurture_enabled THEN RAISE EXCEPTION 'd1 reopened: %', to_jsonb(d); END IF;
  -- moved to another company: the old company's person is no longer the main person
  PERFORM crm_sync_deals(a, c.id, v_run, jsonb_build_array(base || jsonb_build_object('company_id', co4, 'pipeline_stage_id', s2, 'amount', '2000')));
  SELECT * INTO d FROM deals WHERE id = d1;
  IF d.company_id <> co4 OR d.primary_contact_id IS NOT NULL THEN RAISE EXCEPTION 'd1 moved: %', to_jsonb(d); END IF;
  -- a deal closed in Sellton keeps its closer and reason when the remote repeats the close without a reason
  UPDATE deals SET stage = 'LOST' WHERE id = d5;
  UPDATE deals SET closed_by = 'owner', close_reason_code = 'no_budget', close_competitor = 'X' WHERE id = d5;
  PERFORM crm_sync_deals(a, c.id, v_run, jsonb_build_array(jsonb_build_object('key', 'd5', 'deal_id', d5, 'company_id', co1, 'pipeline_id', p3, 'status', 'lost',
    'closed_at', now() + interval '1 minute', 'close_reason_code', 'crm_reason')));
  SELECT * INTO d FROM deals WHERE id = d5;
  IF d.closed_by <> 'owner' OR d.close_reason_code <> 'no_budget' OR d.close_competitor <> 'X' OR d.closed_at <> now() THEN RAISE EXCEPTION 'd5 echo of our own close: %', to_jsonb(d); END IF;

  SELECT count(*) INTO n FROM pd3_fired WHERE quiet IS DISTINCT FROM 'true' AND deal_id = d1;
  IF n <> 0 THEN RAISE EXCEPTION 'a pull write was not quiet'; END IF;
  IF COALESCE(current_setting('app.crm_suppress_notifications', true), '') <> '' THEN RAISE EXCEPTION 'the bells stayed off after the call'; END IF;

  -- tombstoned in Sellton: not made again
  UPDATE crm_external_ids SET tombstoned_at = now() WHERE connection_id = c.id AND object = 'deal' AND remote_id = 'd4';
  SELECT x.skip_reason INTO nm FROM crm_sync_deals(a, c.id, v_run, jsonb_build_array(
    jsonb_build_object('key', 'd4', 'company_id', co3, 'pipeline_id', p1, 'status', 'open'))) x;
  IF nm <> 'tombstoned' THEN RAISE EXCEPTION 'tombstoned: %', nm; END IF;

  -- a second workspace: its connection and run refuse, its deal is not found
  BEGIN
    PERFORM crm_sync_deals(b, c.id, v_run, '[]');
    RAISE EXCEPTION 'workspace b used a''s connection';
  EXCEPTION WHEN no_data_found THEN NULL;
  END;
  BEGIN
    PERFORM crm_sync_deals(a, c.id, v_runb, '[]');
    RAISE EXCEPTION 'a run of another connection';
  EXCEPTION WHEN no_data_found THEN NULL;
  END;
  SELECT x.skip_reason INTO nm FROM crm_sync_deals(b, cb.id, v_runb, jsonb_build_array(
    jsonb_build_object('key', 'q', 'deal_id', d1, 'company_id', cob, 'pipeline_id', sb, 'status', 'open'))) x;
  IF nm <> 'deal_not_found' THEN RAISE EXCEPTION 'b reached a''s deal: %', nm; END IF;

  -- S12 lines --------------------------------------------------------------------------------------------------------
  UPDATE offers SET billing = 'recurring', renewal_months = 12 WHERE id = o2;
  SELECT count(*) INTO n FROM deal_activities WHERE deal_id = d1 AND activity_type = 'amount_change';
  SELECT jsonb_object_agg(x.deal_id, to_jsonb(x)) INTO v FROM crm_sync_deal_lines(a, jsonb_build_array(
    jsonb_build_object('deal_id', d1, 'lines', jsonb_build_array(
      jsonb_build_object('offer_id', o1, 'name', 'Setup', 'quantity', '2', 'unit_price', '100', 'discount_percent', '10', 'position', 1),
      jsonb_build_object('offer_id', ob, 'name', 'From b', 'quantity', '1', 'unit_price', '20', 'discount_percent', '0', 'position', 0))),
    jsonb_build_object('deal_id', d2, 'lines', jsonb_build_array(
      jsonb_build_object('offer_id', o2, 'name', '', 'quantity', '1', 'unit_price', '50', 'discount_percent', '0', 'position', 0))),
    jsonb_build_object('deal_id', d3, 'lines', jsonb_build_array(
      jsonb_build_object('name', 'bad', 'quantity', '0', 'unit_price', '50', 'discount_percent', '0', 'position', 0))),
    jsonb_build_object('deal_id', cob, 'lines', '[]'::jsonb),
    jsonb_build_object('deal_id', d5, 'lines', '{}'::jsonb))) x;
  IF (v->d1::text->>'lines')::int <> 2 OR (SELECT amount FROM deals WHERE id = d1) <> 200.00 THEN RAISE EXCEPTION 'lines d1: % %', v, (SELECT amount FROM deals WHERE id = d1); END IF;
  SELECT string_agg(l.name || ':' || l.position || ':' || COALESCE(l.offer_id = o1, false), ',' ORDER BY l.position) INTO nm FROM deal_lines l WHERE l.deal_id = d1;
  IF nm <> 'From b:0:false,Setup:1:true' THEN RAISE EXCEPTION 'lines d1 rows: %', nm; END IF;
  IF (SELECT count(*) FROM deal_activities WHERE deal_id = d1 AND activity_type = 'amount_change') <> n + 1
     OR EXISTS (SELECT 1 FROM deal_activities WHERE deal_id = d1 AND activity_type = 'lines_change') THEN RAISE EXCEPTION 'line rows on the timeline'; END IF;
  IF v->d3::text->>'skip_reason' NOT LIKE 'refused:23514%' OR v->cob::text->>'skip_reason' <> 'deal_not_found' OR v->d5::text->>'skip_reason' <> 'bad_lines' THEN RAISE EXCEPTION 'line refusals: %', v; END IF;
  IF COALESCE(current_setting('app.crm_lines_bulk', true), '') <> '' THEN RAISE EXCEPTION 'the bulk switch stayed on'; END IF;
  IF NOT EXISTS (SELECT 1 FROM company_offers WHERE company_id = co2 AND offer_id = o2 AND deal_id = d2 AND since = '2026-03-01' AND renewal_date = '2027-03-01' AND source = 'crm_sync') THEN
    RAISE EXCEPTION 'owned offer of the won deal';
  END IF;
  SELECT * INTO rec FROM deal_records WHERE deal_id = d2;
  IF jsonb_array_length(rec.lines) <> 1 THEN RAISE EXCEPTION 'the closed deal''s record has no lines: %', rec.lines; END IF;
  -- the deal pull keeps the lines' sum; the same lines again change nothing; an ended owned offer is not put back
  PERFORM crm_sync_deals(a, c.id, v_run, jsonb_build_array(base || jsonb_build_object('company_id', co4, 'pipeline_stage_id', s2, 'amount', '9999')));
  IF (SELECT amount FROM deals WHERE id = d1) <> 200.00 THEN RAISE EXCEPTION 'the remote amount beat the lines'; END IF;
  UPDATE company_offers SET ended_at = since WHERE deal_id = d2;
  SELECT l.id::text INTO nm FROM deal_lines l WHERE l.deal_id = d2;
  PERFORM crm_sync_deal_lines(a, jsonb_build_array(jsonb_build_object('deal_id', d2, 'lines', jsonb_build_array(
      jsonb_build_object('offer_id', o2, 'quantity', '1.000', 'unit_price', '50.00', 'discount_percent', '0', 'position', 4)))));
  IF (SELECT l.id::text FROM deal_lines l WHERE l.deal_id = d2) <> nm THEN RAISE EXCEPTION 'the same lines were written again'; END IF;
  PERFORM crm_sync_deal_lines(a, jsonb_build_array(jsonb_build_object('deal_id', d2, 'lines', jsonb_build_array(
      jsonb_build_object('offer_id', o2, 'quantity', '3', 'unit_price', '50', 'discount_percent', '0', 'position', 0)))));
  SELECT count(*) INTO n FROM company_offers WHERE deal_id = d2;
  IF n <> 1 OR (SELECT amount FROM deals WHERE id = d2) <> 150 THEN RAISE EXCEPTION 'an ended owned offer came back'; END IF;

  -- customers by label -----------------------------------------------------------------------------------------------
  UPDATE companies SET is_customer = false, customer_ended_at = current_date WHERE id = co3;
  UPDATE companies SET is_customer = false, customer_since = NULL, customer_source = NULL WHERE id = co1;  -- d1's win had made it one
  UPDATE crm_external_ids SET last_pulled_at = now() - interval '2 hours' WHERE connection_id = c.id AND object = 'company' AND sellton_id IN (co1, co2);
  IF crm_sync_company_customers(a, ARRAY[co1, co2, co3, cob]) <> 1 THEN RAISE EXCEPTION 'customers by label'; END IF;
  IF NOT EXISTS (SELECT 1 FROM companies WHERE id = co1 AND is_customer AND customer_source = 'crm_sync' AND customer_since = current_date)
     OR (SELECT customer_since FROM companies WHERE id = co2) <> '2026-03-01'
     OR EXISTS (SELECT 1 FROM companies WHERE id IN (co3, cob) AND is_customer) THEN RAISE EXCEPTION 'customer rows'; END IF;
  IF crm_sync_company_customers(a, NULL) <> 0 THEN RAISE EXCEPTION 'no ids'; END IF;

  -- no outbox row, and the sweep leaves what was pulled alone (with a control: an older stamp is swept) --------------------
  SELECT count(*) INTO n FROM crm_sync_outbox WHERE organization_id = a;
  IF n <> 0 THEN RAISE EXCEPTION 'a pull queued a push'; END IF;
  UPDATE crm_external_ids SET created_at = now() - interval '3 hours', last_pulled_at = now() - interval '2 hours'
   WHERE connection_id = c.id AND object IN ('deal', 'company') AND remote_id IN ('d1', 'd2', 'o-1', 'o-2');
  UPDATE deals SET updated_at = updated_at WHERE id = d1;
  PERFORM crm_sync_deals(a, c.id, v_run, jsonb_build_array(base || jsonb_build_object('company_id', co4, 'pipeline_stage_id', s2, 'amount', '1')));
  PERFORM crm_sync_deal_lines(a, jsonb_build_array(jsonb_build_object('deal_id', d2, 'lines', jsonb_build_array(
      jsonb_build_object('offer_id', o2, 'quantity', '4', 'unit_price', '50', 'discount_percent', '0', 'position', 0)))));
  UPDATE companies SET is_customer = false, customer_source = NULL WHERE id IN (co1, co2);  -- marked again below
  PERFORM crm_sync_company_customers(a, ARRAY[co1, co2]);
  PERFORM crm_outbox_sweep(a, c.id, 100);
  SELECT count(*) INTO n FROM crm_sync_outbox WHERE organization_id = a;
  IF n <> 0 THEN RAISE EXCEPTION 'the sweep pushes % pulled records back', n; END IF;
  UPDATE crm_external_ids SET last_pulled_at = now() - interval '2 hours' WHERE connection_id = c.id AND object = 'deal' AND remote_id = 'd1';
  PERFORM crm_outbox_sweep(a, c.id, 100);
  SELECT count(*) INTO n FROM crm_sync_outbox WHERE organization_id = a AND sellton_id = d1;
  IF n <> 1 THEN RAISE EXCEPTION 'control: an edit in Sellton is swept'; END IF;
  -- two CRMs: the lines call stamps the link the deal was last pulled through, not the other CRM's
  hs := crm_connect(a, 'hubspot', '9001', 'oauth', '{}', 'pd3-u1');
  INSERT INTO crm_external_ids (organization_id, connection_id, object, sellton_id, remote_id, last_pulled_at)
  VALUES (a, hs.id, 'deal', d2, 'h-2', now() - interval '9 hours');
  PERFORM crm_sync_deal_lines(a, jsonb_build_array(jsonb_build_object('deal_id', d2, 'lines', jsonb_build_array(
      jsonb_build_object('offer_id', o2, 'quantity', '5', 'unit_price', '50', 'discount_percent', '0', 'position', 0)))));
  IF (SELECT last_pulled_at FROM crm_external_ids WHERE remote_id = 'h-2') <> now() - interval '9 hours' THEN RAISE EXCEPTION 'the other CRM''s link was stamped'; END IF;

  -- limits and rights ------------------------------------------------------------------------------------------------
  BEGIN
    PERFORM crm_sync_offers(a, (SELECT jsonb_agg(jsonb_build_object('key', g, 'name', 'n' || g)) FROM generate_series(1, 501) g));
    RAISE EXCEPTION '501 rows passed';
  EXCEPTION WHEN invalid_parameter_value THEN NULL;
  END;
  BEGIN
    PERFORM crm_sync_deal_labels('no-such-workspace', '[]');
    RAISE EXCEPTION 'no workspace passed';
  EXCEPTION WHEN no_data_found THEN NULL;
  END;
  FOR r IN SELECT p.oid::regprocedure::text AS f FROM pg_proc p WHERE p.pronamespace = 'public'::regnamespace 
            AND p.proname IN ('crm_sync_rows', 'crm_provider_display_name', 'crm_sync_pipelines', 'crm_sync_pipeline_stages', 'crm_sync_offers', 'crm_sync_deal_labels',
                              'crm_sync_deals', 'crm_sync_deal_lines', 'crm_sync_company_customers') LOOP
    IF has_function_privilege('authenticated', r.f, 'EXECUTE') OR has_function_privilege('anon', r.f, 'EXECUTE')
       OR NOT has_function_privilege('service_role', r.f, 'EXECUTE') THEN RAISE EXCEPTION 'rights of %', r.f; END IF;
  END LOOP;
  RAISE NOTICE '503 contract passed';
END $$;

-- Key presence (9.6): on a record that exists an absent key leaves Sellton's value, a null empties it where the column
-- allows (else leaves it); what a create needs; a named deal of another connection, or a tombstoned one, is refused.
DO $$
DECLARE
  a text := 'crm-pd3-k'; c crm_connections; c2 crm_connections; v_run uuid; r record; v jsonb; n integer; nm text;
  p1 uuid; p2 uuid; s1 uuid; s2 uuid; s3 uuid; co1 uuid; co2 uuid; ct1 uuid; ct2 uuid; l1 uuid; l2 uuid; o1 uuid; o2 uuid;
  d1 uuid; d2 uuid; d3 uuid; d4 uuid; d5 uuid; d deals; e deals; o offers; st pipeline_stages; b jsonb; t text;
BEGIN
  INSERT INTO organization(id) VALUES (a);
  INSERT INTO user_organizations(user_id, organization_id, role) VALUES ('pd3-u1', a, 'org:admin'), ('pd3-u2', a, 'org:member');
  c := crm_connect(a, 'pipedrive', '8101', 'api_token', '{}', 'pd3-u1');
  c2 := crm_connect(a, 'hubspot', '8102', 'oauth', '{}', 'pd3-u1');
  UPDATE crm_connections SET status = 'active' WHERE id IN (c.id, c2.id);
  INSERT INTO crm_sync_runs (organization_id, connection_id, mode, objects) VALUES (a, c.id, 'first_import', ARRAY['deal']) RETURNING id INTO v_run;

  -- pipelines: the name is needed; active and sort_order have defaults; a pipeline that exists is never written
  SELECT x.pipeline_id INTO p1 FROM crm_sync_pipelines(a, '[{"key":"1","name":"K one"}]', c.id) x;
  SELECT x.skip_reason INTO nm FROM crm_sync_pipelines(a, '[{"key":"2","sort_order":4}]', c.id) x;
  IF nm IS DISTINCT FROM 'no_name' OR NOT EXISTS (SELECT 1 FROM pipelines WHERE id = p1 AND state = 'active' AND sort_order = 0) THEN RAISE EXCEPTION 'k pipelines: %', nm; END IF;
  UPDATE pipelines SET sort_order = 7, state = 'closed_to_new', closed_to_new_at = now() WHERE id = p1;
  PERFORM crm_sync_pipelines(a, '[{"key":"1","name":"K one","sort_order":1,"active":true}]', c.id);
  IF NOT EXISTS (SELECT 1 FROM pipelines WHERE id = p1 AND state = 'closed_to_new' AND sort_order = 7) THEN RAISE EXCEPTION 'k: a pipeline taken again was written'; END IF;
  UPDATE pipelines SET state = 'active', closed_to_new_at = NULL WHERE id = p1;
  INSERT INTO crm_external_ids (organization_id, connection_id, object, sellton_id, remote_id) VALUES (a, c.id, 'pipeline', p1, '1');
  SELECT x.pipeline_id INTO p2 FROM crm_sync_pipelines(a, '[{"key":"3","name":"K two"}]', c.id) x;

  -- stages: pipeline_id, name, position, meaning needed for a new one; linked: absent or null name and position stay
  SELECT jsonb_object_agg(x.key, to_jsonb(x)) INTO v FROM crm_sync_pipeline_stages(a, jsonb_build_array(
    jsonb_build_object('key', '1', 'pipeline_id', p1, 'name', 'First', 'position', 0, 'meaning', 'lead'),
    jsonb_build_object('key', '2', 'pipeline_id', p1, 'name', 'Second', 'position', 1, 'meaning', 'presentation'),
    jsonb_build_object('key', '3', 'pipeline_id', p2, 'name', 'Other', 'position', 0, 'meaning', 'lead'),
    jsonb_build_object('key', '4', 'pipeline_id', p1, 'position', 2, 'meaning', 'lead'),
    jsonb_build_object('key', '5', 'pipeline_id', p1, 'name', 'No place', 'meaning', 'lead'),
    jsonb_build_object('key', '6', 'pipeline_id', p1, 'name', 'No meaning', 'position', 2),
    jsonb_build_object('key', '7', 'name', 'No pipeline', 'position', 2, 'meaning', 'lead'))) x;
  s1 := (v->'1'->>'stage_id')::uuid; s2 := (v->'2'->>'stage_id')::uuid; s3 := (v->'3'->>'stage_id')::uuid;
  IF (v->'4'->>'skip_reason' LIKE 'refused:23502%') IS NOT TRUE OR (v->'5'->>'skip_reason' LIKE 'refused:23502%') IS NOT TRUE OR (v->'6'->>'skip_reason' LIKE 'refused:23%') IS NOT TRUE
     OR v->'7'->>'skip_reason' IS DISTINCT FROM 'pipeline_not_found' THEN RAISE EXCEPTION 'k new stages: %', v; END IF;
  FOREACH b IN ARRAY ARRAY['{}', '{"name":null,"position":null}', '{"name":" ","meaning":"agreement","probability":1}']::jsonb[] LOOP
    SELECT x.skip_reason INTO nm FROM crm_sync_pipeline_stages(a, jsonb_build_array(jsonb_build_object('key', '2', 'pipeline_id', p1, 'stage_id', s2) || b)) x;
    SELECT * INTO st FROM pipeline_stages WHERE id = s2;
    IF nm IS NOT NULL OR st.name IS DISTINCT FROM 'Second' OR st.position IS DISTINCT FROM 1 OR st.meaning IS DISTINCT FROM 'presentation' OR st.probability IS DISTINCT FROM 50 THEN RAISE EXCEPTION 'k stage %: % %', b, nm, to_jsonb(st); END IF;
  END LOOP;
  PERFORM crm_sync_pipeline_stages(a, jsonb_build_array(jsonb_build_object('key', '2', 'pipeline_id', p1, 'stage_id', s2, 'name', 'Renamed')));
  PERFORM crm_sync_pipeline_stages(a, jsonb_build_array(jsonb_build_object('key', '2', 'pipeline_id', p1, 'stage_id', s2, 'position', 4)));
  SELECT * INTO st FROM pipeline_stages WHERE id = s2;
  IF st.name IS DISTINCT FROM 'Renamed' OR st.position IS DISTINCT FROM 4 THEN RAISE EXCEPTION 'k stage one key at a time: %', to_jsonb(st); END IF;
  SELECT x.stage_id::text INTO nm FROM crm_sync_pipeline_stages(a, jsonb_build_array(jsonb_build_object('key', '1', 'pipeline_id', p1, 'name', 'First', 'meaning', 'lead'))) x;
  IF nm IS DISTINCT FROM s1::text OR (SELECT position FROM pipeline_stages WHERE id = s1) IS DISTINCT FROM 0 THEN RAISE EXCEPTION 'k: the left-over stage lost its place'; END IF;

  -- offers: the name is needed; linked: each of price, currency, is_active alone
  SELECT jsonb_object_agg(x.key, to_jsonb(x)) INTO v FROM crm_sync_offers(a, '[{"key":"1","name":"K seat","price":"15","currency":"USD"},{"key":"2","name":"K free"},{"key":"3","price":"1","currency":"USD"}]') x;
  o1 := (v->'1'->>'offer_id')::uuid; o2 := (v->'2'->>'offer_id')::uuid;
  IF (v->'3'->>'skip_reason' LIKE 'refused:23502%') IS NOT TRUE OR NOT (SELECT is_active FROM offers WHERE id = o2) THEN RAISE EXCEPTION 'k new offers: %', v; END IF;
  UPDATE offers SET is_active = false WHERE id = o1;
  b := jsonb_build_object('key', '1', 'offer_id', o1);
  FOR r IN SELECT * FROM (VALUES
      (1, '{}', 15::numeric, 'USD', false), (2, '{"name":"Other name"}', 15, 'USD', false),
      (3, '{"currency":null}', 15, 'USD', false), (4, '{"is_active":null}', 15, 'USD', false),
      (5, '{"is_active":true}', 15, 'USD', true), (6, '{"currency":"eur"}', 15, 'EUR', true), (7, '{"price":"20"}', 20, 'EUR', true),
      (8, '{"price":null}', NULL, 'EUR', true), (9, '{"currency":"GBP"}', NULL, 'GBP', true), (10, '{"currency":null}', NULL, NULL, true),
      (11, '{"price":"3","currency":"usd"}', 3, 'USD', true), (12, '{"price":null,"currency":"EUR"}', NULL, NULL, true)) q(i, j, price, cur, act) ORDER BY 1 LOOP
    SELECT x.skip_reason INTO nm FROM crm_sync_offers(a, jsonb_build_array(b || r.j::jsonb)) x;
    SELECT * INTO o FROM offers WHERE id = o1;
    IF nm IS NOT NULL OR o.price IS DISTINCT FROM r.price OR o.currency IS DISTINCT FROM r.cur OR o.is_active IS DISTINCT FROM r.act OR o.name IS DISTINCT FROM 'K seat' THEN
      RAISE EXCEPTION 'k offer %: % %', r.j, nm, to_jsonb(o); END IF;
  END LOOP;
  SELECT x.skip_reason INTO nm FROM crm_sync_offers(a, jsonb_build_array(b || '{"price":"3"}')) x;
  IF (nm LIKE 'refused:23514%') IS NOT TRUE THEN RAISE EXCEPTION 'k: a price without any currency: %', nm; END IF;

  -- labels: the name is needed; one that exists is never written
  SELECT jsonb_object_agg(x.key, to_jsonb(x)) INTO v FROM crm_sync_deal_labels(a, '[{"key":"1","name":"K hot","color":"#ff0000"},{"key":"2","name":"K cold"},{"key":"3","color":"#ff0000"}]') x;
  l1 := (v->'1'->>'label_id')::uuid; l2 := (v->'2'->>'label_id')::uuid;
  IF (v->'3'->>'skip_reason' LIKE 'refused:23502%') IS NOT TRUE THEN RAISE EXCEPTION 'k labels: %', v; END IF;
  PERFORM crm_sync_deal_labels(a, '[{"key":"1","name":"K hot"}]');
  PERFORM crm_sync_deal_labels(a, '[{"key":"1","name":"K hot","color":null}]');
  IF (SELECT color FROM deal_labels WHERE id = l1) IS DISTINCT FROM '#ff0000' THEN RAISE EXCEPTION 'k: a label that exists was written'; END IF;

  -- deals: a create needs company_id and pipeline_id, the rest has defaults
  INSERT INTO companies (organization_id, name) VALUES (a, 'K Acme') RETURNING id INTO co1;
  INSERT INTO companies (organization_id, name) VALUES (a, 'K Beta') RETURNING id INTO co2;
  INSERT INTO contacts (organization_id, name, email) VALUES (a, 'Kim', 'kim@example.com') RETURNING id INTO ct1;
  INSERT INTO contacts (organization_id, name, email) VALUES (a, 'Kay', 'kay@example.com') RETURNING id INTO ct2;
  INSERT INTO company_contacts (organization_id, company_id, contact_id) VALUES (a, co1, ct1), (a, co1, ct2);
  SELECT jsonb_object_agg(x.key, to_jsonb(x)) INTO v FROM crm_sync_deals(a, c.id, v_run, jsonb_build_array(
    jsonb_build_object('key', 'n1', 'pipeline_id', p1), jsonb_build_object('key', 'n2', 'company_id', co1),
    jsonb_build_object('key', 'n3', 'company_id', co1, 'pipeline_id', NULL), jsonb_build_object('key', 'k1', 'company_id', co1, 'pipeline_id', p1))) x;
  d1 := (v->'k1'->>'deal_id')::uuid;
  IF v->'n1'->>'skip_reason' IS DISTINCT FROM 'company_not_found' OR v->'n2'->>'skip_reason' IS DISTINCT FROM 'pipeline_not_found' OR v->'n3'->>'skip_reason' IS DISTINCT FROM 'pipeline_not_found' THEN RAISE EXCEPTION 'k new deals: %', v; END IF;
  SELECT * INTO d FROM deals WHERE id = d1;
  IF d.name IS DISTINCT FROM 'K Acme' OR d.stage IS DISTINCT FROM 'LEAD' OR d.amount IS NOT NULL OR d.currency IS DISTINCT FROM 'USD' OR d.owner_user_id IS DISTINCT FROM 'pd3-u1' OR d.expected_close_date IS NOT NULL THEN
    RAISE EXCEPTION 'k defaults of a new deal: %', to_jsonb(d); END IF;
  -- a deal with everything set
  b := jsonb_build_object('key', 'k1', 'deal_id', d1);
  PERFORM crm_sync_deals(a, c.id, v_run, jsonb_build_array(b || jsonb_build_object('company_id', co1, 'pipeline_id', p1, 'pipeline_stage_id', s2,
    'contact_ids', jsonb_build_array(ct1, ct2), 'status', 'open', 'name', 'K deal', 'amount', '10.50', 'currency', 'EUR', 'owner_user_id', 'pd3-u1',
    'write_owner', true, 'expected_close_date', '2027-01-31', 'label_ids', jsonb_build_array(l1, l2))));
  SELECT * INTO e FROM deals WHERE id = d1;
  IF e.amount IS DISTINCT FROM 10.50 OR e.owner_user_id IS DISTINCT FROM 'pd3-u1' OR e.stage IS DISTINCT FROM 'PRESENTATION' OR e.primary_contact_id IS DISTINCT FROM ct1 THEN RAISE EXCEPTION 'k1 set: %', to_jsonb(e); END IF;
  -- no key: nothing changes; a null on a column that cannot be empty: nothing changes either
  FOREACH v IN ARRAY ARRAY['{}', '{"write_owner":true}', '{"name":null,"currency":null,"status":null,"closed_at":null,"pipeline_stage_id":null,"contact_ids":null,"created_at":null}',
                           '{"close_reason_code":"price","close_reason_text":"x","closed_at":"2026-01-01T00:00:00Z"}']::jsonb[] LOOP
    SELECT * INTO r FROM crm_sync_deals(a, c.id, v_run, jsonb_build_array(b || v)) x;
    SELECT * INTO d FROM deals WHERE id = d1;
    IF r.deal_id IS DISTINCT FROM d1 OR NOT r.updated OR to_jsonb(d) - 'updated_at' IS DISTINCT FROM to_jsonb(e) - 'updated_at' THEN RAISE EXCEPTION 'k1 %: % %', v, r, to_jsonb(d); END IF;
    SELECT count(*) INTO n FROM deal_label_links WHERE deal_id = d1;
    IF n IS DISTINCT FROM 2 OR (SELECT count(*) FROM deal_people WHERE deal_id = d1) IS DISTINCT FROM 2 THEN RAISE EXCEPTION 'k1 labels or people by %', v; END IF;
  END LOOP;
  -- the same without a deal_id (by the link)
  PERFORM crm_sync_deals(a, c.id, v_run, '[{"key":"k1"}]');
  SELECT * INTO d FROM deals WHERE id = d1;
  IF to_jsonb(d) - 'updated_at' IS DISTINCT FROM to_jsonb(e) - 'updated_at' THEN RAISE EXCEPTION 'k1 by its link: %', to_jsonb(d); END IF;
  -- each key alone
  FOR r IN SELECT * FROM (VALUES
      (1, '{"amount":"7"}', 'amount', '7.00'), (2, '{"amount":null}', 'amount', NULL), (3, '{"currency":"usd"}', 'currency', 'USD'), (4, '{"name":"K two"}', 'name', 'K two'),
      (5, '{"expected_close_date":"2027-03-03"}', 'expected_close_date', '2027-03-03'), (6, '{"expected_close_date":null}', 'expected_close_date', NULL),
      (7, '{"owner_user_id":"pd3-u2"}', 'owner_user_id', 'pd3-u1'), (8, '{"owner_user_id":"pd3-u2","write_owner":true}', 'owner_user_id', 'pd3-u2'),
      (9, '{"owner_user_id":null,"write_owner":false}', 'owner_user_id', 'pd3-u2'), (10, '{"owner_user_id":null,"write_owner":true}', 'owner_user_id', 'pd3-u2'),
      (11, '{"write_owner":true}', 'owner_user_id', 'pd3-u2')) q(i, j, col, want) ORDER BY 1 LOOP
    SELECT * INTO e FROM deals WHERE id = d1;
    PERFORM crm_sync_deals(a, c.id, v_run, jsonb_build_array(b || r.j::jsonb));
    SELECT * INTO d FROM deals WHERE id = d1;
    IF to_jsonb(d)->>r.col IS DISTINCT FROM r.want OR (to_jsonb(d) - r.col) - 'updated_at' IS DISTINCT FROM (to_jsonb(e) - r.col) - 'updated_at' THEN
      RAISE EXCEPTION 'k1 %: %', r.j, to_jsonb(d); END IF;
  END LOOP;
  PERFORM crm_sync_deals(a, c.id, v_run, jsonb_build_array(b || jsonb_build_object('pipeline_stage_id', s1)));
  SELECT * INTO d FROM deals WHERE id = d1;
  IF d.stage IS DISTINCT FROM 'LEAD' OR d.pipeline_stage_id IS DISTINCT FROM s1 OR d.company_id IS DISTINCT FROM co1 OR d.pipeline_id IS DISTINCT FROM p1 THEN RAISE EXCEPTION 'k1 stage alone: %', to_jsonb(d); END IF;
  SELECT x.skip_reason INTO nm FROM crm_sync_deals(a, c.id, v_run, jsonb_build_array(b || jsonb_build_object('pipeline_stage_id', s3))) x;
  IF nm IS DISTINCT FROM 'stage_not_in_pipeline' THEN RAISE EXCEPTION 'k1 a stage of another pipeline: %', nm; END IF;
  PERFORM crm_sync_deals(a, c.id, v_run, jsonb_build_array(b || jsonb_build_object('contact_ids', jsonb_build_array(ct2))));
  IF (SELECT primary_contact_id FROM deals WHERE id = d1) IS DISTINCT FROM ct2 THEN RAISE EXCEPTION 'k1 people alone'; END IF;
  PERFORM crm_sync_deals(a, c.id, v_run, jsonb_build_array(b || jsonb_build_object('company_id', NULL)));
  SELECT x.skip_reason INTO nm FROM crm_sync_deals(a, c.id, v_run, jsonb_build_array(b || jsonb_build_object('company_id', NULL))) x;
  SELECT x.skip_reason INTO t FROM crm_sync_deals(a, c.id, v_run, jsonb_build_array(b || jsonb_build_object('pipeline_id', NULL))) x;
  IF nm IS DISTINCT FROM 'company_not_found' OR t IS DISTINCT FROM 'pipeline_not_found' THEN RAISE EXCEPTION 'k1 unresolved: % %', nm, t; END IF;
  PERFORM crm_sync_deals(a, c.id, v_run, jsonb_build_array(b || jsonb_build_object('label_ids', jsonb_build_array(l2))));
  SELECT string_agg(label_id::text, ',') INTO nm FROM deal_label_links WHERE deal_id = d1;
  IF nm IS DISTINCT FROM l2::text THEN RAISE EXCEPTION 'k1 labels: %', nm; END IF;
  PERFORM crm_sync_deals(a, c.id, v_run, jsonb_build_array(b || jsonb_build_object('label_ids', NULL)));
  IF EXISTS (SELECT 1 FROM deal_label_links WHERE deal_id = d1) THEN RAISE EXCEPTION 'k1: null did not empty the labels'; END IF;

  -- a closed deal: a short row does not reopen it and loses nothing; close keys one at a time; a new outcome drops the old reason
  PERFORM crm_sync_deals(a, c.id, v_run, jsonb_build_array(b || jsonb_build_object('status', 'lost', 'amount', '10', 'closed_at', '2026-11-30T09:00:00Z',
    'close_reason_code', 'price', 'close_reason_text', 'Too dear')));
  SELECT * INTO e FROM deals WHERE id = d1;
  IF e.stage IS DISTINCT FROM 'LOST' OR e.close_reason_code IS DISTINCT FROM 'price' THEN RAISE EXCEPTION 'k1 lost: %', to_jsonb(e); END IF;
  FOREACH v IN ARRAY ARRAY['{}', '{"status":null}', '{"status":"lost"}', '{"closed_at":null}', '{"close_reason_code":null}', '{"close_reason_text":null}',
                           '{"status":"lost","close_reason_code":"crm_reason","close_reason_text":null}']::jsonb[] LOOP
    PERFORM crm_sync_deals(a, c.id, v_run, jsonb_build_array(b || v));
    SELECT * INTO d FROM deals WHERE id = d1;
    IF to_jsonb(d) - 'updated_at' IS DISTINCT FROM to_jsonb(e) - 'updated_at' THEN RAISE EXCEPTION 'k1 closed %: %', v, to_jsonb(d); END IF;
  END LOOP;
  PERFORM crm_sync_deals(a, c.id, v_run, jsonb_build_array(b || '{"close_reason_text":"Far too dear"}'));
  SELECT * INTO d FROM deals WHERE id = d1;
  IF d.close_reason_code IS DISTINCT FROM 'price' OR d.close_reason_id IS DISTINCT FROM e.close_reason_id OR d.close_reason_text IS DISTINCT FROM 'Far too dear' THEN RAISE EXCEPTION 'k1 text alone: %', to_jsonb(d); END IF;
  PERFORM crm_sync_deals(a, c.id, v_run, jsonb_build_array(b || '{"close_reason_code":"timing"}'));
  SELECT * INTO d FROM deals WHERE id = d1;
  IF d.close_reason_code IS DISTINCT FROM 'timing' OR d.close_reason_text IS DISTINCT FROM 'Far too dear' THEN RAISE EXCEPTION 'k1 code alone: %', to_jsonb(d); END IF;
  PERFORM crm_sync_deals(a, c.id, v_run, jsonb_build_array(b || '{"closed_at":"2026-11-01T09:00:00Z"}'));
  SELECT * INTO d FROM deals WHERE id = d1;
  IF d.closed_at IS DISTINCT FROM '2026-11-01T09:00:00Z' OR d.stage IS DISTINCT FROM 'LOST' THEN RAISE EXCEPTION 'k1 close time alone: %', to_jsonb(d); END IF;
  PERFORM crm_sync_deals(a, c.id, v_run, jsonb_build_array(b || '{"status":"won"}'));
  SELECT * INTO d FROM deals WHERE id = d1;
  IF d.stage IS DISTINCT FROM 'WON' OR d.close_reason_code IS NOT NULL OR d.close_reason_text IS NOT NULL OR d.amount IS DISTINCT FROM 10 OR d.closed_at IS NULL THEN RAISE EXCEPTION 'k1 won by status alone: %', to_jsonb(d); END IF;
  PERFORM crm_sync_deals(a, c.id, v_run, jsonb_build_array(b || '{"amount":"11"}'));
  SELECT * INTO d FROM deals WHERE id = d1;
  IF d.stage IS DISTINCT FROM 'WON' OR d.amount IS DISTINCT FROM 11 THEN RAISE EXCEPTION 'k1: a short row reopened a won deal: %', to_jsonb(d); END IF;
  PERFORM crm_sync_deals(a, c.id, v_run, jsonb_build_array(b || '{"status":"open"}'));
  SELECT * INTO d FROM deals WHERE id = d1;
  IF d.stage IN ('WON', 'LOST') OR d.closed_at IS NOT NULL OR d.amount IS DISTINCT FROM 11 THEN RAISE EXCEPTION 'k1 reopened: %', to_jsonb(d); END IF;
  PERFORM crm_sync_deals(a, c.id, v_run, jsonb_build_array(b || '{"status":"lost","close_reason_text":"Board said no"}'));
  SELECT * INTO d FROM deals WHERE id = d1;
  IF d.close_reason_code IS DISTINCT FROM 'crm_reason' OR d.close_reason_text IS DISTINCT FROM 'Board said no' THEN RAISE EXCEPTION 'k1 closed with a text alone: %', to_jsonb(d); END IF;

  -- lines: no key leaves them, null and [] empty them; a line's absent keys are a new line's defaults
  FOR n IN 1..2 LOOP
    PERFORM crm_sync_deal_lines(a, jsonb_build_array(jsonb_build_object('deal_id', d1, 'lines', jsonb_build_array(
      jsonb_build_object('offer_id', o1, 'unit_price', '30'), jsonb_build_object('name', 'Only a name')))));
    IF (SELECT string_agg(l.name || ':' || l.quantity || ':' || l.unit_price || ':' || l.discount_percent, ',' ORDER BY l.position) FROM deal_lines l WHERE l.deal_id = d1)
       IS DISTINCT FROM 'K seat:1.000:30.00:0.00,Only a name:1.000:0.00:0.00' THEN RAISE EXCEPTION 'k lines'; END IF;
    SELECT * INTO e FROM deals WHERE id = d1;
    SELECT string_agg(l.id::text, ',' ORDER BY l.id) INTO nm FROM deal_lines l WHERE l.deal_id = d1;
    SELECT * INTO r FROM crm_sync_deal_lines(a, jsonb_build_array(jsonb_build_object('deal_id', d1))) x;
    SELECT * INTO d FROM deals WHERE id = d1;
    IF r.deal_id IS DISTINCT FROM d1 OR r.lines IS DISTINCT FROM 2 OR r.skip_reason IS NOT NULL OR to_jsonb(d) IS DISTINCT FROM to_jsonb(e)
       OR nm IS DISTINCT FROM (SELECT string_agg(l.id::text, ',' ORDER BY l.id) FROM deal_lines l WHERE l.deal_id = d1) THEN RAISE EXCEPTION 'k: lines not sent: %', r; END IF;
    PERFORM crm_sync_deals(a, c.id, v_run, jsonb_build_array(b || '{"amount":null}'));
    IF (SELECT amount FROM deals WHERE id = d1) IS DISTINCT FROM 30 THEN RAISE EXCEPTION 'k: a null amount beat the lines'; END IF;
    PERFORM crm_sync_deal_lines(a, jsonb_build_array(jsonb_build_object('deal_id', d1, 'lines', CASE WHEN n = 1 THEN NULL::jsonb ELSE '[]'::jsonb END)));
    IF EXISTS (SELECT 1 FROM deal_lines WHERE deal_id = d1) OR (SELECT amount FROM deals WHERE id = d1) IS DISTINCT FROM 30 THEN RAISE EXCEPTION 'k: lines emptied, round %', n; END IF;
  END LOOP;

  -- an explicit deal_id: this connection's deal, or one linked to none
  SELECT x.deal_id INTO d2 FROM crm_sync_deals(a, c2.id, NULL, jsonb_build_array(jsonb_build_object('key', 'h1', 'company_id', co2, 'pipeline_id', p1, 'amount', '5'))) x;
  SELECT x.deal_id INTO d3 FROM crm_sync_deals(a, c.id, v_run, jsonb_build_array(jsonb_build_object('key', 'k3', 'company_id', co2, 'pipeline_id', p2, 'amount', '5'))) x;
  INSERT INTO deals (organization_id, company_id, name, stage, amount, pipeline_id) VALUES (a, co1, 'Ours', 'LEAD', 5, p2) RETURNING id INTO d4;
  FOR r IN SELECT * FROM (VALUES ('other connection, new key', 'z1', 1, 'deal_not_linked'), ('other connection, our key', 'k3', 1, 'deal_not_linked'),
      ('our key, another deal of ours', 'k3', 2, 'deal_not_linked'), ('linked to none', 'z4', 4, NULL), ('its own key', 'k3', 3, NULL),
      ('ours by another key', 'z5', 3, NULL)) q(what, key, i, want) LOOP
    SELECT x.skip_reason INTO nm FROM crm_sync_deals(a, c.id, v_run, jsonb_build_array(jsonb_build_object('key', r.key,
      'deal_id', CASE r.i WHEN 1 THEN d2 WHEN 2 THEN d1 WHEN 3 THEN d3 ELSE d4 END, 'amount', '99'))) x;
    IF nm IS DISTINCT FROM r.want THEN RAISE EXCEPTION 'k %: %', r.what, nm; END IF;
  END LOOP;
  IF (SELECT amount FROM deals WHERE id = d2) IS DISTINCT FROM 5 OR (SELECT amount FROM deals WHERE id = d1) IS DISTINCT FROM 30 OR (SELECT amount FROM deals WHERE id = d4) IS DISTINCT FROM 99 THEN RAISE EXCEPTION 'k: a refused row was written'; END IF;
  -- linked to both connections: both may write it
  INSERT INTO crm_external_ids (organization_id, connection_id, object, sellton_id, remote_id) VALUES (a, c.id, 'deal', d2, 'k2');
  SELECT x.skip_reason INTO nm FROM crm_sync_deals(a, c.id, v_run, jsonb_build_array(jsonb_build_object('key', 'k2', 'deal_id', d2, 'amount', '6'))) x;
  IF nm IS NOT NULL OR (SELECT amount FROM deals WHERE id = d2) IS DISTINCT FROM 6 THEN RAISE EXCEPTION 'k: linked to both: %', nm; END IF;
  -- tombstoned here: refused by the key's link, and by the deal's only link of this connection; the other connection still writes
  UPDATE crm_external_ids SET tombstoned_at = now() WHERE connection_id = c.id AND object = 'deal' AND remote_id = 'k2';
  SELECT x.skip_reason INTO nm FROM crm_sync_deals(a, c.id, v_run, jsonb_build_array(jsonb_build_object('key', 'k2', 'deal_id', d2, 'amount', '7'))) x;
  SELECT x.skip_reason INTO t FROM crm_sync_deals(a, c.id, v_run, jsonb_build_array(jsonb_build_object('key', 'z6', 'deal_id', d2, 'amount', '7'))) x;
  IF nm IS DISTINCT FROM 'tombstoned' OR t IS DISTINCT FROM 'tombstoned' OR (SELECT amount FROM deals WHERE id = d2) IS DISTINCT FROM 6 THEN RAISE EXCEPTION 'k tombstoned: % %', nm, t; END IF;
  INSERT INTO crm_external_ids (organization_id, connection_id, object, sellton_id, remote_id) VALUES (a, c.id, 'deal', d2, 'k2b');
  SELECT x.skip_reason INTO nm FROM crm_sync_deals(a, c.id, v_run, jsonb_build_array(jsonb_build_object('key', 'k2', 'deal_id', d2, 'amount', '7'))) x;
  IF nm IS DISTINCT FROM 'tombstoned' THEN RAISE EXCEPTION 'k: a tombstoned key of a deal linked again: %', nm; END IF;
  SELECT x.skip_reason INTO nm FROM crm_sync_deals(a, c2.id, NULL, jsonb_build_array(jsonb_build_object('key', 'h1', 'deal_id', d2, 'amount', '8'))) x;
  IF nm IS NOT NULL OR (SELECT amount FROM deals WHERE id = d2) IS DISTINCT FROM 8 THEN RAISE EXCEPTION 'k: the other connection: %', nm; END IF;
  SELECT x.skip_reason INTO nm FROM crm_sync_deals(a, c.id, v_run, jsonb_build_array(jsonb_build_object('key', 'z7', 'deal_id', gen_random_uuid()))) x;
  IF nm IS DISTINCT FROM 'deal_not_found' THEN RAISE EXCEPTION 'k: no such deal: %', nm; END IF;
  RAISE NOTICE '503 key presence passed';
END $$;
ROLLBACK;
