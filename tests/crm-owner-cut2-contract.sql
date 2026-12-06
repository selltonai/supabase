\set ON_ERROR_STOP on

-- 526 and 527 (CRM deal owner, cut 2, DB-2): collaborators and holders. A disposable database only; everything rolls back.
BEGIN;
SET LOCAL TIME ZONE 'UTC';

INSERT INTO public.organization (id, name) VALUES ('org_c2_a', 'Cut2 A'), ('org_c2_b', 'Cut2 B');
INSERT INTO public."user" (id, email) VALUES ('c2_ada', 'ada.lovelace@example.com'), ('c2_bo', 'bo@example.com'),
  ('c2_cy', 'cy@example.com'), ('c2_dan', 'dan@example.com'), ('c2_out', 'out@example.com'), ('c2_b1', 'b1@example.com');
INSERT INTO public.user_organizations (user_id, organization_id, role) VALUES
  ('c2_ada', 'org_c2_a', 'org:admin'), ('c2_bo', 'org_c2_a', 'org:member'), ('c2_cy', 'org_c2_a', 'org:member'),
  ('c2_dan', 'org_c2_a', 'org:member'), ('c2_b1', 'org_c2_b', 'org:admin');
-- stage's user_profiles, as far as 526 reads it (the core fixtures lack it)
CREATE TABLE IF NOT EXISTS public.user_profiles (user_id text, organization_id text);
ALTER TABLE public.user_profiles ADD COLUMN IF NOT EXISTS display_name text;

CREATE FUNCTION pg_temp.is(p_ok BOOLEAN, p_what TEXT) RETURNS VOID LANGUAGE plpgsql AS $$
BEGIN
  IF p_ok IS NOT TRUE THEN RAISE EXCEPTION 'failed: %', p_what; END IF;
END;
$$;
CREATE FUNCTION pg_temp.task(p_contact uuid, p_deal uuid, p_user text, p_status text DEFAULT 'pending') RETURNS uuid LANGUAGE sql AS $$
  INSERT INTO public.tasks (organization_id, title, status, contact_id, deal_id, company_id, assigned_to_user_id, task_type)
  SELECT d.organization_id, 'Follow up', p_status::public.task_status, p_contact, p_deal, d.company_id, p_user, 'nurture_reminder'
    FROM public.deals d WHERE d.id = p_deal
  RETURNING id
$$;
CREATE FUNCTION pg_temp.cancelled_for(p_task uuid) RETURNS text LANGUAGE sql AS $$
  SELECT CASE WHEN t.status::text = 'cancelled' AND t.metadata->>'cancel_reason' = 'holder_changed' THEN t.metadata->>'recreate_for' END
    FROM public.tasks t WHERE t.id = p_task
$$;
CREATE TEMP TABLE c2 (k text PRIMARY KEY, id uuid) ON COMMIT DROP;

DO $$
DECLARE
  a TEXT := 'org_c2_a';
  co UUID; co2 UUID; pipe UUID; p_up UUID; p1 UUID; p2 UUID; p3 UUID; p4 UUID; dA UUID; dB UUID; dC UUID;
  t1 UUID; t1s UUID; t2 UUID; t5 UUID; t6 UUID; t7 UUID; t8 UUID; r JSONB; hint TEXT; n INTEGER;
