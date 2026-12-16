-- Migration 555's contract. Run by tests/run-backoffice-cs-agent-counts-contract.sh on a disposable database, in one
-- transaction (now() is the same instant in the fixtures and in the functions). Its fixtures are removed at the end, so
-- 434's own contract can run on the same database after the rollback.

-- Every check that passes adds a row; the last statement reports the count.
CREATE TEMP TABLE contract_555_passed (n serial, what text NOT NULL);

-- The shape: signatures, results, volatility, security and grants as 434 left them; the helper is service role only.
DO $$
DECLARE c record;
BEGIN
  FOR c IN SELECT * FROM contract_555.functions_434 LOOP
    IF pg_get_function_result(to_regprocedure(c.signature))
       IS DISTINCT FROM split_part(split_part(c.definition, 'RETURNS ', 2), E'\n', 1) THEN
      RAISE EXCEPTION '555 changed the result of %', c.signature;
    END IF;
    IF (SELECT proacl::text FROM pg_proc WHERE oid = to_regprocedure(c.signature)) IS DISTINCT FROM c.acl THEN
      RAISE EXCEPTION '555 changed the grants on %', c.signature;
    END IF;
    IF (SELECT provolatile <> 's' OR prosecdef OR NOT ('search_path=public' = ANY (proconfig))
        FROM pg_proc WHERE oid = to_regprocedure(c.signature)) THEN
      RAISE EXCEPTION '% is not STABLE, SECURITY INVOKER with search_path public', c.signature;
    END IF;
  END LOOP;
  IF has_function_privilege('anon', 'public.backoffice_cs_counted_reply(text,jsonb)', 'EXECUTE')
     OR has_function_privilege('authenticated', 'public.backoffice_cs_counted_reply(text,jsonb)', 'EXECUTE')
     OR NOT has_function_privilege('service_role', 'public.backoffice_cs_counted_reply(text,jsonb)', 'EXECUTE') THEN
    RAISE EXCEPTION 'the helper''s grants are wrong';
  END IF;
  IF (SELECT provolatile FROM pg_proc WHERE oid = 'public.backoffice_cs_counted_reply(text,jsonb)'::regprocedure) <> 'i' THEN
    RAISE EXCEPTION 'the helper is not IMMUTABLE';
  END IF;
  IF position('public.campaign_emails' IN pg_get_functiondef('public.backoffice_cs_segment_inputs_v1()'::regprocedure)) > 0
     OR position('public.campaign_emails' IN pg_get_functiondef('public.backoffice_cs_workspace_facts_v1(text)'::regprocedure)) > 0 THEN
    RAISE EXCEPTION 'a function still reads campaign_emails';
  END IF;
  INSERT INTO contract_555_passed (what) VALUES ('shape, grants, helper, no campaign_emails');
END $$;

