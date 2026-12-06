\set ON_ERROR_STOP on

-- 533 to 535 (CRM deal owner, cut 3, DB-3): follow state, two at once, pace, coverage marks, accounts report, team map,
-- notes by person. A disposable database only; everything rolls back.
BEGIN;
SET LOCAL TIME ZONE 'UTC';

INSERT INTO public.organization (id, name) VALUES ('org_c3_a', 'Cut3 A'), ('org_c3_b', 'Cut3 B'), ('org_c3_s', 'Cut3 Scale');
INSERT INTO public."user" (id, email) VALUES ('c3_ada', 'ada@example.com'), ('c3_bo', 'bo@example.com'),
  ('c3_cy', 'cy@example.com'), ('c3_dan', 'dan@example.com'), ('c3_out', 'out@example.com'), ('c3_s', 's@example.com');
INSERT INTO public.user_organizations (user_id, organization_id, role) VALUES
  ('c3_ada', 'org_c3_a', 'org:admin'), ('c3_bo', 'org_c3_a', 'org:member'), ('c3_cy', 'org_c3_a', 'org:member'),
  ('c3_dan', 'org_c3_a', 'org:member'), ('c3_out', 'org_c3_b', 'org:admin'), ('c3_s', 'org_c3_s', 'org:admin');

CREATE FUNCTION pg_temp.is(p_ok BOOLEAN, p_what TEXT) RETURNS VOID LANGUAGE plpgsql AS $$
BEGIN
  IF p_ok IS NOT TRUE THEN RAISE EXCEPTION 'failed: %', p_what; END IF;
END;
$$;
-- the SQLSTATE and DETAIL a call raises, 'none' when it passes
CREATE FUNCTION pg_temp.err(p_sql TEXT) RETURNS TEXT LANGUAGE plpgsql AS $$
DECLARE
  v_state TEXT; v_detail TEXT;
BEGIN
  EXECUTE p_sql;
  RETURN 'none';
EXCEPTION WHEN OTHERS THEN
  GET STACKED DIAGNOSTICS v_state = RETURNED_SQLSTATE, v_detail = PG_EXCEPTION_DETAIL;
  RETURN v_state || ' ' || COALESCE(v_detail, '');
END;
$$;
CREATE FUNCTION pg_temp.deal(p_org TEXT, p_company UUID, p_name TEXT, p_owner TEXT, p_main UUID, p_pipe UUID DEFAULT NULL)
RETURNS UUID LANGUAGE sql AS $$
  INSERT INTO public.deals (organization_id, company_id, name, stage, owner_user_id, currency, pipeline_id, source_kind,
                            primary_contact_id)
  VALUES (p_org, p_company, p_name, 'LEAD', p_owner, 'EUR', COALESCE(p_pipe, public.ensure_crm_default_pipeline(p_org)), 'manual', p_main)
  RETURNING id
$$;
CREATE FUNCTION pg_temp.marks(p_deal UUID) RETURNS TEXT LANGUAGE sql AS $$
  SELECT COALESCE(string_agg(m.mark, ',' ORDER BY m.mark), '') FROM public.deal_marks m
   WHERE m.deal_id = p_deal AND m.cleared_at IS NULL
$$;
CREATE TEMP TABLE c3 (k text PRIMARY KEY, id uuid) ON COMMIT DROP;
CREATE FUNCTION pg_temp.id(p_k TEXT) RETURNS UUID LANGUAGE sql AS $$ SELECT id FROM c3 WHERE k = p_k $$;

-- ------------------------------------------------------------------
-- Staged deals. Company A: deal X (bo; p1 decision maker engaged, p2 champion quiet), deal X2 (bo; p6 quiet).
-- Company B: deal Y (ada, cy helps; p3 user engaged by a call, p4 influencer engaged by an email reply).
-- Company C: deal Z (dan; p5 main, quiet). Company D: deal W (ada; closed later).
-- ------------------------------------------------------------------
DO $$
DECLARE
  a TEXT := 'org_c3_a';
  coA UUID; coB UUID; coC UUID; coD UUID; p UUID[] := '{}'; x UUID; i INT; p_up UUID;