BEGIN
  pipe := public.ensure_crm_default_pipeline(a);
  INSERT INTO public.pipelines (organization_id, name, kind) VALUES (a, 'Upsell c2', 'upsell') RETURNING id INTO p_up;
  INSERT INTO public.companies (organization_id, name) VALUES (a, 'Cut2 GmbH') RETURNING id INTO co;
  INSERT INTO public.companies (organization_id, name) VALUES (a, 'Cut2 Two') RETURNING id INTO co2;
  ALTER TABLE public.contacts DISABLE TRIGGER trg_sync_crm_deal_from_contact_stage;
  ALTER TABLE public.company_contacts DISABLE TRIGGER trg_sync_crm_deal_from_company_contact;
  INSERT INTO public.contacts (organization_id, name) VALUES (a, 'Pia') RETURNING id INTO p1;
  INSERT INTO public.contacts (organization_id, name) VALUES (a, 'Quin') RETURNING id INTO p2;
  INSERT INTO public.contacts (organization_id, name) VALUES (a, 'Rae') RETURNING id INTO p3;
  INSERT INTO public.contacts (organization_id, name) VALUES (a, 'Sol') RETURNING id INTO p4;
  INSERT INTO public.company_contacts (organization_id, company_id, contact_id) VALUES (a, co, p1), (a, co, p2), (a, co, p3), (a, co2, p4);
  INSERT INTO public.deals (organization_id, company_id, name, stage, owner_user_id, currency, pipeline_id, source_kind, primary_contact_id, last_activity_at)
  VALUES (a, co, 'Deal A', 'LEAD', 'c2_bo', 'EUR', pipe, 'manual', p1, now() - interval '2 days') RETURNING id INTO dA;
  INSERT INTO public.deals (organization_id, company_id, name, stage, owner_user_id, currency, pipeline_id, source_kind, primary_contact_id, last_activity_at)
  VALUES (a, co, 'Deal B', 'LEAD', 'c2_bo', 'EUR', p_up, 'manual', p3, now() - interval '3 days') RETURNING id INTO dB;
  INSERT INTO public.deals (organization_id, company_id, name, stage, owner_user_id, currency, pipeline_id, source_kind, primary_contact_id)
  VALUES (a, co2, 'Deal C', 'LEAD', 'c2_ada', 'EUR', pipe, 'manual', p4) RETURNING id INTO dC;
  INSERT INTO public.deal_people (deal_id, organization_id, contact_id, role, added_by) VALUES (dA, a, p2, 'user', 'user'), (dB, a, p2, 'user', 'user')
  ON CONFLICT (deal_id, contact_id) DO NOTHING;
  ALTER TABLE public.contacts ENABLE TRIGGER trg_sync_crm_deal_from_contact_stage;
  ALTER TABLE public.company_contacts ENABLE TRIGGER trg_sync_crm_deal_from_company_contact;
  INSERT INTO c2 VALUES ('co', co), ('p1', p1), ('p2', p2), ('dA', dA), ('dB', dB);

  -- 1. the holder is the owner; one lasting holder per person per company
  PERFORM pg_temp.is(public.crm_holder_of(a, co, p1) = 'c2_bo', 'the owner holds by default');
  PERFORM pg_temp.is(public.crm_holder_of(a, co2, p1) IS NULL, 'no open deal, no holder');
  INSERT INTO public.person_holders (organization_id, company_id, contact_id, user_id) VALUES (a, co, p4, 'c2_cy');
  BEGIN
    INSERT INTO public.person_holders (organization_id, company_id, contact_id, user_id) VALUES (a, co, p4, 'c2_dan');
    RAISE EXCEPTION 'a second lasting holder must be refused';
  EXCEPTION WHEN unique_violation THEN NULL;
  END;
  DELETE FROM public.person_holders WHERE contact_id = p4;

  -- 2. give: the holder, the collaborator, the old holder's open task cancelled for the new one; a queued send stays
  t1 := pg_temp.task(p1, dA, 'c2_bo');
  t1s := pg_temp.task(p1, dA, 'c2_bo', 'scheduled');
  r := public.crm_give_person(a, co, p1, 'c2_cy', 'c2_ada', NULL, true);
  PERFORM pg_temp.is(public.crm_holder_of(a, co, p1) = 'c2_cy' AND r->>'holder' = 'c2_cy', 'given: ' || r::text);
  PERFORM pg_temp.is(EXISTS (SELECT 1 FROM public.deal_collaborators WHERE deal_id = dA AND user_id = 'c2_cy' AND added_by = 'c2_ada'),
                     'giving adds the collaborator');
  PERFORM pg_temp.is(NOT EXISTS (SELECT 1 FROM public.deal_collaborators WHERE deal_id = dB AND user_id = 'c2_cy'), 'only where the person is');
  PERFORM pg_temp.is(pg_temp.cancelled_for(t1) = 'c2_cy' AND r->'cancelled_task_ids' = jsonb_build_array(t1), 'old holder''s task: ' || r::text);
  PERFORM pg_temp.is((SELECT status::text FROM public.tasks WHERE id = t1s) = 'scheduled', 'a queued send is left alone');
  PERFORM pg_temp.is(EXISTS (SELECT 1 FROM public.deal_activities WHERE deal_id = dA AND activity_type = 'person_given' AND contact_id = p1
                             AND actor_user_id = 'c2_ada' AND metadata->>'user_id' = 'c2_cy')
                     AND EXISTS (SELECT 1 FROM public.deal_activities WHERE deal_id = dA AND activity_type = 'collaborator_added'), 'activities');

  -- 3. take back: the owner again; the receiver's task cancelled for the owner
  t2 := pg_temp.task(p1, dA, 'c2_cy');
  r := public.crm_take_person_back(a, co, p1, 'c2_ada', true);
  PERFORM pg_temp.is(public.crm_holder_of(a, co, p1) = 'c2_bo' AND r->>'holder' = 'c2_bo', 'taken back: ' || r::text);
  PERFORM pg_temp.is(pg_temp.cancelled_for(t2) = 'c2_bo', 'cy''s task goes back to bo');
  PERFORM pg_temp.is(EXISTS (SELECT 1 FROM public.deal_activities WHERE deal_id = dA AND activity_type = 'person_taken_back'), 'taken back activity');
  r := public.crm_take_person_back(a, co, p1, 'c2_ada', true);
  PERFORM pg_temp.is(r->'people' = '[]'::jsonb AND r->'cancelled_task_ids' = '[]'::jsonb, 'nothing to take back twice');

  -- 4. a give for one task; several open deals hold the person: the receiver helps on both
  t5 := pg_temp.task(p2, dA, 'c2_bo');
  r := public.crm_give_person(a, co, p2, 'c2_dan', 'c2_bo', t5);
  PERFORM pg_temp.is(public.crm_holder_for_task(a, t5) = 'c2_dan', 'for that task: dan');
  PERFORM pg_temp.is(public.crm_holder_of(a, co, p2) = 'c2_bo', 'the lasting holder unchanged');
  PERFORM pg_temp.is(pg_temp.cancelled_for(t5) = 'c2_dan', 'that task is made again for dan');
  PERFORM pg_temp.is((SELECT count(*) FROM public.deal_collaborators WHERE user_id = 'c2_dan' AND deal_id IN (dA, dB)) = 2, 'dan helps on both deals');
  BEGIN
    PERFORM public.crm_give_person(a, co, p1, 'c2_dan', 'c2_bo', t5);
    RAISE EXCEPTION 'a task about another person must be refused';
  EXCEPTION WHEN SQLSTATE '22023' THEN
    GET STACKED DIAGNOSTICS hint = PG_EXCEPTION_DETAIL;
    PERFORM pg_temp.is(hint = 'task_not_about_person', 'refusal ' || hint);
  END;

  -- 5. the account map: the real holder and the open task-only holders
  t6 := pg_temp.task(p2, dA, 'c2_bo');
  PERFORM public.crm_give_person(a, co, p2, 'c2_cy', 'c2_bo', t6);
  t7 := pg_temp.task(p2, dA, 'c2_cy');   -- the task made again for cy, still open
  UPDATE public.person_holders SET task_only_id = t7 WHERE task_only_id = t6;
  PERFORM public.crm_give_person(a, co, p1, 'c2_cy', 'c2_ada', NULL, true);
  r := public.crm_account_map(a, co);
  PERFORM pg_temp.is((SELECT e->>'holder_user_id' FROM jsonb_array_elements(r->'people') e WHERE e->>'contact_id' = p1::text) = 'c2_cy',
                     'map holder of Pia: ' || r::text);
  PERFORM pg_temp.is((SELECT e->'task_only_holders' FROM jsonb_array_elements(r->'people') e WHERE e->>'contact_id' = p2::text)
                     = jsonb_build_array(jsonb_build_object('task_id', t7, 'user_id', 'c2_cy')), 'map task-only holders (open only)');
  PERFORM pg_temp.is((SELECT e->>'holder_user_id' FROM jsonb_array_elements(r->'people') e WHERE e->>'contact_id' = p2::text) = 'c2_bo',
                     'map holder of Quin');

  -- 6. removing a collaborator: still on another open deal there, nothing goes back; off the last, the people go back
  PERFORM public.crm_give_person(a, co, p3, 'c2_cy', 'c2_bo');   -- cy now helps on deal B too
  t8 := pg_temp.task(p3, dB, 'c2_cy');
  r := public.crm_remove_collaborator(a, dB, 'c2_cy', 'c2_bo');
  PERFORM pg_temp.is(r->'people' = '[]'::jsonb AND public.crm_holder_of(a, co, p3) = 'c2_cy', 'still on deal A: kept: ' || r::text);
  r := public.crm_remove_collaborator(a, dA, 'c2_cy', 'c2_bo');
  PERFORM pg_temp.is(public.crm_holder_of(a, co, p3) = 'c2_bo' AND public.crm_holder_of(a, co, p1) = 'c2_bo', 'people back: ' || r::text);
  PERFORM pg_temp.is(r->'cancelled_task_ids' ? t8::text AND pg_temp.cancelled_for(t8) = 'c2_bo', 'task cancelled for bo');
  PERFORM pg_temp.is(jsonb_array_length(r->'people') = 3 AND NOT EXISTS (SELECT 1 FROM public.person_holders WHERE user_id = 'c2_cy' AND company_id = co),
                     'Pia, Rae and the task-only Quin back: ' || r::text);
  PERFORM pg_temp.is(pg_temp.cancelled_for(t7) = 'c2_bo', 'the task-only task goes back to bo');
  PERFORM pg_temp.is(EXISTS (SELECT 1 FROM public.deal_activities WHERE deal_id = dA AND activity_type = 'collaborator_removed'), 'removed activity');

  -- 7. a member leaving across several deals and companies
  PERFORM public.crm_give_person(a, co2, p4, 'c2_dan', 'c2_ada');
  t1 := pg_temp.task(p4, dC, 'c2_dan');
  r := public.crm_member_left(a, 'c2_dan');
  PERFORM pg_temp.is(NOT EXISTS (SELECT 1 FROM public.deal_collaborators WHERE user_id = 'c2_dan')
                     AND NOT EXISTS (SELECT 1 FROM public.person_holders WHERE user_id = 'c2_dan'), 'dan is on no deal: ' || r::text);
  PERFORM pg_temp.is(public.crm_holder_of(a, co2, p4) = 'c2_ada' AND pg_temp.cancelled_for(t1) = 'c2_ada' AND r->'cancelled_task_ids' ? t1::text
                     AND r->'people' ? p4::text, 'Sol back with ada');
  SELECT count(*) INTO n FROM public.deal_activities WHERE activity_type = 'collaborator_removed' AND metadata->>'user_id' = 'c2_dan';
  PERFORM pg_temp.is(n = 3, 'three removes: ' || n);

  -- 8. the pipeline's named sender holds, and counts as one who helps (A6); the newest open deal counts
  INSERT INTO public.pipeline_nurture_prefs (pipeline_id, organization_id, sender_mode, sender_user_id) VALUES (p_up, a, 'named_user', 'c2_cy')
  ON CONFLICT (pipeline_id) DO UPDATE SET sender_mode = 'named_user', sender_user_id = 'c2_cy';
  PERFORM pg_temp.is(public.crm_holder_of(a, co, p3) = 'c2_cy', 'named sender holds Rae');
  UPDATE public.deals SET last_activity_at = now() - interval '1 hour' WHERE id = dA;
  UPDATE public.deals SET last_activity_at = now() - interval '2 hours' WHERE id = dB;
  PERFORM pg_temp.is(public.crm_holder_of(a, co, p2) = 'c2_bo', 'Quin: deal A is newer');
  UPDATE public.deals SET last_activity_at = now() WHERE id = dB;
  PERFORM pg_temp.is(public.crm_holder_of(a, co, p2) = 'c2_cy', 'Quin: deal B is newer now');
  PERFORM pg_temp.is(dB IN (SELECT public.crm_deals_for_user(a, 'c2_cy')) AND dA NOT IN (SELECT public.crm_deals_for_user(a, 'c2_cy')),
                     'the named sender may open deal B');
  PERFORM public.crm_add_collaborator(a, dA, 'c2_dan', 'c2_bo');
  PERFORM pg_temp.is((SELECT count(*) FROM public.crm_deals_for_user(a, 'c2_bo')) = 2
                     AND dA IN (SELECT public.crm_deals_for_user(a, 'c2_dan')), 'owner and helper');
  PERFORM pg_temp.is(NOT public.crm_add_collaborator(a, dA, 'c2_bo', 'c2_ada'), 'the owner is no collaborator');

  -- 9. members only, workspace only
  BEGIN
    PERFORM public.crm_give_person(a, co, p1, 'c2_out', 'c2_ada', NULL, true);
    RAISE EXCEPTION 'a non-member must be refused';
  EXCEPTION WHEN SQLSTATE '22023' THEN
    GET STACKED DIAGNOSTICS hint = PG_EXCEPTION_DETAIL;
    PERFORM pg_temp.is(hint = 'not_a_member', 'refusal ' || hint);
  END;
  BEGIN
    PERFORM public.crm_add_collaborator(a, dA, 'c2_b1', 'c2_ada');
    RAISE EXCEPTION 'another workspace''s member must be refused';
  EXCEPTION WHEN SQLSTATE '22023' THEN NULL;
  END;
  BEGIN
    PERFORM public.crm_add_collaborator(a, dA, 'c2_cy', 'c2_b1');
    RAISE EXCEPTION 'an actor of another workspace must be refused';
  EXCEPTION WHEN SQLSTATE '22023' THEN
    GET STACKED DIAGNOSTICS hint = PG_EXCEPTION_DETAIL;
    PERFORM pg_temp.is(hint = 'actor_not_a_member', 'refusal ' || hint);
  END;
  BEGIN
    PERFORM public.crm_give_person('org_c2_b', co, p1, 'c2_b1', 'c2_b1');
    RAISE EXCEPTION 'another workspace''s person must be refused';
  EXCEPTION WHEN SQLSTATE 'P0002' THEN NULL;
  END;
  BEGIN
    PERFORM public.crm_remove_collaborator('org_c2_b', dA, 'c2_dan', NULL);
    RAISE EXCEPTION 'another workspace''s deal must be refused';
  EXCEPTION WHEN SQLSTATE 'P0002' THEN NULL;
  END;
  PERFORM pg_temp.is(public.crm_holder_of('org_c2_b', co, p1) IS NULL AND public.crm_holder_for_task('org_c2_b', t8) IS NULL
                     AND NOT EXISTS (SELECT public.crm_deals_for_user('org_c2_b', 'c2_bo')), 'nothing across workspaces');
  r := public.crm_member_left('org_c2_b', 'c2_cy');
  PERFORM pg_temp.is(r = '{"cancelled_task_ids": [], "people": [], "cleared_connection_ids": []}'::jsonb, 'leaving another workspace touches nothing here: ' || r::text);

  -- 10. the guard's owner name (504's projection): the workspace's display name, else the email's local part
  INSERT INTO public.user_profiles (user_id, organization_id, display_name) VALUES ('c2_ada', a, 'Ada L.'), ('c2_ada', 'org_c2_b', 'Other name');
  PERFORM pg_temp.is(public.crm_member_display_name(a, 'c2_ada') = 'Ada L.', 'display name of this workspace');
  PERFORM pg_temp.is(public.crm_member_display_name(a, 'c2_bo') = 'bo', 'else the email''s local part');
  PERFORM pg_temp.is(public.crm_sync_guard_title('owner', public.crm_member_display_name(a, 'c2_bo'))
                     = 'Sellton would have made bo the owner of this deal', 'the guard''s words');
  PERFORM pg_temp.is(pg_get_functiondef('public.project_contact_to_crm_deal(uuid)'::regprocedure) LIKE '%crm_member_display_name(v_deal.organization_id, v_new_owner)%'
                     AND pg_get_functiondef('public.project_contact_to_crm_deal(uuid)'::regprocedure) NOT LIKE '%first_name%', 'the projection reads it');