-- What a reply from a person is (the engine's counted_reply). --------------------------------------------------
DO $$
BEGIN
  IF NOT public.backoffice_cs_counted_reply('review_reply', '{}')
     OR NOT public.backoffice_cs_counted_reply('review_draft', '{"email_type": "reply"}')
     OR NOT public.backoffice_cs_counted_reply('review_reply', '{"classification": {"final": "INTERESTED"}}')
     OR NOT public.backoffice_cs_counted_reply('review_reply', '{"bounce_type": ""}') THEN
    RAISE EXCEPTION 'a reply from a person is not counted';
  END IF;
  IF public.backoffice_cs_counted_reply('review_draft', '{}')
     OR public.backoffice_cs_counted_reply('meeting', '{}')
     OR public.backoffice_cs_counted_reply('review_reply', '{"classification": "out_of_office"}')
     OR public.backoffice_cs_counted_reply('review_reply', '{"intent_classification": {"classification": "AUTO_REPLY"}}')
     OR public.backoffice_cs_counted_reply('review_reply', '{"top_level_classification": {"final": " bounce "}}')
     OR public.backoffice_cs_counted_reply('review_reply', '{"reply_type": "OOO"}')
     OR public.backoffice_cs_counted_reply('review_reply', '{"sub_intent": "delivery_failure"}')
     OR public.backoffice_cs_counted_reply('review_reply', '{"is_out_of_office": true}')
     OR public.backoffice_cs_counted_reply('review_reply', '{"delivery_failure": "1"}')
     OR public.backoffice_cs_counted_reply('review_reply', '{"bounce_type": "hard"}')
     OR public.backoffice_cs_counted_reply('review_reply', '{"policy_reason": "delivery_failure:mailbox_full"}') THEN
    RAISE EXCEPTION 'something that is not a reply from a person is counted';
  END IF;
  INSERT INTO contract_555_passed (what) VALUES ('counted reply: 4 counted, 11 not');
END $$;

-- A workspace that sends through tasks, the way production does. ------------------------------------------------
INSERT INTO public.organization (id, name, created_at, onboarding_status) VALUES
  ('c5_send', 'Sending Co', now() - interval '90 days', 'launched'),
  ('c5_none', 'Silent Co', now() - interval '90 days', 'launched');
INSERT INTO public.campaigns (id, organization_id, user_id, name, status, created_at, launched_at) VALUES
  ('00000000-0000-0000-0000-0000000005c1', 'c5_send', 'u_c5', 'Play one', 'active', now() - interval '60 days', now() - interval '59 days'),
  ('00000000-0000-0000-0000-0000000005c2', 'c5_send', 'u_c5', 'Play two', 'active', now() - interval '60 days', now() - interval '59 days');

INSERT INTO public.tasks (organization_id, title, task_type, status, campaign_id, created_at, sent_at, send_status, metadata, conversation_summary) VALUES
  -- Sent in 30 days: 3 counted (two in play one, one nurture in play two).
  ('c5_send', 's1', 'review_draft', 'completed', '00000000-0000-0000-0000-0000000005c1', now() - interval '20 days', now() - interval '2 days', 'sent_success', '{}', '{}'),
  ('c5_send', 's2', 'review_draft', 'completed', '00000000-0000-0000-0000-0000000005c1', now() - interval '40 days', now() - interval '29 days', 'sent_success', '{}', '{}'),
  ('c5_send', 's3', 'nurture_reminder', 'completed', '00000000-0000-0000-0000-0000000005c2', now() - interval '10 days', now() - interval '9 days', 'sent_success', '{}', '{}'),
  -- Not counted as sent: older than 30 days, failed, still sending, our answer to a reply.
  ('c5_send', 'x1', 'review_draft', 'completed', '00000000-0000-0000-0000-0000000005c1', now() - interval '50 days', now() - interval '31 days', 'sent_success', '{}', '{}'),
  ('c5_send', 'x2', 'review_draft', 'completed', '00000000-0000-0000-0000-0000000005c1', now() - interval '5 days', now() - interval '5 days', 'sent_failed', '{}', '{}'),
  ('c5_send', 'x3', 'review_draft', 'in_progress', '00000000-0000-0000-0000-0000000005c1', now() - interval '1 day', now() - interval '1 day', 'sending', '{}', '{}'),
  ('c5_send', 'x4', 'review_draft', 'completed', '00000000-0000-0000-0000-0000000005c1', now() - interval '3 days', now() - interval '3 days', 'sent_success', '{"email_type": "reply", "classification": "OUT_OF_OFFICE"}', '{}'),
  -- Replies in 30 days: 3 counted (one positive by metadata, one positive by the summary, one booked).
  ('c5_send', 'r1', 'review_reply', 'completed', '00000000-0000-0000-0000-0000000005c1', now() - interval '4 days', NULL, 'not_sent', '{"sentiment": "interested"}', '{}'),
  ('c5_send', 'r2', 'review_reply', 'pending', '00000000-0000-0000-0000-0000000005c2', now() - interval '6 days', NULL, 'not_sent', '{"sentiment": "UNKNOWN"}', '{"intents": {"sentiment": "POSITIVE"}}'),
  ('c5_send', 'r3', 'review_reply', 'completed', '00000000-0000-0000-0000-0000000005c2', now() - interval '8 days', NULL, 'not_sent', '{"reply_writer": {"job": "booked"}, "sentiment": "NEUTRAL"}', '{}'),
  -- Not counted as replies: an out of office in 30 days, a reply older than 30 days (still the last reply? no: r1 is newer).
  ('c5_send', 'r4', 'review_reply', 'completed', '00000000-0000-0000-0000-0000000005c1', now() - interval '2 days', NULL, 'not_sent', '{"is_out_of_office": true}', '{}'),
  ('c5_send', 'r5', 'review_reply', 'completed', '00000000-0000-0000-0000-0000000005c1', now() - interval '40 days', NULL, 'not_sent', '{"sentiment": "POSITIVE"}', '{}'),
  -- Meetings: a meeting task in 30 days and r3 (booked) = 2 in 30 days; an old meeting task adds to the total only.
  ('c5_send', 'm1', 'meeting', 'pending', '00000000-0000-0000-0000-0000000005c1', now() - interval '3 days', NULL, 'not_sent', '{}', '{}'),
  ('c5_send', 'm2', 'meeting', 'completed', '00000000-0000-0000-0000-0000000005c1', now() - interval '50 days', NULL, 'not_sent', '{}', '{}');
-- campaign_emails is no longer read: a sent and replied row here must not count.
INSERT INTO public.contacts (id, organization_id, name) VALUES ('00000000-0000-0000-0000-0000000005a1', 'c5_send', 'Prospect');
INSERT INTO public.campaign_emails (campaign_id, contact_id, organization_id, subject, content, sent_at, replied_at, classification) VALUES
  ('00000000-0000-0000-0000-0000000005c1', '00000000-0000-0000-0000-0000000005a1', 'c5_send', 'old', 'old',
   now() - interval '1 day', now() - interval '1 day', '{"intent": "positive_intent"}');

-- The rollup. ------------------------------------------------------------------------------------------------------
DO $$
DECLARE r record;
BEGIN
  SELECT * INTO r FROM public.backoffice_cs_segment_inputs_v1() WHERE organization_id = 'c5_send';
  IF r.emails_sent_30d <> 3 THEN RAISE EXCEPTION 'rollup emails_sent_30d is %, expected 3', r.emails_sent_30d; END IF;
  IF r.replies_30d <> 3 THEN RAISE EXCEPTION 'rollup replies_30d is %, expected 3', r.replies_30d; END IF;
  IF r.meetings_30d <> 2 THEN RAISE EXCEPTION 'rollup meetings_30d is %, expected 2', r.meetings_30d; END IF;
  SELECT * INTO r FROM public.backoffice_cs_segment_inputs_v1() WHERE organization_id = 'c5_none';
  IF r.emails_sent_30d <> 0 OR r.replies_30d <> 0 OR r.meetings_30d <> 0 THEN
    RAISE EXCEPTION 'a workspace with no tasks counts something';
  END IF;
  INSERT INTO contract_555_passed (what) VALUES ('rollup: 3 sent, 3 replies, 2 meetings; none for a silent workspace');
END $$;

-- The facts. -------------------------------------------------------------------------------------------------------
DO $$
DECLARE f jsonb; a jsonb; p1 jsonb; p2 jsonb;
BEGIN
  f := public.backoffice_cs_workspace_facts_v1('c5_send');
  a := f->'outcomes';
  IF (a->>'emails_sent')::int <> 3 THEN RAISE EXCEPTION 'facts emails_sent is %, expected 3', a->>'emails_sent'; END IF;
  IF (a->>'replies')::int <> 3 THEN RAISE EXCEPTION 'facts replies is %, expected 3', a->>'replies'; END IF;
  IF (a->>'positive_replies')::int <> 2 THEN RAISE EXCEPTION 'facts positive_replies is %, expected 2', a->>'positive_replies'; END IF;
  IF (a->>'meetings')::int <> 2 THEN RAISE EXCEPTION 'facts meetings is %, expected 2', a->>'meetings'; END IF;
  IF (a->>'meetings_total')::int <> 3 THEN RAISE EXCEPTION 'facts meetings_total is %, expected 3', a->>'meetings_total'; END IF;
  SELECT x INTO p1 FROM jsonb_array_elements(f->'plays'->'items') x WHERE x->>'name' = 'Play one';
  SELECT x INTO p2 FROM jsonb_array_elements(f->'plays'->'items') x WHERE x->>'name' = 'Play two';
  IF (p1->>'sent_30d')::int <> 2 OR (p2->>'sent_30d')::int <> 1 THEN
    RAISE EXCEPTION 'per play sent_30d is % and %, expected 2 and 1', p1->>'sent_30d', p2->>'sent_30d';
  END IF;
  IF (p1->>'replies_30d')::int <> 1 OR (p2->>'replies_30d')::int <> 2 THEN
    RAISE EXCEPTION 'per play replies_30d is % and %, expected 1 and 2', p1->>'replies_30d', p2->>'replies_30d';
  END IF;
  IF (p1->>'meetings_30d')::int <> 1 OR (p2->>'meetings_30d')::int <> 1 THEN
    RAISE EXCEPTION 'per play meetings_30d is % and %, expected 1 and 1', p1->>'meetings_30d', p2->>'meetings_30d';
  END IF;
  a := public.backoffice_cs_workspace_facts_v1('c5_none')->'outcomes';
  IF (a->>'emails_sent')::int <> 0 OR (a->>'replies')::int <> 0 OR (a->>'meetings')::int <> 0 THEN
    RAISE EXCEPTION 'facts of a workspace with no tasks count something';
  END IF;
  INSERT INTO contract_555_passed (what) VALUES ('facts: totals and per play from tasks');
END $$;

-- Clean up, so 434's contract can run after the rollback.
DELETE FROM public.campaign_emails WHERE organization_id LIKE 'c5\_%';
DELETE FROM public.tasks WHERE organization_id LIKE 'c5\_%';
DELETE FROM public.contacts WHERE organization_id LIKE 'c5\_%';
DELETE FROM public.campaigns WHERE organization_id LIKE 'c5\_%';
DELETE FROM public.organization WHERE id LIKE 'c5\_%';

SELECT format('backoffice cs agent counts contract: %s checks passed', count(*)) AS result FROM contract_555_passed;