BEGIN
  -- one open deal per company and pipeline: X2 sits in a second pipeline
  INSERT INTO public.pipelines (organization_id, name, kind) VALUES (a, 'Upsell c3', 'upsell') RETURNING id INTO p_up;
  INSERT INTO public.companies (organization_id, name) VALUES (a, 'Alpha GmbH') RETURNING id INTO coA;
  INSERT INTO public.companies (organization_id, name) VALUES (a, 'Beta AG') RETURNING id INTO coB;
  INSERT INTO public.companies (organization_id, name) VALUES (a, 'Gamma SA') RETURNING id INTO coC;
  INSERT INTO public.companies (organization_id, name) VALUES (a, 'Delta Ltd') RETURNING id INTO coD;
  ALTER TABLE public.contacts DISABLE TRIGGER trg_sync_crm_deal_from_contact_stage;
  ALTER TABLE public.company_contacts DISABLE TRIGGER trg_sync_crm_deal_from_company_contact;
  FOR i IN 1..8 LOOP
    INSERT INTO public.contacts (organization_id, name, pipeline_stage, created_at)
    VALUES (a, 'Person ' || i, 'LEAD', now() - make_interval(mins => 10 - i)) RETURNING id INTO x;
    p := p || x;
    INSERT INTO c3 VALUES ('p' || i, x);
  END LOOP;
  INSERT INTO public.company_contacts (organization_id, company_id, contact_id) VALUES
    (a, coA, p[1]), (a, coA, p[2]), (a, coA, p[6]), (a, coB, p[3]), (a, coB, p[4]), (a, coC, p[5]), (a, coD, p[7]), (a, coA, p[8]);
  INSERT INTO c3 VALUES ('coA', coA), ('coB', coB), ('coC', coC), ('coD', coD);
  INSERT INTO c3 VALUES ('X', pg_temp.deal(a, coA, 'Deal X', 'c3_bo', p[1]));
  INSERT INTO c3 VALUES ('X2', pg_temp.deal(a, coA, 'Deal X2', 'c3_bo', p[6], p_up));
  INSERT INTO c3 VALUES ('Y', pg_temp.deal(a, coB, 'Deal Y', 'c3_ada', p[3]));
  INSERT INTO c3 VALUES ('Z', pg_temp.deal(a, coC, 'Deal Z', 'c3_dan', p[5]));
  INSERT INTO c3 VALUES ('W', pg_temp.deal(a, coD, 'Deal W', 'c3_ada', p[7]));
  ALTER TABLE public.contacts ENABLE TRIGGER trg_sync_crm_deal_from_contact_stage;
  ALTER TABLE public.company_contacts ENABLE TRIGGER trg_sync_crm_deal_from_company_contact;
  -- the main person's deal_people row comes from 460's trigger (role other)
  UPDATE public.deal_people SET role = 'decision_maker' WHERE deal_id = pg_temp.id('X') AND contact_id = p[1];
  UPDATE public.deal_people SET role = 'user' WHERE deal_id = pg_temp.id('Y') AND contact_id = p[3];
  INSERT INTO public.deal_people (deal_id, organization_id, contact_id, role, added_by) VALUES
    (pg_temp.id('X'), a, p[2], 'champion', 'user'), (pg_temp.id('Y'), a, p[4], 'influencer', 'user');
  INSERT INTO public.deal_collaborators (deal_id, organization_id, user_id, added_by) VALUES (pg_temp.id('Y'), a, 'c3_cy', 'c3_ada');
  -- engagement: p1 a reply 5 days ago; p3 a completed call 10 days ago; p4 an email reply 3 days ago (deal activity);
  -- p5 a reply 100 days ago (too old); p7 a reply yesterday
  UPDATE public.contacts SET last_reply_at = now() - interval '5 days', last_reply_sentiment = 'POSITIVE' WHERE id = p[1];
  UPDATE public.contacts SET last_reply_at = now() - interval '100 days' WHERE id = p[5];
  UPDATE public.contacts SET last_reply_at = now() - interval '1 day' WHERE id = p[7];
  INSERT INTO public.tasks (organization_id, title, status, contact_id, deal_id, company_id, assigned_to_user_id, task_type, completed_at)
  VALUES (a, 'Call', 'completed', p[3], pg_temp.id('Y'), coB, 'c3_ada', 'call', now() - interval '10 days');
  INSERT INTO public.deal_activities (deal_id, organization_id, activity_type, actor, contact_id, title, metadata, created_at)
  VALUES (pg_temp.id('Y'), a, 'email_in', 'system', p[4], 'Reply', '{"content": "SECRET REPLY TEXT"}', now() - interval '3 days');
  INSERT INTO public.deal_activities (deal_id, organization_id, activity_type, actor, actor_user_id, contact_id, title, metadata, created_at)
  VALUES (pg_temp.id('X'), a, 'email_out', 'user', 'c3_bo', p[1], 'Sent', '{"content": "SECRET SENT TEXT"}', now() - interval '6 days');
END;
$$;

-- 1. Coverage marks (I3) -------------------------------------------------------------------------------------------
DO $$
DECLARE
  n INT; r JSONB; mid UUID; mid2 UUID;
