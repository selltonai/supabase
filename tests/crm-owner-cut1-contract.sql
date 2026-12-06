\set ON_ERROR_STOP on

-- 523 and 524 (CRM deal owner, cut 1, DB-1): the owner order of an import and a sync, owner_missing, the owner_defaulted
-- issue, the connection's default owner; the account map and who is in touch with whom. Run with
-- tests/run-crm-owner-cut1-contract.sh. Everything rolls back. A disposable database only.
BEGIN;
SET LOCAL TIME ZONE 'UTC';

INSERT INTO public.organization (id, name) VALUES ('org_own_a', 'Owner A'), ('org_own_b', 'Owner B');
INSERT INTO public."user" (id) VALUES ('u_ada'), ('u_bo'), ('u_cy'), ('u_out'), ('u_b1');
INSERT INTO public.user_organizations (user_id, organization_id, role) VALUES
  ('u_ada', 'org_own_a', 'org:admin'), ('u_bo', 'org_own_a', 'org:member'), ('u_cy', 'org_own_a', 'org:member'),
  ('u_b1', 'org_own_b', 'org:admin');

CREATE FUNCTION pg_temp.is(p_ok BOOLEAN, p_what TEXT) RETURNS VOID LANGUAGE plpgsql AS $$
BEGIN
  IF p_ok IS NOT TRUE THEN RAISE EXCEPTION 'failed: %', p_what; END IF;
END;
$$;

-- 1. An import: the row's member, the import's default, the connection's default, the importer; else owner_missing ----------
DO $$
DECLARE
  a TEXT := 'org_own_a';
  conn UUID; run UUID; imp UUID; pipe UUID; co UUID[] := '{}'; i INTEGER; c UUID; hint TEXT; v TEXT;
  r RECORD; iss public.crm_sync_issues;