END;
$$;

-- 12. R1: a default owner who left is told; a member leaving is nobody's default owner any more
DO $$
DECLARE
  a TEXT := 'org_c2_a';
  conn UUID; pd public.crm_connections; run UUID; imp UUID; imp_done UUID; pipe UUID; co UUID; co2 UUID; co3 UUID; r RECORD; j JSONB;
BEGIN
  pipe := public.ensure_crm_default_pipeline(a);
  INSERT INTO public.companies (organization_id, name) VALUES (a, 'R1 one') RETURNING id INTO co;
  INSERT INTO public.companies (organization_id, name) VALUES (a, 'R1 two') RETURNING id INTO co2;
  INSERT INTO public.companies (organization_id, name) VALUES (a, 'R1 three') RETURNING id INTO co3;
  -- a file import whose default owner is no longer a member: the importer, and the issue
  SELECT id INTO conn FROM public.crm_ensure_csv_connection(a);
  INSERT INTO public.crm_sync_runs (organization_id, connection_id, mode, objects) VALUES (a, conn, 'first_import', ARRAY['deal']) RETURNING id INTO run;
  INSERT INTO public.crm_imports (organization_id, kind, object, status, run_id, created_by, default_owner_user_id)
  VALUES (a, 'import', 'deal', 'running', run, 'c2_ada', 'c2_out') RETURNING id INTO imp;
  SELECT * INTO r FROM public.crm_import_deals(a, imp, jsonb_build_array(jsonb_build_object('key', 'r1', 'company_id', co)));
  PERFORM pg_temp.is(r.created AND (SELECT owner_user_id FROM public.deals WHERE id = r.deal_id) = 'c2_ada', 'R1 import: the importer');
  PERFORM pg_temp.is((SELECT reason::jsonb FROM public.crm_sync_issues WHERE run_id = run AND remote_id = 'r1')
                     = '{"code": "default_owner_not_member", "from": "import", "default_user_id": "c2_out", "user_id": "c2_ada"}'::jsonb
                     AND (SELECT sellton_id FROM public.crm_sync_issues WHERE run_id = run AND remote_id = 'r1') = r.deal_id, 'R1 import issue');
  -- a sync whose connection's default owner is no longer a member: who connected, and the issue
  pd := public.crm_connect(a, 'pipedrive', 'r1-77', 'api_token', '{}', 'c2_bo');
  UPDATE public.crm_connections SET status = 'active', default_owner_user_id = 'c2_out' WHERE id = pd.id;
  INSERT INTO public.crm_sync_runs (organization_id, connection_id, mode, objects) VALUES (a, pd.id, 'poll', ARRAY['deal']) RETURNING id INTO run;
  SELECT * INTO r FROM public.crm_sync_deals(a, pd.id, run, jsonb_build_array(jsonb_build_object(
    'key', 's1', 'company_id', co2, 'pipeline_id', pipe, 'status', 'open')));
  PERFORM pg_temp.is(r.created AND (SELECT owner_user_id FROM public.deals WHERE id = r.deal_id) = 'c2_bo', 'R1 sync: who connected');
  PERFORM pg_temp.is((SELECT reason::jsonb FROM public.crm_sync_issues WHERE run_id = run AND remote_id = 's1')
                     = '{"code": "default_owner_not_member", "from": "connection", "default_user_id": "c2_out", "user_id": "c2_bo"}'::jsonb, 'R1 sync issue');
  -- a member who leaves is nobody's default owner: the connection and the open import are cleared, a finished import kept
  PERFORM public.set_crm_connection_default_owner(a, pd.id, 'c2_dan');
  UPDATE public.crm_imports SET default_owner_user_id = 'c2_dan' WHERE id = imp;
  INSERT INTO public.crm_imports (organization_id, kind, object, status, run_id, created_by, default_owner_user_id)
  VALUES (a, 'import', 'deal', 'done', NULL, 'c2_ada', 'c2_dan') RETURNING id INTO imp_done;
  j := public.crm_member_left(a, 'c2_dan');
  PERFORM pg_temp.is(j->'cleared_connection_ids' = jsonb_build_array(pd.id), 'R1 cleared connection: ' || j::text);
  PERFORM pg_temp.is((SELECT default_owner_user_id FROM public.crm_connections WHERE id = pd.id) IS NULL
                     AND (SELECT default_owner_user_id FROM public.crm_imports WHERE id = imp) IS NULL
                     AND (SELECT default_owner_user_id FROM public.crm_imports WHERE id = imp_done) = 'c2_dan', 'R1 defaults cleared');
  -- the owner order then takes who connected, with no stale issue
  SELECT * INTO r FROM public.crm_sync_deals(a, pd.id, run, jsonb_build_array(jsonb_build_object(
    'key', 's2', 'company_id', co3, 'pipeline_id', pipe, 'status', 'open')));
  PERFORM pg_temp.is(r.created AND NOT EXISTS (SELECT 1 FROM public.crm_sync_issues WHERE run_id = run AND remote_id = 's2'), 'R1 nothing stale after');