BEGIN
  n := public.crm_refresh_deal_marks('org_c3_a');
  -- X: single_threaded (p1 only, a decision maker); X2: no_decision_maker (nobody engaged); Y: no_decision_maker (two
  -- engaged, no DM); Z: no_decision_maker (p5's reply is too old); W: both (p7 engaged, role other)
  PERFORM pg_temp.is(pg_temp.marks(pg_temp.id('X')) = 'single_threaded', 'X: ' || pg_temp.marks(pg_temp.id('X')));
  PERFORM pg_temp.is(pg_temp.marks(pg_temp.id('X2')) = 'no_decision_maker', 'X2 no decision maker');
  PERFORM pg_temp.is(pg_temp.marks(pg_temp.id('Y')) = 'no_decision_maker', 'Y: ' || pg_temp.marks(pg_temp.id('Y')));
  PERFORM pg_temp.is(pg_temp.marks(pg_temp.id('Z')) = 'no_decision_maker', 'Z: a reply 100 days ago is not engaged');
  PERFORM pg_temp.is(pg_temp.marks(pg_temp.id('W')) = 'no_decision_maker,single_threaded', 'W both marks');
  PERFORM pg_temp.is(n = 6, 'first refresh opens 6, got ' || n);
  PERFORM pg_temp.is(public.crm_refresh_deal_marks('org_c3_a') = 0, 'a second refresh changes nothing');
  PERFORM pg_temp.is((SELECT bool_and(m.source = 'computed' AND m.contact_id IS NULL) FROM public.deal_marks m
                       WHERE m.organization_id = 'org_c3_a'), 'computed marks carry no person');

  -- p2 answers on LinkedIn: X has two engaged, single_threaded clears (kept as history)
  INSERT INTO public.linkedin_threads (organization_id, owner_user_id, contact_id, unipile_chat_id, last_message_at, last_direction)
  VALUES ('org_c3_a', 'c3_bo', pg_temp.id('p2'), 'chat_c3_p2', now() - interval '2 days', 'inbound');
  INSERT INTO public.linkedin_messages (organization_id, user_id, unipile_chat_id, direction, occurred_at)
  VALUES ('org_c3_a', 'c3_bo', 'chat_c3_p2', 'inbound', now() - interval '2 days');
  n := public.crm_refresh_deal_marks('org_c3_a');
  PERFORM pg_temp.is(n = 1 AND pg_temp.marks(pg_temp.id('X')) = '', 'refresh clears X single-threaded, got ' || n);
  PERFORM pg_temp.is((SELECT count(*) FROM public.deal_marks m WHERE m.deal_id = pg_temp.id('X') AND m.cleared_at IS NOT NULL) = 1,
                     'the cleared row stays as history');

  -- Z: p5 becomes the decision maker and has a completed meeting: no_decision_maker clears, single_threaded opens
  UPDATE public.deal_people SET role = 'decision_maker' WHERE deal_id = pg_temp.id('Z') AND contact_id = pg_temp.id('p5');
  INSERT INTO public.tasks (organization_id, title, status, contact_id, deal_id, assigned_to_user_id, task_type, completed_at)
  VALUES ('org_c3_a', 'Meeting', 'completed', pg_temp.id('p5'), pg_temp.id('Z'), 'c3_dan', 'meeting', now() - interval '1 day');
  -- a meeting task still pending counts for nobody
  INSERT INTO public.tasks (organization_id, title, status, contact_id, deal_id, assigned_to_user_id, task_type)
  VALUES ('org_c3_a', 'Meeting', 'pending', pg_temp.id('p6'), pg_temp.id('X2'), 'c3_bo', 'meeting');
  n := public.crm_refresh_deal_marks('org_c3_a');
  PERFORM pg_temp.is(n = 2 AND pg_temp.marks(pg_temp.id('Z')) = 'single_threaded', 'Z: DM engaged, single-threaded; got ' || n);
  PERFORM pg_temp.is(pg_temp.marks(pg_temp.id('X2')) = 'no_decision_maker', 'a pending meeting is no engagement');

  -- a signal mark: p3 left deal Y. left_at is set; refresh never clears a signal mark; p3 no longer counts as engaged
  mid := public.crm_add_deal_mark('org_c3_a', pg_temp.id('Y'), 'person_left', pg_temp.id('p3'), 'brain-901');
  mid2 := public.crm_add_deal_mark('org_c3_a', pg_temp.id('Y'), 'person_left', pg_temp.id('p3'), 'brain-902');
  PERFORM pg_temp.is(mid = mid2, 'crm_add_deal_mark is idempotent on (deal, mark, contact)');
  PERFORM pg_temp.is((SELECT left_at IS NOT NULL FROM public.deal_people WHERE deal_id = pg_temp.id('Y') AND contact_id = pg_temp.id('p3')),
                     'a left mark sets deal_people.left_at');
  PERFORM pg_temp.is((SELECT source = 'signal' AND source_signal_id = 'brain-901' FROM public.deal_marks WHERE id = mid), 'signal source kept');
  n := public.crm_refresh_deal_marks('org_c3_a');
  PERFORM pg_temp.is(pg_temp.marks(pg_temp.id('Y')) = 'no_decision_maker,person_left,single_threaded',
                     'Y: p3 left, p4 alone engaged; the signal mark stays: ' || pg_temp.marks(pg_temp.id('Y')));
  PERFORM pg_temp.is(pg_temp.err(format('SELECT public.crm_add_deal_mark(%L, %L, %L, %L, NULL)', 'org_c3_a', pg_temp.id('Y'),
                     'champion_left', pg_temp.id('p1'))) = '22023 contact_not_on_deal', 'a left mark needs a person on the deal');
  PERFORM pg_temp.is(pg_temp.err(format('SELECT public.crm_add_deal_mark(%L, %L, %L, NULL, NULL)', 'org_c3_a', pg_temp.id('Y'),
                     'single_threaded')) = '22023 unknown_mark', 'computed marks are not added by hand');
  mid2 := public.crm_add_deal_mark('org_c3_a', pg_temp.id('Y'), 'new_decision_maker', NULL, 'brain-903');
  PERFORM pg_temp.is(mid2 = public.crm_add_deal_mark('org_c3_a', pg_temp.id('Y'), 'new_decision_maker', NULL, NULL),
                     'new_decision_maker with no person is idempotent');

  -- clearing by hand
  PERFORM pg_temp.is(pg_temp.err(format('SELECT public.crm_clear_deal_mark(%L, %L, %L)', 'org_c3_a', mid2, 'c3_out'))
                     = '22023 actor_not_a_member', 'clear: the actor must be a member');
  PERFORM pg_temp.is(public.crm_clear_deal_mark('org_c3_b', mid2, 'c3_out') = false, 'clear: another workspace clears nothing');
  PERFORM pg_temp.is(public.crm_clear_deal_mark('org_c3_a', mid2, 'c3_ada') AND NOT public.crm_clear_deal_mark('org_c3_a', mid2, 'c3_ada'),
                     'clear once');

  -- a closed deal's computed marks are cleared
  UPDATE public.deals SET stage = 'WON', closed_at = now() WHERE id = pg_temp.id('W');
  n := public.crm_refresh_deal_marks('org_c3_a');
  PERFORM pg_temp.is(n = 2 AND pg_temp.marks(pg_temp.id('W')) = '', 'closed deal W: both marks cleared, got ' || n);

  -- coverage
  r := public.crm_deal_coverage('org_c3_a', ARRAY[pg_temp.id('Y'), pg_temp.id('X'), pg_temp.id('Y'), gen_random_uuid()]);
  PERFORM pg_temp.is(jsonb_array_length(r) = 2 AND (r->0->>'deal_id')::uuid = pg_temp.id('Y'), 'coverage: asked order, each once, own workspace');
  PERFORM pg_temp.is((r->0->>'people')::int = 1 AND (r->0->>'engaged')::int = 1 AND r->0->'roles_covered' = '["influencer"]'::jsonb,
                     'coverage Y: p3 left, p4 influencer engaged: ' || (r->0)::text);
  PERFORM pg_temp.is((r->1->>'people')::int = 2 AND (r->1->>'engaged')::int = 2
                     AND r->1->'roles_covered' = '["decision_maker", "champion"]'::jsonb, 'coverage X: ' || (r->1)::text);
  PERFORM pg_temp.is(jsonb_array_length(r->0->'marks') = 3 AND (r->0->'marks'->0) ?& ARRAY['id', 'mark', 'contact_id', 'created_at'],
                     'coverage marks with their keys');
  PERFORM pg_temp.is(pg_temp.err(format('SELECT public.crm_deal_coverage(%L, %L::uuid[])', 'org_c3_a',
                     (SELECT array_agg(gen_random_uuid()) FROM generate_series(1, 201)))) = '22023 too_many_deals', 'coverage: at most 200');
  PERFORM pg_temp.is(jsonb_array_length(public.crm_deal_coverage('org_c3_a', (SELECT array_agg(gen_random_uuid()) FROM generate_series(1, 200)))) = 0,
                     'coverage: 200 is allowed');
END;
$$;

-- 2. Who is followed (F2, F4) ----------------------------------------------------------------------------------------
DO $$
DECLARE
  dx UUID := pg_temp.id('X'); coA UUID := pg_temp.id('coA'); main UUID := pg_temp.id('p1'); r JSONB;
BEGIN
  PERFORM pg_temp.is(public.crm_nurture_contact_of('org_c3_a', coA, main, dx) = main, 'no state row: the main person');
  PERFORM pg_temp.is(public.crm_nurture_contact_of('org_c3_a', coA, main) = main, 'a 3-argument call still answers');
  PERFORM pg_temp.is(public.crm_set_followed('org_c3_a', dx, pg_temp.id('p2'), 'c3_bo'), 'pin p2');
  PERFORM pg_temp.is(NOT public.crm_set_followed('org_c3_a', dx, pg_temp.id('p2'), 'c3_bo'), 'pin p2 again changes nothing');
  PERFORM pg_temp.is((SELECT pinned AND reason = 'pinned' AND changed_by = 'c3_bo' AND followed_contact_id = pg_temp.id('p2')
                        FROM public.deal_follow_state WHERE deal_id = dx), 'state pinned, reason pinned, changed_by');
  PERFORM pg_temp.is(public.crm_nurture_contact_of('org_c3_a', coA, main, dx) = pg_temp.id('p2'), 'the pinned person is followed');
  r := public.crm_account_map('org_c3_a', coA);
  PERFORM pg_temp.is((SELECT (x->>'followed')::boolean FROM jsonb_array_elements(r->'people') x
                       WHERE (x->>'contact_id')::uuid = pg_temp.id('p2')), 'account map: followed follows the pin');
  PERFORM pg_temp.is((SELECT previous_contact_id IS NULL FROM public.deal_follow_state WHERE deal_id = dx), 'previous: NULL on the first row');
  PERFORM pg_temp.is((SELECT x->>'follow_reason' = 'pinned' AND (x->>'follow_pinned')::boolean AND x ? 'previous_contact_id'
                        AND x->'previous_contact_id' = 'null'::jsonb AND x->>'two_at_once' = 'false'
                        FROM jsonb_array_elements(r->'deals') x WHERE (x->>'id')::uuid = dx), 'account map deal: the follow state');
  PERFORM pg_temp.is((SELECT count(*) FROM public.deal_activities WHERE deal_id = dx AND activity_type = 'followed_changed'
                         AND contact_id = pg_temp.id('p2') AND actor_user_id = 'c3_bo') = 1, 'activity followed_changed');
  -- refused: p6 is not on deal X; a person who left; an actor who is not a member; a deal of another workspace
  PERFORM pg_temp.is(pg_temp.err(format('SELECT public.crm_set_followed(%L, %L, %L, %L)', 'org_c3_a', dx, pg_temp.id('p6'), 'c3_bo'))
                     = '22023 contact_not_on_deal', 'set_followed: a person not on the deal');
  PERFORM pg_temp.is(pg_temp.err(format('SELECT public.crm_set_followed(%L, %L, %L, %L)', 'org_c3_a', pg_temp.id('Y'), pg_temp.id('p3'), 'c3_ada'))
                     = '22023 contact_left', 'set_followed: a person with left_at');
  PERFORM pg_temp.is(pg_temp.err(format('SELECT public.crm_set_followed(%L, %L, %L, %L)', 'org_c3_a', dx, main, 'c3_out'))
                     = '22023 actor_not_a_member', 'set_followed: actor not a member');
  PERFORM pg_temp.is(pg_temp.err(format('SELECT public.crm_set_followed(%L, %L, %L, %L)', 'org_c3_b', dx, main, 'c3_out'))
                     LIKE 'P0002%', 'set_followed: deal of another workspace');
  -- previous_contact_id: a new pin keeps the person before it; an update that keeps the person keeps it; a rotation
  -- written by nurture (a plain update) sets it too
  PERFORM public.crm_set_followed('org_c3_a', dx, main, 'c3_bo');
  PERFORM pg_temp.is((SELECT previous_contact_id = pg_temp.id('p2') FROM public.deal_follow_state WHERE deal_id = dx), 'previous: p2 after a pin of p1');
  r := public.crm_deal_coverage('org_c3_a', ARRAY[dx]);
  PERFORM pg_temp.is((r->0->'follow'->>'previous_contact_id')::uuid = pg_temp.id('p2') AND r->0->'follow'->>'reason' = 'pinned'
                     AND (r->0->'follow'->>'followed_contact_id')::uuid = main AND r->0->'follow' ? 'changed_by', 'coverage: the follow state');
  UPDATE public.deal_follow_state SET changed_at = now() WHERE deal_id = dx;
  PERFORM pg_temp.is((SELECT previous_contact_id = pg_temp.id('p2') FROM public.deal_follow_state WHERE deal_id = dx), 'previous: kept when the person stays');
  UPDATE public.deal_follow_state SET followed_contact_id = pg_temp.id('p2'), pinned = false, reason = 'rotated_quiet', changed_by = NULL
   WHERE deal_id = dx;
  PERFORM pg_temp.is((SELECT previous_contact_id = main AND reason = 'rotated_quiet' FROM public.deal_follow_state WHERE deal_id = dx),
                     'previous: the person who went quiet');
  PERFORM pg_temp.is(public.crm_deal_coverage('org_c3_a', ARRAY[pg_temp.id('Z')])->0->'follow' = 'null'::jsonb, 'coverage: no row, follow null');
  -- the pinned person leaves: never followed, today's rule answers until nurture rotates
  PERFORM public.crm_add_deal_mark('org_c3_a', dx, 'champion_left', pg_temp.id('p2'), 'brain-904');
  PERFORM pg_temp.is(public.crm_nurture_contact_of('org_c3_a', coA, main, dx) = main, 'a left pinned person is not followed');
  -- the main person leaves too: today's rule skips them on this deal (p6, the oldest live person of the company, is next)
  PERFORM public.crm_add_deal_mark('org_c3_a', dx, 'person_left', main, NULL);
  PERFORM pg_temp.is(public.crm_nurture_contact_of('org_c3_a', coA, main, dx) = pg_temp.id('p6'), 'no left person by today''s rule');
  PERFORM pg_temp.is(public.crm_nurture_contact_of('org_c3_a', coA, main) = main, 'without a deal: 524''s rule as before');
  -- clearing the pin deletes the row
  PERFORM pg_temp.is(public.crm_set_followed('org_c3_a', dx, NULL, 'c3_ada'), 'NULL clears the pin');
  PERFORM pg_temp.is(NOT EXISTS (SELECT 1 FROM public.deal_follow_state WHERE deal_id = dx), 'the cleared pin has no row');
  PERFORM pg_temp.is((SELECT count(*) FROM public.deal_activities WHERE deal_id = dx AND activity_type = 'followed_changed') = 3,
                     'the clear writes followed_changed');
  PERFORM pg_temp.is(NOT public.crm_set_followed('org_c3_a', dx, NULL, 'c3_ada'), 'clearing nothing changes nothing');
  -- a nurture-written row (a rotation) is read as well
  INSERT INTO public.deal_follow_state (deal_id, organization_id, followed_contact_id, reason)
  VALUES (pg_temp.id('Y'), 'org_c3_a', pg_temp.id('p4'), 'rotated_quiet');
  PERFORM pg_temp.is((SELECT previous_contact_id IS NULL FROM public.deal_follow_state WHERE deal_id = pg_temp.id('Y')), 'previous: NULL on a new row');
  DELETE FROM public.deal_follow_state WHERE deal_id = pg_temp.id('Y');
  INSERT INTO public.deal_follow_state (deal_id, organization_id, followed_contact_id, previous_contact_id, reason)
  VALUES (pg_temp.id('Y'), 'org_c3_a', pg_temp.id('p4'), pg_temp.id('p3'), 'rotated_quiet');
  -- 2026-12-06 (Borce OK): QA S3 (537), an INSERT keeps the previous person its writer gives.
  PERFORM pg_temp.is((SELECT previous_contact_id = pg_temp.id('p3') FROM public.deal_follow_state WHERE deal_id = pg_temp.id('Y')),
                     'previous: a new row keeps the previous person its writer gives');
  PERFORM pg_temp.is(public.crm_nurture_contact_of('org_c3_a', pg_temp.id('coB'), pg_temp.id('p3'), pg_temp.id('Y')) = pg_temp.id('p4'),
                     'the followed person of the row');
  PERFORM pg_temp.is(pg_temp.err($q$INSERT INTO public.deal_follow_state (deal_id, organization_id, reason)
                     SELECT id, 'org_c3_a', 'whatever' FROM public.deals WHERE name = 'Deal Z'$q$) LIKE '23514%', 'reason is checked');
END;
$$;

-- 3. Two at once (F1) -------------------------------------------------------------------------------------------------
DO $$
DECLARE
  dy UUID := pg_temp.id('Y');
BEGIN
  PERFORM pg_temp.is(public.crm_set_two_at_once('org_c3_a', dy, true, 'c3_ada'), 'two at once on');
  PERFORM pg_temp.is((SELECT two_at_once FROM public.deals WHERE id = dy), 'deals.two_at_once');
  PERFORM pg_temp.is(public.crm_set_two_at_once('org_c3_a', dy, true, 'c3_ada'), 'on again');
  PERFORM pg_temp.is((SELECT count(*) FROM public.deal_activities WHERE deal_id = dy AND activity_type = 'two_at_once_changed') = 1,
                     'one activity per change');
  UPDATE public.deal_follow_state SET second_contact_id = pg_temp.id('p3') WHERE deal_id = dy;
  PERFORM pg_temp.is(NOT public.crm_set_two_at_once('org_c3_a', dy, false, 'c3_ada'), 'two at once off');
  PERFORM pg_temp.is((SELECT second_contact_id IS NULL FROM public.deal_follow_state WHERE deal_id = dy), 'off clears the second person');
  PERFORM pg_temp.is(pg_temp.err(format('SELECT public.crm_set_two_at_once(%L, %L, true, %L)', 'org_c3_a', dy, 'c3_out'))
                     = '22023 actor_not_a_member', 'two at once: actor not a member');
END;
$$;

-- 4. Pace across two deals of one company (F1) -----------------------------------------------------------------------
DO $$
DECLARE
  a TEXT := 'org_c3_a'; r JSONB;
BEGIN
  INSERT INTO public.tasks (organization_id, title, status, contact_id, deal_id, company_id, assigned_to_user_id, task_type, metadata, created_at)
  VALUES
    (a, 'f1', 'pending', pg_temp.id('p1'), pg_temp.id('X'), pg_temp.id('coA'), 'c3_bo', 'nurture_reminder',
     '{"source": "deal_nurture", "nurture_cycle": 1}', now() - interval '2 days'),
    (a, 'f2', 'completed', pg_temp.id('p6'), pg_temp.id('X2'), NULL, 'c3_bo', 'linkedin_connect',
     '{"source": "deal_nurture", "nurture_cycle": 1}', now() - interval '1 day'),
    (a, 'cancelled', 'cancelled', pg_temp.id('p6'), pg_temp.id('X2'), pg_temp.id('coA'), 'c3_bo', 'nurture_reminder',
     '{"source": "deal_nurture", "nurture_cycle": 2}', now() - interval '1 day'),
    (a, 'old', 'completed', pg_temp.id('p1'), pg_temp.id('X'), pg_temp.id('coA'), 'c3_bo', 'nurture_reminder',
     '{"source": "deal_nurture", "nurture_cycle": 1}', now() - interval '9 days'),
    (a, 'cold decide', 'pending', pg_temp.id('p1'), pg_temp.id('X'), pg_temp.id('coA'), 'c3_bo', 'nurture_reminder',
     '{"source": "deal_nurture", "no_draft": true}', now() - interval '1 day'),
    (a, 'other company', 'pending', pg_temp.id('p4'), pg_temp.id('Y'), pg_temp.id('coB'), 'c3_ada', 'nurture_reminder',
     '{"source": "deal_nurture", "nurture_cycle": 1}', now() - interval '1 day');
  r := public.crm_company_followups(a, pg_temp.id('coA'), 7);
  PERFORM pg_temp.is(jsonb_array_length(r) = 2, 'pace: 2 follow-ups at company A in 7 days: ' || r::text);
  PERFORM pg_temp.is((r->0->>'deal_id')::uuid = pg_temp.id('X2') AND (r->0->>'contact_id')::uuid = pg_temp.id('p6')
                     AND (r->1->>'deal_id')::uuid = pg_temp.id('X'), 'pace rows of both deals, newest first');
  PERFORM pg_temp.is((r->0) ?& ARRAY['deal_id', 'contact_id', 'task_id', 'at'], 'pace row keys');
  PERFORM pg_temp.is(jsonb_array_length(public.crm_company_followups(a, pg_temp.id('coA'), 10)) = 3, 'pace: 10 days reach the old one');
  PERFORM pg_temp.is(jsonb_array_length(public.crm_company_followups(a, pg_temp.id('coA'))) = 2, 'pace: 7 days by default');
  PERFORM pg_temp.is(pg_temp.err(format('SELECT public.crm_company_followups(%L, %L, 31)', a, pg_temp.id('coA'))) = '22023 days_out_of_range', 'pace: 31 days');
  PERFORM pg_temp.is(pg_temp.err(format('SELECT public.crm_company_followups(%L, %L, 0)', a, pg_temp.id('coA'))) = '22023 days_out_of_range', 'pace: 0 days');
  PERFORM pg_temp.is(pg_temp.err(format('SELECT public.crm_company_followups(%L, %L, 7)', 'org_c3_b', pg_temp.id('coA'))) LIKE 'P0002%', 'pace: own workspace');
END;
$$;

-- 5. Accounts report (I4) ------------------------------------------------------------------------------------------------
DO $$
DECLARE
  a TEXT := 'org_c3_a'; r JSONB; l JSONB;
BEGIN
  -- bo owns X and X2 (company A); cy helps on Y (company B); dan owns Z (company C); W is closed
  r := public.crm_accounts_report(a, 'c3_bo', false, NULL, NULL, NULL, 50, 0);
  PERFORM pg_temp.is(jsonb_array_length(r) = 1 AND (r->0->>'company_id')::uuid = pg_temp.id('coA'), 'bo sees company A only: ' || r::text);
  l := r->0;
  PERFORM pg_temp.is(jsonb_array_length(l->'deal_ids') = 2 AND l->'owner_user_ids' = '["c3_bo"]'::jsonb
                     AND l->'collaborator_user_ids' = '[]'::jsonb, 'A: two deals, owner bo');
  PERFORM pg_temp.is((l->>'people')::int = 1 AND (l->>'engaged')::int = 0, 'A: p1 and p2 left X, p6 on X2 is quiet: ' || l::text);
  PERFORM pg_temp.is(l->'last_touch'->>'user_id' = 'c3_bo' AND l->'last_touch'->>'channel' = 'email', 'A: last touch bo by email');
  PERFORM pg_temp.is(l->'last_reply'->>'channel' = 'linkedin' AND l->'last_reply' ? 'class', 'A: last reply p2 on LinkedIn');
  PERFORM pg_temp.is(jsonb_array_length(l->'marks') = 3, 'A: open marks of X and X2: ' || (l->'marks')::text);
  PERFORM pg_temp.is(l ?& ARRAY['company_id', 'company_name', 'deal_ids', 'owner_user_ids', 'collaborator_user_ids', 'people',
                                'engaged', 'roles_covered', 'last_touch', 'last_reply', 'marks'], 'line keys');
  r := public.crm_accounts_report(a, 'c3_cy', false, NULL, NULL, NULL, 50, 0);
  PERFORM pg_temp.is(jsonb_array_length(r) = 1 AND r->0->>'company_name' = 'Beta AG' AND r->0->'collaborator_user_ids' = '["c3_cy"]'::jsonb,
                     'cy sees the deal they help on');
  PERFORM pg_temp.is(public.crm_accounts_report(a, 'c3_dan', false, NULL, NULL, NULL, 50, 0)->0->>'company_name' = 'Gamma SA', 'dan sees Z');
  r := public.crm_accounts_report(a, 'c3_ada', true, NULL, NULL, NULL, 50, 0);
  PERFORM pg_temp.is(jsonb_array_length(r) = 3 AND r->0->>'company_name' = 'Alpha GmbH' AND r->2->>'company_name' = 'Gamma SA',
                     'p_all: every company with an open deal, by name (closed W left out)');
  PERFORM pg_temp.is(jsonb_array_length(public.crm_accounts_report(a, 'c3_ada', false, NULL, NULL, NULL, 50, 0)) = 1,
                     'ada without p_all: only her own open Y');
  PERFORM pg_temp.is(jsonb_array_length(public.crm_accounts_report(a, 'c3_ada', true, 'c3_bo', NULL, NULL, 50, 0)) = 1, 'owner filter');
  PERFORM pg_temp.is(jsonb_array_length(public.crm_accounts_report(a, 'c3_ada', true, NULL, gen_random_uuid(), NULL, 50, 0)) = 0, 'pipeline filter');
  r := public.crm_accounts_report(a, 'c3_ada', true, NULL, NULL, 'single_threaded', 50, 0);
  PERFORM pg_temp.is(jsonb_array_length(r) = 2 AND r->0->>'company_name' = 'Beta AG', 'mark filter: Y and Z: ' || r::text);
  r := public.crm_accounts_report(a, 'c3_ada', true, NULL, NULL, NULL, 1, 1);
  PERFORM pg_temp.is(jsonb_array_length(r) = 1 AND r->0->>'company_name' = 'Beta AG', 'paging');
  PERFORM pg_temp.is(pg_temp.err(format('SELECT public.crm_accounts_report(%L, %L, true, NULL, NULL, NULL, 0, 0)', a, 'c3_ada')) = '22023 limit_out_of_range', 'limit 0');
  PERFORM pg_temp.is(pg_temp.err(format('SELECT public.crm_accounts_report(%L, %L, true, NULL, NULL, NULL, 201, 0)', a, 'c3_ada')) = '22023 limit_out_of_range', 'limit 201');
  PERFORM pg_temp.is(pg_temp.err(format('SELECT public.crm_accounts_report(%L, %L, true, NULL, NULL, NULL, 200, 0)', a, 'c3_ada')) = 'none', 'limit 200');
  PERFORM pg_temp.is(pg_temp.err(format('SELECT public.crm_accounts_report(%L, %L, true, NULL, NULL, NULL, 50, 0)', a, 'c3_out')) = '22023 not_a_member', 'report: member only');
  PERFORM pg_temp.is(pg_temp.err(format('SELECT public.crm_accounts_report(%L, %L, true, NULL, NULL, %L, 50, 0)', a, 'c3_ada', 'nope')) = '22023 unknown_mark', 'report: unknown mark');
END;
$$;

-- 6. Team map (I5) ------------------------------------------------------------------------------------------------------
DO $$
DECLARE
  a TEXT := 'org_c3_a'; r JSONB;
BEGIN
  -- a touch by someone who is not a member of the workspace is left out
  INSERT INTO public.conversations (contact_id, organization_id, user_id, channel_type, last_message_at)
  VALUES (pg_temp.id('p5'), a, 'c3_out', 'email', now() - interval '1 day');
  r := public.crm_team_map(a);
  PERFORM pg_temp.is(r::text NOT LIKE '%SECRET%', 'the team map has no message text');
  PERFORM pg_temp.is((SELECT bool_and((SELECT array_agg(k ORDER BY k) FROM jsonb_object_keys(x) k)
                       = ARRAY['channel', 'company_id', 'company_name', 'contact_id', 'contact_name', 'direction', 'last_touch_at', 'user_id'])
                        FROM jsonb_array_elements(r) x), 'team map keys, nothing else: ' || r::text);
  PERFORM pg_temp.is(NOT EXISTS (SELECT 1 FROM jsonb_array_elements(r) x WHERE x->>'user_id' = 'c3_out'), 'members only');
  PERFORM pg_temp.is(EXISTS (SELECT 1 FROM jsonb_array_elements(r) x WHERE x->>'user_id' = 'c3_bo' AND (x->>'contact_id')::uuid = pg_temp.id('p2')
                       AND x->>'direction' = 'inbound' AND x->>'channel' = 'linkedin' AND x->>'company_name' = 'Alpha GmbH'),
                     'bo and p2 on LinkedIn, inbound, with the company');
  PERFORM pg_temp.is(EXISTS (SELECT 1 FROM jsonb_array_elements(r) x WHERE x->>'user_id' = 'c3_bo' AND (x->>'contact_id')::uuid = pg_temp.id('p1')
                       AND x->>'direction' = 'outbound' AND x->>'channel' = 'email'), 'bo and p1 by email');
  PERFORM pg_temp.is((SELECT count(*) FROM jsonb_array_elements(r) x WHERE x->>'user_id' = 'c3_bo' AND (x->>'contact_id')::uuid = pg_temp.id('p2')) = 1,
                     'one row per member and person');
  PERFORM pg_temp.is(jsonb_array_length(public.crm_team_map(a, 1)) = 0, 'one day: nothing that old');
  PERFORM pg_temp.is(jsonb_array_length(public.crm_team_map(a, 90, 1, 0)) = 1, 'team map limit');
  PERFORM pg_temp.is(public.crm_team_map('org_c3_b') = '[]'::jsonb, 'another workspace sees nothing of this one');
  PERFORM pg_temp.is(pg_temp.err(format('SELECT public.crm_team_map(%L, 366)', a)) = '22023 days_out_of_range', 'team map: 366 days');
  PERFORM pg_temp.is(pg_temp.err(format('SELECT public.crm_team_map(%L, 0)', a)) = '22023 days_out_of_range', 'team map: 0 days');
  PERFORM pg_temp.is(pg_temp.err(format('SELECT public.crm_team_map(%L, 90, 1001, 0)', a)) = '22023 limit_out_of_range', 'team map: limit 1001');
  PERFORM pg_temp.is(pg_temp.err(format('SELECT public.crm_team_map(%L, 365, 1000, 0)', a)) = 'none', 'team map: 365 days, 1000 rows');
END;
$$;

-- 7. Notes by person (E5) ---------------------------------------------------------------------------------------------------
DO $$
DECLARE
  a TEXT := 'org_c3_a'; dy UUID := pg_temp.id('Y'); act public.deal_activities; n0 INT;
BEGIN
  SELECT count(*) INTO n0 FROM public.contact_notes WHERE organization_id = a;
  act := public.add_crm_deal_note(dy, a, 'c3_ada', 'Budget moves to Q2.');
  PERFORM pg_temp.is((SELECT count(*) FROM public.contact_notes WHERE organization_id = a) = n0,
                     'no person: nothing copied onto the main person');
  PERFORM pg_temp.is(act.contact_id IS NULL AND act.activity_type = 'note' AND act.metadata->>'content' = 'Budget moves to Q2.'
                     AND NOT act.bumps_last_activity AND NOT act.metadata ? 'contact_note_id', 'the note stays on the deal');
  act := public.add_crm_deal_note(p_deal_id => dy, p_organization_id => a, p_actor_user_id => 'c3_ada',
                                  p_content => 'Raised the pilot with them.', p_contact_id => pg_temp.id('p4'));
  PERFORM pg_temp.is(act.contact_id = pg_temp.id('p4') AND (act.metadata->>'contact_id')::uuid = pg_temp.id('p4'), 'the activity carries contact_id');
  PERFORM pg_temp.is((SELECT count(*) FROM public.contact_notes WHERE contact_id = pg_temp.id('p4') AND note_type = 'deal'
                         AND content = 'Raised the pilot with them.' AND id = (act.metadata->>'contact_note_id')::uuid) = 1,
                     'copied onto the named person');
  PERFORM pg_temp.is((SELECT count(*) FROM public.contact_notes WHERE contact_id = pg_temp.id('p3')) = 0, 'not onto the main person');
  PERFORM pg_temp.is(pg_temp.err(format('SELECT public.add_crm_deal_note(%L, %L, %L, %L, %L)', dy, a, 'c3_ada', 'x', pg_temp.id('p1')))
                     = '22023 contact_not_on_deal', 'a person not on the deal');
  act := public.add_crm_deal_note(dy, a, 'c3_ada', 'About the one who left.', pg_temp.id('p3'));
  PERFORM pg_temp.is(act.contact_id = pg_temp.id('p3'), 'a person who left may still be written about');
  PERFORM pg_temp.is((SELECT count(*) FROM pg_proc WHERE proname = 'add_crm_deal_note') = 1, 'one signature');
END;
$$;

-- 8. Service role only on every new or changed function ---------------------------------------------------------------------
DO $$
BEGIN
  PERFORM pg_temp.is(NOT EXISTS (
    SELECT 1 FROM pg_proc p JOIN pg_namespace n ON n.oid = p.pronamespace
     WHERE n.nspname = 'public'
       AND p.proname IN ('crm_set_followed', 'crm_set_two_at_once', 'crm_company_followups', 'crm_deal_engagement',
                         'crm_refresh_deal_marks', 'crm_add_deal_mark', 'crm_clear_deal_mark', 'crm_deal_coverage',
                         'crm_accounts_report', 'crm_team_map', 'add_crm_deal_note', 'crm_nurture_contact_of', 'crm_account_map')
       AND (has_function_privilege('anon', p.oid, 'EXECUTE') OR has_function_privilege('authenticated', p.oid, 'EXECUTE')
            OR NOT has_function_privilege('service_role', p.oid, 'EXECUTE'))), 'service role only');
END;
$$;

-- 9. 2,000 deals refresh: one statement, timed ----------------------------------------------------------------------------
DO $$
DECLARE
  s TEXT := 'org_c3_s'; t0 TIMESTAMPTZ; ms NUMERIC; n INT; n2 INT; pipe UUID := public.ensure_crm_default_pipeline('org_c3_s');
BEGIN
  ALTER TABLE public.contacts DISABLE TRIGGER trg_sync_crm_deal_from_contact_stage;
  ALTER TABLE public.company_contacts DISABLE TRIGGER trg_sync_crm_deal_from_company_contact;
  CREATE TEMP TABLE sc ON COMMIT DROP AS
    SELECT g, gen_random_uuid() AS co, gen_random_uuid() AS c1, gen_random_uuid() AS c2 FROM generate_series(1, 2000) g;
  INSERT INTO public.companies (id, organization_id, name) SELECT co, s, 'S' || g FROM sc;
  INSERT INTO public.contacts (id, organization_id, name, pipeline_stage, last_reply_at)
  SELECT c1, s, 'A' || g, 'LEAD', CASE WHEN g % 2 = 0 THEN now() - interval '3 days' END FROM sc
  UNION ALL
  SELECT c2, s, 'B' || g, 'LEAD', CASE WHEN g % 3 = 0 THEN now() - interval '3 days' END FROM sc;
  INSERT INTO public.company_contacts (organization_id, company_id, contact_id)
  SELECT s, co, c1 FROM sc UNION ALL SELECT s, co, c2 FROM sc;
  INSERT INTO public.deals (organization_id, company_id, name, stage, owner_user_id, currency, pipeline_id, source_kind, primary_contact_id)
  SELECT s, co, 'D' || g, 'LEAD', 'c3_s', 'EUR', pipe, 'manual', c1 FROM sc;
  INSERT INTO public.deal_people (deal_id, organization_id, contact_id, role, added_by)
  SELECT d.id, s, sc.c2, CASE WHEN sc.g % 4 = 0 THEN 'decision_maker' ELSE 'champion' END, 'user'
    FROM sc JOIN public.deals d ON d.organization_id = s AND d.company_id = sc.co;
  INSERT INTO public.deal_activities (deal_id, organization_id, activity_type, actor, contact_id, title, created_at)
  SELECT d.id, s, 'email_in', 'system', sc.c2, 'r', now() - interval '1 day'
    FROM sc JOIN public.deals d ON d.organization_id = s AND d.company_id = sc.co WHERE sc.g % 5 = 0;
  ALTER TABLE public.contacts ENABLE TRIGGER trg_sync_crm_deal_from_contact_stage;
  ALTER TABLE public.company_contacts ENABLE TRIGGER trg_sync_crm_deal_from_company_contact;
  ANALYZE public.deals; ANALYZE public.deal_people; ANALYZE public.contacts; ANALYZE public.deal_activities; ANALYZE public.tasks;

  t0 := clock_timestamp();
  n := public.crm_refresh_deal_marks(s);
  ms := round(extract(epoch FROM clock_timestamp() - t0) * 1000, 1);
  -- g 4: c1 engaged, c2 the quiet decision maker: single-threaded with no engaged decision maker
  PERFORM pg_temp.is((SELECT pg_temp.marks(d.id) FROM public.deals d JOIN sc ON sc.co = d.company_id WHERE sc.g = 4)
                     = 'no_decision_maker,single_threaded', 'scale: g 4');
  -- g 60: both engaged, the decision maker among them
  PERFORM pg_temp.is((SELECT pg_temp.marks(d.id) FROM public.deals d JOIN sc ON sc.co = d.company_id WHERE sc.g = 60) = '',
                     'scale: g 60');
  t0 := clock_timestamp();
  n2 := public.crm_refresh_deal_marks(s);
  RAISE NOTICE 'crm_refresh_deal_marks 2000 deals: % rows in % ms; again % rows in % ms', n, ms, n2,
    round(extract(epoch FROM clock_timestamp() - t0) * 1000, 1);
  PERFORM pg_temp.is(n > 2000 AND n2 = 0, 'scale: first refresh opens ' || n || ', second changes ' || n2);
  PERFORM pg_temp.is(ms < 10000, 'scale: 2,000 deals in under 10 s, took ' || ms || ' ms');
END;
$$;

ROLLBACK;
SELECT 'crm-owner-cut3-contract: ok' AS result;