BEGIN
  SELECT id INTO conn FROM public.crm_ensure_csv_connection(a);
  pipe := public.ensure_crm_default_pipeline(a);
  FOR i IN 1..9 LOOP
    INSERT INTO public.companies (organization_id, name) VALUES (a, 'Owner Co ' || i) RETURNING id INTO c;
    co := co || c;
  END LOOP;

  -- the import's default owner Bo; importer Ada
  INSERT INTO public.crm_sync_runs (organization_id, connection_id, mode, objects) VALUES (a, conn, 'first_import', ARRAY['deal'])
  RETURNING id INTO run;
  INSERT INTO public.crm_imports (organization_id, kind, object, status, run_id, created_by, default_owner_user_id)
  VALUES (a, 'import', 'deal', 'running', run, 'u_ada', 'u_bo') RETURNING id INTO imp;
  CREATE TEMP TABLE o1 ON COMMIT DROP AS SELECT * FROM public.crm_import_deals(a, imp, jsonb_build_array(
    jsonb_build_object('key', 'r1', 'company_id', co[1], 'owner_user_id', 'u_cy'),
    jsonb_build_object('key', 'r2', 'company_id', co[2], 'owner_user_id', 'u_out', 'owner_remote_id', 'pd-77'),
    jsonb_build_object('key', 'r3', 'company_id', co[3])));
  PERFORM pg_temp.is((SELECT bool_and(created) FROM o1), 'three deals made: ' || (SELECT string_agg(COALESCE(skip_reason, 'ok'), ',') FROM o1));
  PERFORM pg_temp.is((SELECT owner_user_id FROM public.deals WHERE id = (SELECT deal_id FROM o1 WHERE key = 'r1')) = 'u_cy', 'a paired owner stays');
  PERFORM pg_temp.is((SELECT owner_user_id FROM public.deals WHERE id = (SELECT deal_id FROM o1 WHERE key = 'r2')) = 'u_bo', 'unpaired: the import default');
  PERFORM pg_temp.is((SELECT owner_user_id FROM public.deals WHERE id = (SELECT deal_id FROM o1 WHERE key = 'r3')) = 'u_bo', 'no owner: the import default');
  PERFORM pg_temp.is((SELECT count(*) FROM public.crm_sync_issues WHERE run_id = run AND kind = 'owner_defaulted') = 2, 'two issues');
  SELECT * INTO iss FROM public.crm_sync_issues WHERE run_id = run AND kind = 'owner_defaulted' AND remote_id = 'r2';
  PERFORM pg_temp.is(iss.object = 'deal' AND iss.connection_id = conn AND iss.sellton_id = (SELECT deal_id FROM o1 WHERE key = 'r2')
                     AND iss.reason::jsonb = '{"code": "owner_defaulted", "from": "import", "owner_remote_id": "pd-77", "user_id": "u_bo"}'::jsonb,
                     'the issue: ' || iss.reason);
  -- the same page again: answered, no second issue
  PERFORM public.crm_import_deals(a, imp, jsonb_build_array(jsonb_build_object('key', 'r3', 'company_id', co[3])));
  PERFORM pg_temp.is((SELECT count(*) FROM public.crm_sync_issues WHERE run_id = run AND kind = 'owner_defaulted') = 2, 'no issue twice');

  -- the connection's default owner Cy; no import default
  PERFORM pg_temp.is(public.set_crm_connection_default_owner(a, conn, ' u_cy ') = 'u_cy', 'the setter answers the owner');
  INSERT INTO public.crm_sync_runs (organization_id, connection_id, mode, objects) VALUES (a, conn, 'first_import', ARRAY['deal'])
  RETURNING id INTO run;
  INSERT INTO public.crm_imports (organization_id, kind, object, status, run_id, created_by)
  VALUES (a, 'import', 'deal', 'running', run, 'u_ada') RETURNING id INTO imp;
  SELECT * INTO r FROM public.crm_import_deals(a, imp, jsonb_build_array(jsonb_build_object('key', 'r4', 'company_id', co[4], 'owner_user_id', 'u_out')));
  PERFORM pg_temp.is(r.created AND (SELECT owner_user_id FROM public.deals WHERE id = r.deal_id) = 'u_cy', 'unpaired: the connection default');
  PERFORM pg_temp.is((SELECT reason::jsonb->>'from' FROM public.crm_sync_issues WHERE run_id = run AND remote_id = 'r4') = 'connection', 'from the connection');
  -- an import default that is not a member counts as none
  UPDATE public.crm_imports SET default_owner_user_id = 'u_b1' WHERE id = imp;
  SELECT * INTO r FROM public.crm_import_deals(a, imp, jsonb_build_array(jsonb_build_object('key', 'r5', 'company_id', co[5])));
  PERFORM pg_temp.is((SELECT owner_user_id FROM public.deals WHERE id = r.deal_id) = 'u_cy', 'a foreign import default is none');

  -- no default, no importer: owner_missing, no deal; a paired owner still lands
  PERFORM pg_temp.is(public.set_crm_connection_default_owner(a, conn, NULL) IS NULL, 'cleared');
  PERFORM pg_temp.is((SELECT default_owner_user_id FROM public.crm_connections WHERE id = conn) IS NULL, 'cleared, stored');
  INSERT INTO public.crm_sync_runs (organization_id, connection_id, mode, objects) VALUES (a, conn, 'first_import', ARRAY['deal'])
  RETURNING id INTO run;
  INSERT INTO public.crm_imports (organization_id, kind, object, status, run_id) VALUES (a, 'import', 'deal', 'running', run) RETURNING id INTO imp;
  CREATE TEMP TABLE o3 ON COMMIT DROP AS SELECT * FROM public.crm_import_deals(a, imp, jsonb_build_array(
    jsonb_build_object('key', 'r6', 'company_id', co[6], 'owner_user_id', 'u_out'),
    jsonb_build_object('key', 'r7', 'company_id', co[7], 'owner_user_id', 'u_ada')));
  PERFORM pg_temp.is((SELECT NOT created AND skip_reason = 'owner_missing' AND deal_id IS NULL FROM o3 WHERE key = 'r6'), 'owner_missing');
  PERFORM pg_temp.is(NOT EXISTS (SELECT 1 FROM public.deals WHERE company_id = co[6]), 'no deal without an owner');
  PERFORM pg_temp.is((SELECT owner_user_id FROM public.deals WHERE id = (SELECT deal_id FROM o3 WHERE key = 'r7')) = 'u_ada', 'paired lands');
  -- the importer, today's rule: no issue
  UPDATE public.crm_imports SET created_by = 'u_ada' WHERE id = imp;
  SELECT * INTO r FROM public.crm_import_deals(a, imp, jsonb_build_array(jsonb_build_object('key', 'r8', 'company_id', co[8])));
  PERFORM pg_temp.is((SELECT owner_user_id FROM public.deals WHERE id = r.deal_id) = 'u_ada', 'the importer');
  PERFORM pg_temp.is(NOT EXISTS (SELECT 1 FROM public.crm_sync_issues WHERE run_id = run), 'the importer writes no issue');
  -- an importer who is not a member: who made the connection, when a member
  UPDATE public.crm_connections SET created_by = 'u_cy' WHERE id = conn;
  UPDATE public.crm_imports SET created_by = 'u_out' WHERE id = imp;
  SELECT * INTO r FROM public.crm_import_deals(a, imp, jsonb_build_array(jsonb_build_object('key', 'r9', 'company_id', co[9])));
  PERFORM pg_temp.is(r.created AND (SELECT owner_user_id FROM public.deals WHERE id = r.deal_id) = 'u_cy', 'a non-member importer: the connection''s maker');

  -- the setter's refusals
  BEGIN
    PERFORM public.set_crm_connection_default_owner(a, conn, 'u_b1');
    RAISE EXCEPTION 'a non-member must be refused';
  EXCEPTION WHEN SQLSTATE '22023' THEN
    GET STACKED DIAGNOSTICS hint = PG_EXCEPTION_DETAIL;
    PERFORM pg_temp.is(hint = 'not_a_member', 'refusal ' || hint);
  END;
  BEGIN
    PERFORM public.set_crm_connection_default_owner('org_own_b', conn, 'u_b1');
    RAISE EXCEPTION 'another workspace''s connection must be refused';
  EXCEPTION WHEN SQLSTATE 'P0002' THEN NULL;
  END;