END;
$$;

-- 13. Lane M's closed-deal reply log: crm_mailbox_record_reply (487) takes a closed deal and writes the reply row only;
--     no deal column moves. Runs where 484 and 487 are applied (stage); the shared runner leaves them out.
DO $$
DECLARE
  a TEXT := 'org_c2_a';
  co UUID; ct UUID; d UUID; mb UUID; v UUID; before public.deals; after public.deals;
BEGIN
  IF to_regclass('public.crm_mailboxes') IS NULL OR to_regprocedure(
       'public.crm_mailbox_record_reply(uuid, uuid, uuid, text, text, text, text, text, text, timestamptz)') IS NULL THEN
    RAISE NOTICE '13 skipped: 484 and 487 are not applied here';
    RETURN;
  END IF;
  INSERT INTO public.companies (organization_id, name) VALUES (a, 'Closed Co') RETURNING id INTO co;
  INSERT INTO public.contacts (organization_id, name) VALUES (a, 'Tess') RETURNING id INTO ct;
  INSERT INTO public.deals (organization_id, company_id, name, stage, owner_user_id, currency, pipeline_id, source_kind, closed_at, closed_by,
                            last_activity_at)
  VALUES (a, co, 'Closed deal', 'LOST', 'c2_bo', 'EUR', public.ensure_crm_default_pipeline(a), 'manual', now() - interval '30 days', 'owner',
          now() - interval '30 days') RETURNING id INTO d;
  INSERT INTO public.crm_mailboxes (organization_id, user_id, provider, unipile_account_id, address)
  VALUES (a, 'c2_bo', 'GOOGLE', 'acc-closed', 'bo@example.com') RETURNING id INTO mb;
  SELECT * INTO before FROM public.deals WHERE id = d;
  v := public.crm_mailbox_record_reply(mb, d, ct, 'em-closed-1', 'pv-1', '<m1@x>', '<m0@x>', 'tess@example.com', 'Re: hello');
  SELECT * INTO after FROM public.deals WHERE id = d;
  PERFORM pg_temp.is(v IS NOT NULL AND EXISTS (SELECT 1 FROM public.crm_mailbox_messages WHERE id = v AND deal_id = d AND kind = 'reply'),
                     '13 a closed deal takes the reply row');
  PERFORM pg_temp.is(to_jsonb(after) = to_jsonb(before), '13 no deal column moves');