END;
$$;

-- 2. A sync: a new unpaired owner takes the connection's default and writes an issue; owner_missing; a deal that is there ------
DO $$
DECLARE
  a TEXT := 'org_own_a';
  c public.crm_connections; bare UUID; run UUID; pipe UUID; co1 UUID; co2 UUID; co3 UUID; co4 UUID; co5 UUID; run2 UUID; r RECORD; d UUID;
BEGIN
  c := public.crm_connect(a, 'pipedrive', '7001', 'api_token', '{}', 'u_ada');
  UPDATE public.crm_connections SET status = 'active' WHERE id = c.id;
  INSERT INTO public.crm_connections (organization_id, provider, status, auth_type) VALUES (a, 'hubspot', 'active', 'oauth')
  RETURNING id INTO bare;
  pipe := public.ensure_crm_default_pipeline(a);
  INSERT INTO public.companies (organization_id, name) VALUES (a, 'Sync 1') RETURNING id INTO co1;
  INSERT INTO public.companies (organization_id, name) VALUES (a, 'Sync 2') RETURNING id INTO co2;
  INSERT INTO public.companies (organization_id, name) VALUES (a, 'Sync 3') RETURNING id INTO co3;
  INSERT INTO public.companies (organization_id, name) VALUES (a, 'Sync 4') RETURNING id INTO co4;
  PERFORM public.set_crm_connection_default_owner(a, c.id, 'u_bo');
  INSERT INTO public.crm_sync_runs (organization_id, connection_id, mode, objects) VALUES (a, c.id, 'poll', ARRAY['deal']) RETURNING id INTO run;

  SELECT * INTO r FROM public.crm_sync_deals(a, c.id, run, jsonb_build_array(jsonb_build_object(
    'key', 's1', 'company_id', co1, 'pipeline_id', pipe, 'status', 'open', 'owner_user_id', NULL, 'owner_remote_id', 'pd-9', 'write_owner', true)));
  PERFORM pg_temp.is(r.created AND (SELECT owner_user_id FROM public.deals WHERE id = r.deal_id) = 'u_bo', 'sync: the connection default');
  PERFORM pg_temp.is((SELECT reason::jsonb FROM public.crm_sync_issues WHERE run_id = run AND remote_id = 's1' AND kind = 'owner_defaulted')
                     = '{"code": "owner_defaulted", "from": "connection", "owner_remote_id": "pd-9", "user_id": "u_bo"}'::jsonb, 'sync issue');
  SELECT * INTO r FROM public.crm_sync_deals(a, c.id, run, jsonb_build_array(jsonb_build_object(
    'key', 's2', 'company_id', co2, 'pipeline_id', pipe, 'status', 'open', 'owner_user_id', 'u_cy', 'write_owner', true)));
  d := r.deal_id;
  PERFORM pg_temp.is((SELECT owner_user_id FROM public.deals WHERE id = d) = 'u_cy', 'sync: paired');
  -- the deal is there; its CRM owner moves to someone nobody is paired with: the default, and an issue
  PERFORM public.crm_sync_deals(a, c.id, run, jsonb_build_array(jsonb_build_object(
    'key', 's2', 'deal_id', d, 'owner_user_id', NULL, 'owner_remote_id', 'pd-10', 'write_owner', true)));
  PERFORM pg_temp.is((SELECT owner_user_id FROM public.deals WHERE id = d) = 'u_bo', 'sync update: the default');
  PERFORM pg_temp.is((SELECT count(*) FROM public.crm_sync_issues WHERE run_id = run AND kind = 'owner_defaulted') = 2, 'two sync issues');
  -- the next pull sends the same unpaired owner: nothing new to tell
  PERFORM public.crm_sync_deals(a, c.id, run, jsonb_build_array(jsonb_build_object(
    'key', 's2', 'deal_id', d, 'owner_user_id', NULL, 'owner_remote_id', 'pd-10', 'write_owner', true)));
  PERFORM pg_temp.is((SELECT count(*) FROM public.crm_sync_issues WHERE run_id = run AND kind = 'owner_defaulted') = 2, 'told once');
  -- a row that does not write its owner keeps it, and writes no issue
  PERFORM public.crm_sync_deals(a, c.id, run, jsonb_build_array(jsonb_build_object('key', 's2', 'deal_id', d, 'name', 'Renamed')));
  PERFORM pg_temp.is((SELECT owner_user_id FROM public.deals WHERE id = d) = 'u_bo', 'owner kept');
  PERFORM pg_temp.is((SELECT count(*) FROM public.crm_sync_issues WHERE run_id = run AND kind = 'owner_defaulted') = 2, 'no issue without an owner write');
  -- no default: a new deal takes who connected; a deal that is there keeps its owner
  PERFORM public.set_crm_connection_default_owner(a, c.id, NULL);
  SELECT * INTO r FROM public.crm_sync_deals(a, c.id, run, jsonb_build_array(jsonb_build_object(
    'key', 's3', 'company_id', co3, 'pipeline_id', pipe, 'status', 'open', 'owner_user_id', 'u_out', 'write_owner', true)));
  PERFORM pg_temp.is(r.created AND (SELECT owner_user_id FROM public.deals WHERE id = r.deal_id) = 'u_ada', 'sync: who connected');
  PERFORM public.crm_sync_deals(a, c.id, run, jsonb_build_array(jsonb_build_object('key', 's2', 'deal_id', d, 'owner_user_id', 'u_out', 'write_owner', true)));
  PERFORM pg_temp.is((SELECT owner_user_id FROM public.deals WHERE id = d) = 'u_bo', 'kept without a default, never emptied');
  -- a run of an import whose maker is not a member: who connected
  INSERT INTO public.companies (organization_id, name) VALUES (a, 'Sync 5') RETURNING id INTO co5;
  INSERT INTO public.crm_sync_runs (organization_id, connection_id, mode, objects) VALUES (a, c.id, 'first_import', ARRAY['deal'])
  RETURNING id INTO run2;
  INSERT INTO public.crm_imports (organization_id, kind, object, status, run_id, created_by) VALUES (a, 'import', 'deal', 'running', run2, 'u_out');
  SELECT * INTO r FROM public.crm_sync_deals(a, c.id, run2, jsonb_build_array(jsonb_build_object(
    'key', 's5', 'company_id', co5, 'pipeline_id', pipe, 'status', 'open')));
  PERFORM pg_temp.is(r.created AND (SELECT owner_user_id FROM public.deals WHERE id = r.deal_id) = 'u_ada', 'sync: a non-member importer, who connected');
  -- a connection nobody made and no default: owner_missing
  SELECT * INTO r FROM public.crm_sync_deals(a, bare, NULL, jsonb_build_array(jsonb_build_object(
    'key', 's4', 'company_id', co4, 'pipeline_id', pipe, 'status', 'open')));
  PERFORM pg_temp.is(NOT r.created AND r.skip_reason = 'owner_missing' AND r.deal_id IS NULL, 'sync owner_missing: ' || COALESCE(r.skip_reason, 'none'));
  PERFORM pg_temp.is(NOT EXISTS (SELECT 1 FROM public.deals WHERE company_id = co4), 'no owner-less synced deal');
END;
$$;

CREATE TEMP TABLE own_ids (k TEXT PRIMARY KEY, id UUID) ON COMMIT DROP;

-- 3. The account map: two deals, three people, touches from two members --------------------------------------------------------
DO $$
DECLARE
  a TEXT := 'org_own_a';
  co UUID; p_up UUID; pipe UUID; p1 UUID; p2 UUID; p3 UUID; d1 UUID; d2 UUID; tk UUID; m JSONB; x JSONB; n INTEGER;
BEGIN
  pipe := public.ensure_crm_default_pipeline(a);
  INSERT INTO public.pipelines (organization_id, name, kind) VALUES (a, 'Upsell map', 'upsell') RETURNING id INTO p_up;
  INSERT INTO public.companies (organization_id, name) VALUES (a, 'Map GmbH') RETURNING id INTO co;
  -- 350's projection makes deals from people's stages; this map's deals are made by hand below
  ALTER TABLE public.contacts DISABLE TRIGGER trg_sync_crm_deal_from_contact_stage;
  ALTER TABLE public.company_contacts DISABLE TRIGGER trg_sync_crm_deal_from_company_contact;
  INSERT INTO public.contacts (organization_id, name, pipeline_stage, headline, linkedin_url, created_at)
  VALUES (a, 'Ann Map', 'LEAD', 'CFO', 'https://linkedin.com/in/ann', now() - interval '30 days') RETURNING id INTO p1;
  INSERT INTO public.contacts (organization_id, name, pipeline_stage, created_at, last_reply_at, last_reply_sentiment)
  VALUES (a, 'Ben Map', 'APPOINTMENT_SCHEDULED', now() - interval '20 days', now() - interval '2 days', 'positive') RETURNING id INTO p2;
  INSERT INTO public.contacts (organization_id, name, pipeline_stage, created_at)
  VALUES (a, 'Cat Map', 'NOT_INTERESTED', now() - interval '40 days') RETURNING id INTO p3;
  INSERT INTO public.company_contacts (organization_id, company_id, contact_id) VALUES (a, co, p1), (a, co, p2), (a, co, p3);

  INSERT INTO public.deals (organization_id, company_id, name, stage, owner_user_id, currency, pipeline_id, source_kind,
                            primary_contact_id, nurture_enabled, created_at)
  VALUES (a, co, 'Map new', 'LEAD', 'u_ada', 'EUR', pipe, 'manual', p1, true, now() - interval '10 days') RETURNING id INTO d1;
  INSERT INTO public.deals (organization_id, company_id, name, stage, owner_user_id, currency, pipeline_id, source_kind,
                            primary_contact_id, nurture_enabled, created_at)
  VALUES (a, co, 'Map upsell', 'LEAD', 'u_bo', 'EUR', p_up, 'manual', NULL, true, now() - interval '5 days') RETURNING id INTO d2;
  -- a closed deal of the company is not on the map
  INSERT INTO public.deals (organization_id, company_id, name, stage, owner_user_id, currency, pipeline_id, source_kind,
                            primary_contact_id, closed_at, closed_by)
  VALUES (a, co, 'Map won', 'WON', 'u_cy', 'EUR', pipe, 'import', p3, now() - interval '100 days', 'import');
  INSERT INTO public.deal_people (deal_id, organization_id, contact_id, role, added_by) VALUES (d2, a, p2, 'champion', 'user')
  ON CONFLICT (deal_id, contact_id) DO UPDATE SET role = 'champion';

  -- Bo wrote to Ann on Ada's deal; Ann answered (no actor: the deal's owner Ada)
  INSERT INTO public.deal_activities (deal_id, organization_id, activity_type, actor, actor_user_id, contact_id, title, created_at)
  VALUES (d1, a, 'email_out', 'user', 'u_bo', p1, 'Email sent', now() - interval '2 days'),
         (d1, a, 'email_in', 'system', NULL, p1, 'Email received', now() - interval '1 day');
  -- Ada's LinkedIn chat with Ben
  INSERT INTO public.linkedin_threads (organization_id, owner_user_id, contact_id, unipile_chat_id, last_message_at, last_direction)
  VALUES (a, 'u_ada', p2, 'chat-map-1', now() - interval '2 days', 'inbound');
  INSERT INTO public.linkedin_messages (organization_id, user_id, unipile_chat_id, direction, occurred_at)
  VALUES (a, 'u_ada', 'chat-map-1', 'outbound', now() - interval '3 days'),
         (a, 'u_ada', 'chat-map-1', 'inbound', now() - interval '2 days');
  -- Bo's email conversation with Cat
  INSERT INTO public.conversations (contact_id, organization_id, user_id, channel_type, last_message_at)
  VALUES (p3, a, 'u_bo', 'email', now() - interval '5 days');
  -- Ann's next step
  INSERT INTO public.tasks (organization_id, title, status, contact_id, deal_id, assigned_to_user_id, task_type, due_date)
  VALUES (a, 'Call Ann', 'pending', p1, d1, 'u_bo', 'call', now() + interval '1 day') RETURNING id INTO tk;
  INSERT INTO public.tasks (organization_id, title, status, contact_id, assigned_to_user_id, task_type, due_date)
  VALUES (a, 'Done', 'completed', p1, 'u_bo', 'call', now() - interval '3 days');

  ALTER TABLE public.contacts ENABLE TRIGGER trg_sync_crm_deal_from_contact_stage;
  ALTER TABLE public.company_contacts ENABLE TRIGGER trg_sync_crm_deal_from_company_contact;

  -- the person nurture follows (Modal _resolve_contact)
  PERFORM pg_temp.is(public.crm_nurture_contact_of(a, co, p1) = p1, 'a live main person');
  PERFORM pg_temp.is(public.crm_nurture_contact_of(a, co, p3) = p2, 'a main person not live: the most advanced live one');
  PERFORM pg_temp.is(public.crm_nurture_contact_of(a, co, NULL) = p2, 'no main person: the most advanced live one');

  m := public.crm_account_map(a, co);
  PERFORM pg_temp.is(jsonb_array_length(m->'deals') = 2 AND NOT (m->'deals')::text LIKE '%Map won%' AND jsonb_array_length(m->'people') = 3, 'two deals, three people: ' || m::text);
  SELECT e INTO x FROM jsonb_array_elements(m->'deals') e WHERE e->>'id' = d1::text;
  PERFORM pg_temp.is(x->>'owner_user_id' = 'u_ada' AND x->>'primary_contact_id' = p1::text AND x->>'followed_contact_id' = p1::text
                     AND x->>'pipeline_id' = pipe::text AND x->>'name' = 'Map new', 'deal 1: ' || x::text);
  SELECT e INTO x FROM jsonb_array_elements(m->'deals') e WHERE e->>'id' = d2::text;
  PERFORM pg_temp.is(x->>'followed_contact_id' = p2::text, 'deal 2 follows Ben: ' || x::text);

  SELECT e INTO x FROM jsonb_array_elements(m->'people') e WHERE e->>'contact_id' = p1::text;
  PERFORM pg_temp.is((x->>'on_deal')::boolean AND x->>'deal_id' = d1::text AND x->>'holder_user_id' = 'u_ada' AND x->>'role' IS NOT NULL
                     AND x->>'headline' = 'CFO' AND x->>'linkedin_url' = 'https://linkedin.com/in/ann', 'Ann on deal 1: ' || x::text);
  PERFORM pg_temp.is(x->'last_touch'->>'user_id' = 'u_ada' AND x->'last_touch'->>'channel' = 'email'
                     AND x->'last_touch'->>'direction' = 'inbound', 'Ann last touch: ' || x::text);
  PERFORM pg_temp.is((x->>'sent')::int = 1 AND (x->>'received')::int = 1, 'Ann counts');
  PERFORM pg_temp.is(x->'last_reply'->>'channel' = 'email' AND x->'last_reply'->'class' = 'null'::jsonb, 'Ann reply, no class stored');
  PERFORM pg_temp.is(x->'next_step'->>'task_id' = tk::text AND x->'next_step'->>'task_type' = 'call'
                     AND x->'next_step'->>'assigned_to_user_id' = 'u_bo', 'Ann next step');
  PERFORM pg_temp.is((x->>'followed')::boolean, 'Ann followed');

  SELECT e INTO x FROM jsonb_array_elements(m->'people') e WHERE e->>'contact_id' = p2::text;
  PERFORM pg_temp.is(x->>'deal_id' = d2::text AND x->>'role' = 'champion' AND x->>'holder_user_id' = 'u_bo', 'Ben on deal 2: ' || x::text);
  PERFORM pg_temp.is(x->'last_touch'->>'user_id' = 'u_ada' AND x->'last_touch'->>'channel' = 'linkedin', 'Ben last touch');
  PERFORM pg_temp.is((x->>'sent')::int = 1 AND (x->>'received')::int = 1, 'Ben counts once, not from the thread summary');
  PERFORM pg_temp.is(x->'last_reply'->>'channel' = 'linkedin' AND x->'last_reply'->>'class' = 'positive', 'Ben reply class');
  PERFORM pg_temp.is(x->'next_step' = 'null'::jsonb AND (x->>'followed')::boolean, 'Ben followed, no step');

  SELECT e INTO x FROM jsonb_array_elements(m->'people') e WHERE e->>'contact_id' = p3::text;
  PERFORM pg_temp.is(NOT (x->>'on_deal')::boolean AND x->'deal_id' = 'null'::jsonb AND x->'holder_user_id' = 'null'::jsonb
                     AND x->'role' = 'null'::jsonb, 'Cat on no deal: ' || x::text);
  PERFORM pg_temp.is(x->'last_touch'->>'user_id' = 'u_bo' AND x->'last_touch'->>'channel' = 'email' AND x->'last_touch'->'direction' = 'null'::jsonb,
                     'Cat last touch from the conversation');
  PERFORM pg_temp.is(NOT (x->>'followed')::boolean AND (x->>'sent')::int = 0, 'Cat not followed');

  -- nurture off: nobody followed
  UPDATE public.deals SET nurture_enabled = false WHERE id IN (d1, d2);
  m := public.crm_account_map(a, co);
  SELECT count(*) INTO n FROM jsonb_array_elements(m->'people') e WHERE (e->>'followed')::boolean;
  PERFORM pg_temp.is(n = 0, 'nurture off follows nobody');

  BEGIN
    PERFORM public.crm_account_map('org_own_b', co);
    RAISE EXCEPTION 'another workspace''s company must be refused';
  EXCEPTION WHEN SQLSTATE 'P0002' THEN NULL;
  END;
  INSERT INTO own_ids VALUES ('co', co), ('p1', p1), ('p2', p2), ('p3', p3);