END;
$$;

-- 14. 528: "mine and helping" on the board (crm_board_columns_mine) and the attention list (a member's own view); an admin's
--     owner filter stays the owner
INSERT INTO public."user" (id, email) VALUES ('c2_eve', 'eve@example.com'), ('c2_fay', 'fay@example.com'), ('c2_gus', 'gus@example.com');
INSERT INTO public.user_organizations (user_id, organization_id, role) VALUES
  ('c2_eve', 'org_c2_a', 'org:member'), ('c2_fay', 'org_c2_a', 'org:member'), ('c2_gus', 'org_c2_a', 'org:member');
DO $$
DECLARE
  a TEXT := 'org_c2_a';
  pe UUID; co UUID; d UUID; n INTEGER; hint TEXT;
BEGIN
  INSERT INTO public.pipelines (organization_id, name, kind) VALUES (a, 'Scope c2', 'upsell') RETURNING id INTO pe;
  UPDATE public.pipelines SET mode = 'suggest' WHERE id = pe;
  INSERT INTO public.companies (organization_id, name) VALUES (a, 'Scope Co') RETURNING id INTO co;
  INSERT INTO public.deals (organization_id, company_id, name, stage, owner_user_id, currency, pipeline_id, source_kind)
  VALUES (a, co, 'Scope deal', 'LEAD', 'c2_bo', 'EUR', pe, 'manual') RETURNING id INTO d;   -- no main person: needs attention
  PERFORM public.crm_add_collaborator(a, d, 'c2_eve', 'c2_bo');
  INSERT INTO public.pipeline_nurture_prefs (pipeline_id, organization_id, sender_mode, sender_user_id) VALUES (pe, a, 'named_user', 'c2_fay')
  ON CONFLICT (pipeline_id) DO UPDATE SET sender_mode = 'named_user', sender_user_id = 'c2_fay';

  -- the board
  SELECT COALESCE(sum(deal_count), 0) INTO n FROM public.crm_board_columns_mine(a, pe, 'c2_eve');
  PERFORM pg_temp.is(n = 1, '528 board: the collaborator sees the deal: ' || n);
  SELECT COALESCE(sum(deal_count), 0) INTO n FROM public.crm_board_columns_mine(a, pe, 'c2_fay', NULL, NULL, 'open');
  PERFORM pg_temp.is(n = 1, '528 board: the named sender sees the deal');
  SELECT COALESCE(sum(deal_count), 0) INTO n FROM public.crm_board_columns(a, pe, 'c2_eve', NULL, NULL, 'all');
  PERFORM pg_temp.is(n = 0, '528 board: crm_board_columns''s owner filter stays the owner');
  SELECT COALESCE(sum(deal_count), 0) INTO n FROM public.crm_board_columns_mine(a, pe, 'c2_gus');
  PERFORM pg_temp.is(n = 0, '528 board: a member who does not help sees nothing');
  SELECT COALESCE(sum(deal_count), 0) INTO n FROM public.crm_board_columns(a, pe);
  PERFORM pg_temp.is(n = 1, '528 board: no owner (admin) unchanged');

  -- the attention list and its counts
  PERFORM pg_temp.is(EXISTS (SELECT 1 FROM public.crm_pipeline_attention(a, pe, 'c2_eve', 'c2_eve') x WHERE x.deal_id = d),
                     '528 attention: the collaborator''s own view');
  PERFORM pg_temp.is(NOT EXISTS (SELECT 1 FROM public.crm_pipeline_attention(a, pe, 'c2_ada', 'c2_eve')), '528 attention: an admin''s filter on eve: owner only');
  PERFORM pg_temp.is(NOT EXISTS (SELECT 1 FROM public.crm_pipeline_attention(a, pe, 'c2_gus', 'c2_gus')),
                     '528 attention: not a helper');
  PERFORM pg_temp.is((SELECT deal_count FROM public.crm_attention_counts(a, 'c2_fay', 'c2_fay', pe)) = 1
                     AND (SELECT deal_count FROM public.crm_attention_counts(a, 'c2_ada', 'c2_fay', pe)) = 0, '528 counts: own view and an admin''s filter');
  PERFORM pg_temp.is((SELECT deal_count FROM public.crm_attention_counts(a, 'c2_ada', NULL, pe)) = 1, '528 counts: admin unchanged');

  -- setting a deal aside: own or helping
  PERFORM pg_temp.is(public.dismiss_crm_attention(a, d, 'c2_eve') IS NOT NULL, '528 the collaborator sets it aside');
  BEGIN
    PERFORM public.dismiss_crm_attention(a, d, 'c2_gus');
    RAISE EXCEPTION 'a member who does not help must be refused';
  EXCEPTION WHEN SQLSTATE 'P0002' THEN NULL;
  END;
END;
$$;

-- 15. Review of #178: the account map's deal and holder come from one deal; a named sender who left sends for nobody
INSERT INTO public."user" (id, email) VALUES ('c2_hal', 'hal@example.com');
INSERT INTO public.user_organizations (user_id, organization_id, role) VALUES ('c2_hal', 'org_c2_a', 'org:member');
DO $$
DECLARE
  a TEXT := 'org_c2_a';
  co UUID; pn UUID; pq UUID; ann UUID; d_old UUID; d_new UUID; x JSONB;
BEGIN
  pn := public.ensure_crm_default_pipeline(a);
  INSERT INTO public.pipelines (organization_id, name, kind) VALUES (a, 'Agree c2', 'upsell') RETURNING id INTO pq;
  INSERT INTO public.companies (organization_id, name) VALUES (a, 'Agree Co') RETURNING id INTO co;
  ALTER TABLE public.contacts DISABLE TRIGGER trg_sync_crm_deal_from_contact_stage;
  ALTER TABLE public.company_contacts DISABLE TRIGGER trg_sync_crm_deal_from_company_contact;
  INSERT INTO public.contacts (organization_id, name) VALUES (a, 'Uma') RETURNING id INTO ann;
  INSERT INTO public.company_contacts (organization_id, company_id, contact_id) VALUES (a, co, ann);
  -- Uma is the main person of the older deal (Bo's) and on the newer one (Ada's), which has the newest activity
  INSERT INTO public.deals (organization_id, company_id, name, stage, owner_user_id, currency, pipeline_id, source_kind, primary_contact_id,
                            created_at, last_activity_at)
  VALUES (a, co, 'Agree old', 'LEAD', 'c2_bo', 'EUR', pn, 'manual', ann, now() - interval '20 days', now() - interval '10 days') RETURNING id INTO d_old;
  INSERT INTO public.deals (organization_id, company_id, name, stage, owner_user_id, currency, pipeline_id, source_kind, created_at, last_activity_at)
  VALUES (a, co, 'Agree new', 'LEAD', 'c2_ada', 'EUR', pq, 'manual', now() - interval '5 days', now() - interval '1 day') RETURNING id INTO d_new;
  INSERT INTO public.deal_people (deal_id, organization_id, contact_id, role, added_by) VALUES (d_new, a, ann, 'champion', 'user')
  ON CONFLICT (deal_id, contact_id) DO NOTHING;
  ALTER TABLE public.contacts ENABLE TRIGGER trg_sync_crm_deal_from_contact_stage;
  ALTER TABLE public.company_contacts ENABLE TRIGGER trg_sync_crm_deal_from_company_contact;
  SELECT e INTO x FROM jsonb_array_elements(public.crm_account_map(a, co)->'people') e WHERE e->>'contact_id' = ann::text;
  PERFORM pg_temp.is(x->>'deal_id' = d_new::text AND x->>'holder_user_id' = 'c2_ada' AND x->>'role' = 'champion'
                     AND x->'main' = 'false'::jsonb, '15 one deal for place and holder: ' || x::text);
  UPDATE public.deals SET last_activity_at = now() WHERE id = d_old;
  SELECT e INTO x FROM jsonb_array_elements(public.crm_account_map(a, co)->'people') e WHERE e->>'contact_id' = ann::text;
  PERFORM pg_temp.is(x->>'deal_id' = d_old::text AND x->>'holder_user_id' = 'c2_bo' AND x->'main' = 'true'::jsonb,
                     '15 the newer activity moves both: ' || x::text);

  -- a named sender who leaves the workspace sends for nobody
  INSERT INTO public.pipeline_nurture_prefs (pipeline_id, organization_id, sender_mode, sender_user_id) VALUES (pq, a, 'named_user', 'c2_hal')
  ON CONFLICT (pipeline_id) DO UPDATE SET sender_mode = 'named_user', sender_user_id = 'c2_hal';
  PERFORM pg_temp.is(d_new IN (SELECT public.crm_deals_for_user(a, 'c2_hal')), '15 the named sender may open the deal');
  DELETE FROM public.user_organizations WHERE user_id = 'c2_hal' AND organization_id = a;
  PERFORM pg_temp.is(NOT EXISTS (SELECT public.crm_deals_for_user(a, 'c2_hal')), '15 a named sender who left opens nothing');
END;
$$;

-- 16. Speed: a member who helps on 2,500 deals, holds 2,000 people and has 10,000 open tasks about them leaves in under 2 s
INSERT INTO public."user" (id, email) VALUES ('c2_zed', 'zed@example.com');
INSERT INTO public.user_organizations (user_id, organization_id, role) VALUES ('c2_zed', 'org_c2_a', 'org:member');
DO $$
DECLARE
  a TEXT := 'org_c2_a';
  pz UUID; t0 TIMESTAMPTZ; ms NUMERIC; r JSONB;
BEGIN
  INSERT INTO public.pipelines (organization_id, name, kind) VALUES (a, 'Speed c2', 'upsell') RETURNING id INTO pz;
  ALTER TABLE public.contacts DISABLE TRIGGER trg_sync_crm_deal_from_contact_stage;
  ALTER TABLE public.company_contacts DISABLE TRIGGER trg_sync_crm_deal_from_company_contact;
  CREATE TEMP TABLE spd ON COMMIT DROP AS
    SELECT n, gen_random_uuid() AS co, CASE WHEN n <= 2000 THEN gen_random_uuid() END AS ct, gen_random_uuid() AS d
      FROM generate_series(1, 2500) n;
  INSERT INTO public.companies (id, organization_id, name) SELECT co, a, 'Speed ' || n FROM spd;
  INSERT INTO public.contacts (id, organization_id, name) SELECT ct, a, 'Speed person ' || n FROM spd WHERE ct IS NOT NULL;
  INSERT INTO public.company_contacts (organization_id, company_id, contact_id) SELECT a, co, ct FROM spd WHERE ct IS NOT NULL;
  INSERT INTO public.deals (id, organization_id, company_id, name, stage, owner_user_id, currency, pipeline_id, source_kind, primary_contact_id)
  SELECT d, a, co, 'Speed deal ' || n, 'LEAD', 'c2_bo', 'EUR', pz, 'manual', ct FROM spd;
  ALTER TABLE public.contacts ENABLE TRIGGER trg_sync_crm_deal_from_contact_stage;
  ALTER TABLE public.company_contacts ENABLE TRIGGER trg_sync_crm_deal_from_company_contact;
  INSERT INTO public.deal_collaborators (deal_id, organization_id, user_id, added_by) SELECT d, a, 'c2_zed', 'c2_bo' FROM spd;
  INSERT INTO public.person_holders (organization_id, company_id, contact_id, user_id, given_by)
  SELECT a, co, ct, 'c2_zed', 'c2_bo' FROM spd WHERE ct IS NOT NULL;
  INSERT INTO public.tasks (organization_id, title, status, contact_id, deal_id, company_id, assigned_to_user_id, task_type)
  SELECT a, 'Speed task', 'pending', s.ct, s.d, s.co, 'c2_zed', 'nurture_reminder' FROM spd s, generate_series(1, 5) k WHERE s.ct IS NOT NULL;
  ANALYZE public.deals; ANALYZE public.tasks; ANALYZE public.person_holders; ANALYZE public.deal_collaborators;

  t0 := clock_timestamp();
  r := public.crm_member_left(a, 'c2_zed');
  ms := EXTRACT(EPOCH FROM clock_timestamp() - t0) * 1000;
  RAISE NOTICE '16 crm_member_left: % ms', round(ms);
  PERFORM pg_temp.is(jsonb_array_length(r->'cancelled_task_ids') = 10000 AND jsonb_array_length(r->'people') = 2000,
                     '16 the whole result: ' || jsonb_array_length(r->'cancelled_task_ids') || ' tasks');
  PERFORM pg_temp.is(NOT EXISTS (SELECT 1 FROM public.deal_collaborators WHERE user_id = 'c2_zed')
                     AND NOT EXISTS (SELECT 1 FROM public.person_holders WHERE user_id = 'c2_zed'), '16 nothing left');
  PERFORM pg_temp.is((SELECT count(*) FROM public.tasks WHERE assigned_to_user_id = 'c2_zed' AND metadata->>'recreate_for' = 'c2_bo') = 10000,
                     '16 every task for the owner');
  PERFORM pg_temp.is((SELECT count(*) FROM public.deal_activities WHERE activity_type = 'collaborator_removed' AND metadata->>'user_id' = 'c2_zed') = 2500,
                     '16 2,500 removes told');
  PERFORM pg_temp.is(ms < 2000, '16 under 2 s: ' || round(ms) || ' ms');
END;
$$;

-- 17. F1: a member gives or takes back only a person whose every open deal at the company is theirs; an admin any
INSERT INTO public."user" (id, email) VALUES ('c2_ivy', 'ivy@example.com');
INSERT INTO public.user_organizations (user_id, organization_id, role) VALUES ('c2_ivy', 'org_c2_a', 'org:member');
DO $$
DECLARE
  a TEXT := 'org_c2_a';
  co UUID; pn UUID; pq UUID; vic UUID; d_bo UUID; d_ada UUID; r JSONB; hint TEXT;
BEGIN
  pn := public.ensure_crm_default_pipeline(a);
  INSERT INTO public.pipelines (organization_id, name, kind) VALUES (a, 'Rights c2', 'upsell') RETURNING id INTO pq;
  INSERT INTO public.companies (organization_id, name) VALUES (a, 'Rights Co') RETURNING id INTO co;
  ALTER TABLE public.contacts DISABLE TRIGGER trg_sync_crm_deal_from_contact_stage;
  ALTER TABLE public.company_contacts DISABLE TRIGGER trg_sync_crm_deal_from_company_contact;
  INSERT INTO public.contacts (organization_id, name) VALUES (a, 'Vic') RETURNING id INTO vic;
  INSERT INTO public.company_contacts (organization_id, company_id, contact_id) VALUES (a, co, vic);
  INSERT INTO public.deals (organization_id, company_id, name, stage, owner_user_id, currency, pipeline_id, source_kind, primary_contact_id)
  VALUES (a, co, 'Rights Bo', 'LEAD', 'c2_bo', 'EUR', pn, 'manual', vic) RETURNING id INTO d_bo;
  INSERT INTO public.deals (organization_id, company_id, name, stage, owner_user_id, currency, pipeline_id, source_kind, primary_contact_id)
  VALUES (a, co, 'Rights Ada', 'LEAD', 'c2_ada', 'EUR', pq, 'manual', vic) RETURNING id INTO d_ada;
  ALTER TABLE public.contacts ENABLE TRIGGER trg_sync_crm_deal_from_contact_stage;
  ALTER TABLE public.company_contacts ENABLE TRIGGER trg_sync_crm_deal_from_company_contact;

  BEGIN
    PERFORM public.crm_give_person(a, co, vic, 'c2_ivy', 'c2_bo');
    RAISE EXCEPTION 'Vic is also on Ada''s deal: Bo must be refused';
  EXCEPTION WHEN SQLSTATE '42501' THEN
    GET STACKED DIAGNOSTICS hint = PG_EXCEPTION_DETAIL;
    PERFORM pg_temp.is(hint = 'not_your_person', 'F1 refusal ' || hint);
  END;
  PERFORM pg_temp.is(NOT EXISTS (SELECT 1 FROM public.person_holders WHERE contact_id = vic)
                     AND NOT EXISTS (SELECT 1 FROM public.deal_collaborators WHERE user_id = 'c2_ivy'), 'F1 nothing changed');
  -- an admin may; the receiver helps on both deals
  r := public.crm_give_person(a, co, vic, 'c2_ivy', 'c2_ada', NULL, true);
  PERFORM pg_temp.is(public.crm_holder_of(a, co, vic) = 'c2_ivy'
                     AND (SELECT count(*) FROM public.deal_collaborators WHERE user_id = 'c2_ivy' AND deal_id IN (d_bo, d_ada)) = 2, 'F1 admin gives');
  BEGIN
    PERFORM public.crm_take_person_back(a, co, vic, 'c2_bo');
    RAISE EXCEPTION 'Bo must not take Vic back from Ada''s deal';
  EXCEPTION WHEN SQLSTATE '42501' THEN NULL;
  END;
  PERFORM pg_temp.is(public.crm_holder_of(a, co, vic) = 'c2_ivy', 'F1 still Ivy''s');
  -- Ada's deal closes: now Bo owns every open deal that holds Vic, and may take him back
  UPDATE public.deals SET stage = 'WON', closed_at = now(), closed_by = 'owner' WHERE id = d_ada;
  r := public.crm_take_person_back(a, co, vic, 'c2_bo');
  PERFORM pg_temp.is(public.crm_holder_of(a, co, vic) = 'c2_bo', 'F1 the owner of every open deal takes back');
  -- the system (no actor) is not refused
  PERFORM public.crm_give_person(a, co, vic, 'c2_ivy', NULL);
  PERFORM pg_temp.is(public.crm_holder_of(a, co, vic) = 'c2_ivy', 'F1 the system gives');
END;
$$;

-- 11. Service role only
DO $$
DECLARE f TEXT;
BEGIN
  FOREACH f IN ARRAY ARRAY['public.crm_holder_of(text, uuid, uuid)', 'public.crm_holder_for_task(text, uuid)',
    'public.crm_add_collaborator(text, uuid, text, text)', 'public.crm_remove_collaborator(text, uuid, text, text)',
    'public.crm_give_person(text, uuid, uuid, text, text, uuid, boolean)', 'public.crm_take_person_back(text, uuid, uuid, text, boolean)',
    'public.crm_member_left(text, text)', 'public.crm_deals_for_user(text, text)', 'public.crm_member_display_name(text, text)',
    'public.crm_cancel_for_holder_change(text, uuid, text, uuid[], uuid)', 'public.crm_account_map(text, uuid)',
    'public.crm_stale_default_issues(text, uuid, uuid, text, uuid, text, text, text)', 'public.crm_import_deals(text, uuid, jsonb)',
    'public.crm_board_columns_mine(text, uuid, text, uuid, text, text)', 'public.crm_pipeline_attention(text, uuid, text, text, text, timestamptz, uuid, integer)',
    'public.crm_attention_counts(text, text, text, uuid)', 'public.dismiss_crm_attention(text, uuid, text, boolean, boolean)',
    'public.project_contact_to_crm_deal(uuid)'] LOOP
    PERFORM pg_temp.is(NOT has_function_privilege('anon', f, 'EXECUTE') AND NOT has_function_privilege('authenticated', f, 'EXECUTE')
                       AND has_function_privilege('service_role', f, 'EXECUTE'), 'grants of ' || f);
  END LOOP;
  PERFORM pg_temp.is(NOT has_table_privilege('authenticated', 'public.person_holders', 'SELECT')
                     AND NOT has_table_privilege('anon', 'public.deal_collaborators', 'SELECT'), 'tables closed');
END;
$$;

ROLLBACK;