END;
$$;

-- 4. Who is in touch with whom: chats, first-degree marks of a member's seat, the workspace only ------------------------------
DO $$
DECLARE
  a TEXT := 'org_own_a';
  co UUID := (SELECT id FROM own_ids WHERE k = 'co');
  p1 UUID := (SELECT id FROM own_ids WHERE k = 'p1');
  p2 UUID := (SELECT id FROM own_ids WHERE k = 'p2');
  p3 UUID := (SELECT id FROM own_ids WHERE k = 'p3');
  acc_cy UUID; acc_b UUID; theirs UUID; hint TEXT; t JSONB; x JSONB; mem JSONB; v_at TEXT := '2026-12-01T10:00:00Z';
BEGIN
  INSERT INTO public.linkedin_accounts (organization_id, user_id) VALUES (a, 'u_cy') RETURNING id INTO acc_cy;
  INSERT INTO public.linkedin_accounts (organization_id, user_id) VALUES ('org_own_b', 'u_b1') RETURNING id INTO acc_b;
  INSERT INTO public.contacts (organization_id, name) VALUES ('org_own_b', 'Theirs') RETURNING id INTO theirs;
  -- Ann: a first-degree mark read from Cy's seat (one read); Cat: a mark of another workspace's seat, and an untagged one
  UPDATE public.contacts SET linkedin_signals = jsonb_build_object(
    'network_distance', jsonb_build_object('value', 1, 'source', 'unipile', 'fetched_at', v_at),
    'network_distance_account_id', jsonb_build_object('value', acc_cy::text, 'source', 'unipile', 'fetched_at', v_at)) WHERE id = p1;
  UPDATE public.contacts SET linkedin_signals = jsonb_build_object(
    'network_distance', jsonb_build_object('value', 1, 'source', 'unipile', 'fetched_at', v_at),
    'network_distance_account_id', jsonb_build_object('value', acc_b::text, 'source', 'unipile', 'fetched_at', v_at)) WHERE id = p3;
  -- a thread of another workspace on Ben, and one of somebody who is not a member
  INSERT INTO public.linkedin_threads (organization_id, owner_user_id, contact_id, unipile_chat_id, last_message_at, last_direction)
  VALUES ('org_own_b', 'u_b1', p2, 'chat-theirs', now() - interval '1 hour', 'outbound'),
         (a, 'u_out', p2, 'chat-gone', now() - interval '1 hour', 'outbound');

  t := public.crm_person_touches(a, co, ARRAY[p2, p1, p3, theirs, p1], 7);
  PERFORM pg_temp.is(jsonb_array_length(t->'people') = 3 AND t->'people'->0->>'contact_id' = p2::text
                     AND t->'people'->1->>'contact_id' = p1::text, 'the asked people of the workspace, in order, once: ' || (t->'people')::text);
  -- Ben: Ada, chat
  SELECT e INTO x FROM jsonb_array_elements(t->'people') e WHERE e->>'contact_id' = p2::text;
  PERFORM pg_temp.is(jsonb_array_length(x->'members') = 1 AND x->'members'->0->>'user_id' = 'u_ada'
                     AND (x->'members'->0->>'connected')::boolean AND x->'members'->0->>'channel' = 'linkedin', 'Ben: ' || x::text);
  -- Ann: Ada (her reply on Ada's deal), Bo (wrote), Cy (first degree, no touch)
  SELECT e INTO x FROM jsonb_array_elements(t->'people') e WHERE e->>'contact_id' = p1::text;
  PERFORM pg_temp.is(jsonb_array_length(x->'members') = 3, 'Ann three members: ' || x::text);
  SELECT e INTO mem FROM jsonb_array_elements(x->'members') e WHERE e->>'user_id' = 'u_cy';
  PERFORM pg_temp.is((mem->>'connected')::boolean AND mem->'last_touch_at' = 'null'::jsonb, 'Cy first degree: ' || mem::text);
  SELECT e INTO mem FROM jsonb_array_elements(x->'members') e WHERE e->>'user_id' = 'u_bo';
  PERFORM pg_temp.is(NOT (mem->>'connected')::boolean AND mem->>'channel' = 'email', 'Bo wrote: ' || mem::text);
  -- Cat: Bo's conversation only; the other workspace's seat counts for nobody
  SELECT e INTO x FROM jsonb_array_elements(t->'people') e WHERE e->>'contact_id' = p3::text;
  PERFORM pg_temp.is(jsonb_array_length(x->'members') = 1 AND x->'members'->0->>'user_id' = 'u_bo'
                     AND NOT (x->'members'->0->>'connected')::boolean, 'Cat: ' || x::text);
  -- a mark whose seat tag is of another read: nobody's
  UPDATE public.contacts SET linkedin_signals = jsonb_set(linkedin_signals, '{network_distance,fetched_at}', '"2026-12-02T10:00:00Z"') WHERE id = p1;
  t := public.crm_person_touches(a, co, ARRAY[p1], 7);
  SELECT e INTO mem FROM jsonb_array_elements(t->'people'->0->'members') e WHERE e->>'user_id' = 'u_cy';
  PERFORM pg_temp.is(mem IS NULL, 'a stale seat tag counts for nobody');

  -- the company within the days: what members sent, and conversations; never an inbound one, never a non-member
  t := public.crm_person_touches(a, co, ARRAY[p1], 7);
  PERFORM pg_temp.is(jsonb_array_length(t->'company_recent') = 3, 'three recent: ' || (t->'company_recent')::text);
  PERFORM pg_temp.is(NOT EXISTS (SELECT 1 FROM jsonb_array_elements(t->'company_recent') e WHERE e->>'user_id' = 'u_out'),
                     'no non-member');
  PERFORM pg_temp.is(EXISTS (SELECT 1 FROM jsonb_array_elements(t->'company_recent') e
                             WHERE e->>'user_id' = 'u_bo' AND e->>'contact_id' = p1::text AND e->>'channel' = 'email'), 'Bo to Ann');
  PERFORM pg_temp.is(EXISTS (SELECT 1 FROM jsonb_array_elements(t->'company_recent') e
                             WHERE e->>'user_id' = 'u_ada' AND e->>'contact_id' = p2::text AND e->>'channel' = 'linkedin'), 'Ada to Ben');
  t := public.crm_person_touches(a, co, ARRAY[p1], 4);
  PERFORM pg_temp.is(jsonb_array_length(t->'company_recent') = 2, 'four days leave Cat''s conversation out: ' || (t->'company_recent')::text);
  t := public.crm_person_touches(a, NULL, ARRAY[p1], 7);
  PERFORM pg_temp.is(t->'company_recent' = '[]'::jsonb, 'no company, no recent');
  -- another workspace sees nothing of this one
  t := public.crm_person_touches('org_own_b', NULL, ARRAY[p1, p2], 7);
  PERFORM pg_temp.is(t->'people' = '[]'::jsonb, 'another workspace: ' || t::text);
  t := public.crm_person_touches('org_own_b', NULL, ARRAY[theirs], 7);
  PERFORM pg_temp.is(t->'people'->0->'members' = '[]'::jsonb, 'their own person has no member of ours');
  -- the caps
  BEGIN
    PERFORM public.crm_person_touches(a, co, (SELECT array_agg(gen_random_uuid()) FROM generate_series(1, 201)), 7);
    RAISE EXCEPTION '201 people must be refused';
  EXCEPTION WHEN SQLSTATE '22023' THEN
    GET STACKED DIAGNOSTICS hint = PG_EXCEPTION_DETAIL;
    PERFORM pg_temp.is(hint = 'too_many_contacts', 'refusal ' || hint);
  END;
  PERFORM public.crm_person_touches(a, co, (SELECT array_agg(gen_random_uuid()) FROM generate_series(1, 200)), 90);
  BEGIN
    PERFORM public.crm_person_touches(a, co, ARRAY[p1], 91);
    RAISE EXCEPTION '91 days must be refused';
  EXCEPTION WHEN SQLSTATE '22023' THEN
    GET STACKED DIAGNOSTICS hint = PG_EXCEPTION_DETAIL;
    PERFORM pg_temp.is(hint = 'days_out_of_range', 'refusal ' || hint);
  END;
  BEGIN
    PERFORM public.crm_person_touches(a, co, ARRAY[p1], 0);
    RAISE EXCEPTION '0 days must be refused';
  EXCEPTION WHEN SQLSTATE '22023' THEN NULL;
  END;
  BEGIN
    PERFORM public.crm_person_touches('org_own_b', co, ARRAY[theirs], 7);
    RAISE EXCEPTION 'another workspace''s company must be refused';
  EXCEPTION WHEN SQLSTATE 'P0002' THEN NULL;
  END;
END;
$$;

-- 5. Service role only --------------------------------------------------------------------------------------------------------
DO $$
DECLARE f TEXT;
BEGIN
  FOREACH f IN ARRAY ARRAY['public.set_crm_connection_default_owner(text, uuid, text)', 'public.crm_owner_defaulted_reason(text, text, text)',
                           'public.crm_import_deals(text, uuid, jsonb)', 'public.crm_sync_deals(text, uuid, uuid, jsonb)',
                           'public.crm_member_touches(text, uuid[])', 'public.crm_nurture_contact_of(text, uuid, uuid)',
                           'public.crm_account_map(text, uuid)', 'public.crm_person_touches(text, uuid, uuid[], integer)'] LOOP
    PERFORM pg_temp.is(NOT has_function_privilege('anon', f, 'EXECUTE') AND NOT has_function_privilege('authenticated', f, 'EXECUTE')
                       AND has_function_privilege('service_role', f, 'EXECUTE'), 'grants of ' || f);
  END LOOP;
END;
$$;

ROLLBACK;
