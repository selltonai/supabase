\set ON_ERROR_STOP on

-- 484 (CRM I-10, I-11): CRM mailboxes. One case per rule: one live mailbox per user, the send reservation (one per
-- task, the 50 a day cap, a retry, a failed send no longer counting), the outbox claim and its holder-only finish,
-- the event store (known mailbox only, one per email id and event), the grace and the three activity types.
-- Run with tests/run-crm-mailboxes-contract.sh. Everything rolls back.
BEGIN;

CREATE FUNCTION pg_temp.refused(p_sql TEXT, p_state TEXT) RETURNS VOID
LANGUAGE plpgsql AS $$
DECLARE
  v_state TEXT;
BEGIN
  BEGIN
    EXECUTE p_sql;
  EXCEPTION WHEN OTHERS THEN
    GET STACKED DIAGNOSTICS v_state = RETURNED_SQLSTATE;
    IF v_state <> p_state THEN
      RAISE EXCEPTION 'expected % for [%], got %', p_state, LEFT(p_sql, 120), v_state;
    END IF;
    RETURN;
  END;
  RAISE EXCEPTION 'expected % for [%], got no error', p_state, LEFT(p_sql, 120);
END;
$$;

INSERT INTO public.organization (id, name) VALUES ('org_mail_a', 'Mail A'), ('org_mail_b', 'Mail B');
INSERT INTO public."user" (id) VALUES ('user_mail_a'), ('user_mail_b');
INSERT INTO public.companies (id, organization_id, name) VALUES
  ('c4840000-0000-4000-8000-000000000001', 'org_mail_a', 'Mail One');
INSERT INTO public.contacts (id, organization_id, name, email) VALUES
  ('a4840000-0000-4000-8000-000000000001', 'org_mail_a', 'Pat Example', 'pat@example.com');
INSERT INTO public.deals (id, organization_id, company_id, name, stage, owner_user_id) VALUES
  ('d4840000-0000-4000-8000-000000000001', 'org_mail_a', 'c4840000-0000-4000-8000-000000000001', 'Deal A', 'LEAD',
   'user_mail_a');
INSERT INTO public.tasks (id, organization_id, title, deal_id, contact_id)
SELECT ('e4840000-0000-4000-8000-' || LPAD(n::TEXT, 12, '0'))::UUID, 'org_mail_a', 'Deal email ' || n,
       'd4840000-0000-4000-8000-000000000001', 'a4840000-0000-4000-8000-000000000001'
FROM GENERATE_SERIES(1, 60) n;

-- 1. One live mailbox per user per workspace; a disconnected one makes room; one row per Unipile account.
INSERT INTO public.crm_mailboxes (id, organization_id, user_id, provider, unipile_account_id, address)
VALUES ('b4840000-0000-4000-8000-000000000001', 'org_mail_a', 'user_mail_a', 'GOOGLE', 'acc_mail_1', 'a@example.com');
SELECT pg_temp.refused($q$
  INSERT INTO public.crm_mailboxes (organization_id, user_id, provider, unipile_account_id)
  VALUES ('org_mail_a', 'user_mail_a', 'OUTLOOK', 'acc_mail_2')
$q$, '23505');
SELECT pg_temp.refused($q$
  INSERT INTO public.crm_mailboxes (organization_id, user_id, provider, unipile_account_id)
  VALUES ('org_mail_b', 'user_mail_b', 'MAIL', 'acc_mail_1')
$q$, '23505');
SELECT pg_temp.refused($q$
  INSERT INTO public.crm_mailboxes (organization_id, user_id, provider, unipile_account_id)
  VALUES ('org_mail_b', 'user_mail_b', 'LINKEDIN', 'acc_mail_9')
$q$, '23514');
SELECT pg_temp.refused($q$
  UPDATE public.crm_mailboxes SET status = 'disconnected' WHERE id = 'b4840000-0000-4000-8000-000000000001'
$q$, '23514');
-- The same user in another workspace is a second mailbox.
INSERT INTO public.crm_mailboxes (id, organization_id, user_id, provider, unipile_account_id)
VALUES ('b4840000-0000-4000-8000-000000000002', 'org_mail_b', 'user_mail_a', 'MAIL', 'acc_mail_3');

-- 2. The send reservation: reserved, already_sent after record_sent, one row per task.
DO $$
DECLARE
  r RECORD;
  v_first UUID;
BEGIN
  SELECT * INTO r FROM public.crm_mailbox_reserve_send('org_mail_a', 'b4840000-0000-4000-8000-000000000001',
    'e4840000-0000-4000-8000-000000000001', 'd4840000-0000-4000-8000-000000000001',
    'a4840000-0000-4000-8000-000000000001', 'pat@example.com', 'Hello', NOW() - INTERVAL '1 hour');
  IF r.outcome <> 'reserved' OR r.message_id IS NULL OR r.sent_today <> 0 THEN
    RAISE EXCEPTION 'case 2: first reservation %', r;
  END IF;
  v_first := r.message_id;
  -- A retry of the same task before the answer keeps the same row (same Idempotency-Key).
  SELECT * INTO r FROM public.crm_mailbox_reserve_send('org_mail_a', 'b4840000-0000-4000-8000-000000000001',
    'e4840000-0000-4000-8000-000000000001', 'd4840000-0000-4000-8000-000000000001',
    'a4840000-0000-4000-8000-000000000001', 'pat@example.com', 'Hello', NOW() - INTERVAL '1 hour');
  IF r.outcome <> 'reserved' OR r.message_id <> v_first THEN
    RAISE EXCEPTION 'case 2: retry %', r;
  END IF;
  IF NOT public.crm_mailbox_record_sent('org_mail_a', v_first, 'trk-1', 'prov-1') THEN
    RAISE EXCEPTION 'case 2: record_sent false';
  END IF;
  IF public.crm_mailbox_record_sent('org_mail_b', v_first, 'trk-x', 'prov-x') THEN
    RAISE EXCEPTION 'case 2: record_sent crossed workspaces';
  END IF;
  SELECT * INTO r FROM public.crm_mailbox_reserve_send('org_mail_a', 'b4840000-0000-4000-8000-000000000001',
    'e4840000-0000-4000-8000-000000000001', 'd4840000-0000-4000-8000-000000000001',
    'a4840000-0000-4000-8000-000000000001', 'pat@example.com', 'Hello', NOW() - INTERVAL '1 hour');
  IF r.outcome <> 'already_sent' THEN
    RAISE EXCEPTION 'case 2: after send %', r;
  END IF;
  IF (SELECT COUNT(*) FROM public.crm_mailbox_messages WHERE task_id = 'e4840000-0000-4000-8000-000000000001') <> 1
     OR (SELECT tracking_id || '|' || provider_id || '|' || send_status FROM public.crm_mailbox_messages
         WHERE id = v_first) <> 'trk-1|prov-1|sent' THEN
    RAISE EXCEPTION 'case 2: stored row wrong';
  END IF;
END $$;

-- 3. The 50 a day cap counts sent and in-flight emails since the start of the day; a failed send stops counting.
DO $$
DECLARE
  r RECORD;
  n INTEGER;
  v_failed UUID;
BEGIN
  FOR n IN 2..50 LOOP
    SELECT * INTO r FROM public.crm_mailbox_reserve_send('org_mail_a', 'b4840000-0000-4000-8000-000000000001',
      ('e4840000-0000-4000-8000-' || LPAD(n::TEXT, 12, '0'))::UUID, 'd4840000-0000-4000-8000-000000000001',
      'a4840000-0000-4000-8000-000000000001', 'pat@example.com', 'Hello ' || n, NOW() - INTERVAL '1 hour');
    IF r.outcome <> 'reserved' THEN
      RAISE EXCEPTION 'case 3: reservation % gave %', n, r;
    END IF;
    IF n = 50 THEN v_failed := r.message_id; END IF;
  END LOOP;
  SELECT * INTO r FROM public.crm_mailbox_reserve_send('org_mail_a', 'b4840000-0000-4000-8000-000000000001',
    'e4840000-0000-4000-8000-000000000051', 'd4840000-0000-4000-8000-000000000001',
    'a4840000-0000-4000-8000-000000000001', 'pat@example.com', 'Hello 51', NOW() - INTERVAL '1 hour');
  IF r.outcome <> 'cap_reached' OR r.sent_today <> 50 THEN
    RAISE EXCEPTION 'case 3: the 51st %', r;
  END IF;
  -- A day that starts later (the next day) has room again.
  SELECT * INTO r FROM public.crm_mailbox_reserve_send('org_mail_a', 'b4840000-0000-4000-8000-000000000001',
    'e4840000-0000-4000-8000-000000000051', 'd4840000-0000-4000-8000-000000000001',
    'a4840000-0000-4000-8000-000000000001', 'pat@example.com', 'Hello 51', NOW() + INTERVAL '1 minute');
  IF r.outcome <> 'reserved' OR r.sent_today <> 0 THEN
    RAISE EXCEPTION 'case 3: next day %', r;
  END IF;
  IF NOT public.crm_mailbox_release_send('org_mail_a', r.message_id, 'next day test') THEN
    RAISE EXCEPTION 'case 3: release of the next-day row';
  END IF;
  -- A failed send releases its slot for today.
  IF NOT public.crm_mailbox_release_send('org_mail_a', v_failed, 'recipient_rejected') THEN
    RAISE EXCEPTION 'case 3: release false';
  END IF;
  IF public.crm_mailbox_release_send('org_mail_a', v_failed, 'again') THEN
    RAISE EXCEPTION 'case 3: a failed row released twice';
  END IF;
  SELECT * INTO r FROM public.crm_mailbox_reserve_send('org_mail_a', 'b4840000-0000-4000-8000-000000000001',
    'e4840000-0000-4000-8000-000000000051', 'd4840000-0000-4000-8000-000000000001',
    'a4840000-0000-4000-8000-000000000001', 'pat@example.com', 'Hello 51', NOW() - INTERVAL '1 hour');
  IF r.outcome <> 'reserved' OR r.sent_today <> 49 THEN
    RAISE EXCEPTION 'case 3: after a failed send %', r;
  END IF;
  -- The failed task retries on its own row.
  SELECT * INTO r FROM public.crm_mailbox_reserve_send('org_mail_a', 'b4840000-0000-4000-8000-000000000001',
    'e4840000-0000-4000-8000-000000000050', 'd4840000-0000-4000-8000-000000000001',
    'a4840000-0000-4000-8000-000000000001', 'pat@example.com', 'Hello 50', NOW() - INTERVAL '1 hour');
  IF r.outcome <> 'cap_reached' THEN
    RAISE EXCEPTION 'case 3: the failed task over the cap %', r;
  END IF;
END $$;

-- 4. A mailbox that is not active reserves nothing.
UPDATE public.crm_mailboxes SET status = 'needs_reconnect' WHERE id = 'b4840000-0000-4000-8000-000000000001';
DO $$
DECLARE
  r RECORD;
BEGIN
  SELECT * INTO r FROM public.crm_mailbox_reserve_send('org_mail_a', 'b4840000-0000-4000-8000-000000000001',
    'e4840000-0000-4000-8000-000000000052', 'd4840000-0000-4000-8000-000000000001',
    'a4840000-0000-4000-8000-000000000001', 'pat@example.com', 'Hello', NOW() - INTERVAL '1 hour');
  IF r.outcome <> 'mailbox_not_active' THEN
    RAISE EXCEPTION 'case 4: %', r;
  END IF;
  SELECT * INTO r FROM public.crm_mailbox_reserve_send('org_mail_b', 'b4840000-0000-4000-8000-000000000001',
    'e4840000-0000-4000-8000-000000000052', 'd4840000-0000-4000-8000-000000000001',
    'a4840000-0000-4000-8000-000000000001', 'pat@example.com', 'Hello', NOW() - INTERVAL '1 hour');
  IF r.outcome <> 'mailbox_not_active' THEN
    RAISE EXCEPTION 'case 4: another workspace %', r;
  END IF;
END $$;
UPDATE public.crm_mailboxes SET status = 'active' WHERE id = 'b4840000-0000-4000-8000-000000000001';

-- 5. The outbox: one open row per task (a second queue moves it), claim when due, only the holder ends it.
DO $$
DECLARE
  v_id UUID;
  v_again UUID;
  r public.crm_mailbox_outbox%ROWTYPE;
  n INTEGER;
BEGIN
  v_id := public.crm_mailbox_queue('org_mail_a', 'b4840000-0000-4000-8000-000000000001',
    'e4840000-0000-4000-8000-000000000053', 'd4840000-0000-4000-8000-000000000001', 'outside_hours',
    NOW() + INTERVAL '1 hour', 'user_mail_a');
  v_again := public.crm_mailbox_queue('org_mail_a', 'b4840000-0000-4000-8000-000000000001',
    'e4840000-0000-4000-8000-000000000053', 'd4840000-0000-4000-8000-000000000001', 'outside_hours',
    NOW() - INTERVAL '1 minute', 'user_mail_a');
  IF v_id <> v_again THEN
    RAISE EXCEPTION 'case 5: a second queue made a second row';
  END IF;
  PERFORM public.crm_mailbox_queue('org_mail_a', 'b4840000-0000-4000-8000-000000000001',
    'e4840000-0000-4000-8000-000000000054', 'd4840000-0000-4000-8000-000000000001', 'outside_hours',
    NOW() + INTERVAL '1 hour', 'user_mail_a');
  SELECT COUNT(*) INTO n FROM public.crm_mailbox_claim_outbox(20, 300);
  IF n <> 1 THEN
    RAISE EXCEPTION 'case 5: % rows claimed, want only the due one', n;
  END IF;
  SELECT * INTO r FROM public.crm_mailbox_outbox WHERE id = v_id;
  IF r.status <> 'sending' OR r.attempts <> 1 OR r.locked_until IS NULL THEN
    RAISE EXCEPTION 'case 5: claimed row %', r;
  END IF;
  IF (SELECT COUNT(*) FROM public.crm_mailbox_claim_outbox(20, 300)) <> 0 THEN
    RAISE EXCEPTION 'case 5: a claimed row was claimed again';
  END IF;
  IF public.crm_mailbox_finish_outbox(v_id, r.locked_until + INTERVAL '1 second', 'sent') THEN
    RAISE EXCEPTION 'case 5: a stranger ended the claim';
  END IF;
  -- A 429 puts it back for the next open hour.
  IF NOT public.crm_mailbox_finish_outbox(v_id, r.locked_until, 'wait', NOW() - INTERVAL '1 second', 'rate_limited',
      'unipile 429') THEN
    RAISE EXCEPTION 'case 5: wait refused';
  END IF;
  SELECT * INTO r FROM public.crm_mailbox_claim_outbox(20, 300);
  IF r.id <> v_id OR r.attempts <> 2 OR r.wait_reason <> 'rate_limited' THEN
    RAISE EXCEPTION 'case 5: reclaim %', r;
  END IF;
  -- A claim left past its lock is taken back.
  UPDATE public.crm_mailbox_outbox SET locked_until = NOW() - INTERVAL '1 second' WHERE id = v_id;
  SELECT * INTO r FROM public.crm_mailbox_claim_outbox(20, 300);
  IF r.id <> v_id OR r.attempts <> 3 THEN
    RAISE EXCEPTION 'case 5: stale take-back %', r;
  END IF;
  IF NOT public.crm_mailbox_finish_outbox(v_id, r.locked_until, 'sent') THEN
    RAISE EXCEPTION 'case 5: sent refused';
  END IF;
  IF (SELECT status FROM public.crm_mailbox_outbox WHERE id = v_id) <> 'sent'
     OR (SELECT sent_at FROM public.crm_mailbox_outbox WHERE id = v_id) IS NULL THEN
    RAISE EXCEPTION 'case 5: not marked sent';
  END IF;
  -- After it is sent, the task may be queued again (a new row).
  v_again := public.crm_mailbox_queue('org_mail_a', 'b4840000-0000-4000-8000-000000000001',
    'e4840000-0000-4000-8000-000000000053', 'd4840000-0000-4000-8000-000000000001', 'daily_cap',
    NOW() + INTERVAL '1 day', NULL);
  IF v_again = v_id THEN
    RAISE EXCEPTION 'case 5: a sent row was reused';
  END IF;
END $$;
SELECT pg_temp.refused($q$
  SELECT public.crm_mailbox_finish_outbox(gen_random_uuid(), NOW(), 'done')
$q$, '22023');
SELECT pg_temp.refused($q$
  SELECT public.crm_mailbox_finish_outbox(gen_random_uuid(), NOW(), 'wait')
$q$, '22023');

-- 6. Events: stored for a known mailbox only, once per email id and event; other events and unknown accounts store
--    nothing.
DO $$
BEGIN
  IF public.crm_mailbox_store_event('acc_mail_1', 'em-1', 'mail_received', '{"subject":"Re: Hello"}') <> 'stored' THEN
    RAISE EXCEPTION 'case 6: first store';
  END IF;
  IF public.crm_mailbox_store_event('acc_mail_1', 'em-1', 'mail_received', '{"subject":"Re: Hello"}') <> 'duplicate' THEN
    RAISE EXCEPTION 'case 6: repeat';
  END IF;
  IF public.crm_mailbox_store_event('acc_mail_1', 'em-1', 'mail_sent', '{"tracking_id":"trk-1"}') <> 'stored' THEN
    RAISE EXCEPTION 'case 6: the same email, another event';
  END IF;
  IF public.crm_mailbox_store_event('acc_unknown', 'em-2', 'mail_received', '{}') <> 'unknown_mailbox' THEN
    RAISE EXCEPTION 'case 6: unknown account';
  END IF;
  IF public.crm_mailbox_store_event('acc_mail_1', 'em-3', 'mail_moved', '{}') <> 'ignored_event' THEN
    RAISE EXCEPTION 'case 6: mail_moved';
  END IF;
  IF (SELECT COUNT(*) FROM public.crm_mailbox_events) <> 2
     OR (SELECT COUNT(*) FROM public.crm_mailbox_events WHERE organization_id = 'org_mail_a') <> 2 THEN
    RAISE EXCEPTION 'case 6: stored rows wrong';
  END IF;
  UPDATE public.crm_mailboxes SET status = 'disconnected', disconnected_at = NOW()
  WHERE id = 'b4840000-0000-4000-8000-000000000002';
  IF public.crm_mailbox_store_event('acc_mail_3', 'em-4', 'mail_received', '{}') <> 'unknown_mailbox' THEN
    RAISE EXCEPTION 'case 6: a disconnected mailbox stored an event';
  END IF;
END $$;
SELECT pg_temp.refused($q$
  SELECT public.crm_mailbox_store_event('acc_mail_1', '', 'mail_received', '{}')
$q$, '22023');
-- A handled event may drop its payload; a waiting one may not.
SELECT pg_temp.refused($q$
  UPDATE public.crm_mailbox_events SET payload = NULL WHERE email_id = 'em-1' AND event = 'mail_received'
$q$, '23514');
UPDATE public.crm_mailbox_events SET status = 'done', payload = NULL, processed_at = NOW()
WHERE email_id = 'em-1' AND event = 'mail_received';

-- 7. Grace: a workspace created before the release has 30 days; one created on or after it has none.
ALTER TABLE public.organization ADD COLUMN IF NOT EXISTS created_at TIMESTAMPTZ;
UPDATE public.organization SET created_at = (SELECT released_at FROM public.crm_mailbox_release) - INTERVAL '1 day'
WHERE id = 'org_mail_a';
UPDATE public.organization SET created_at = (SELECT released_at FROM public.crm_mailbox_release)
WHERE id = 'org_mail_b';
DO $$
BEGIN
  IF public.crm_mailbox_grace_until('org_mail_a')
     <> (SELECT released_at + INTERVAL '30 days' FROM public.crm_mailbox_release) THEN
    RAISE EXCEPTION 'case 7: old workspace has no grace';
  END IF;
  IF public.crm_mailbox_grace_until('org_mail_b') IS NOT NULL THEN
    RAISE EXCEPTION 'case 7: a new workspace has grace';
  END IF;
  IF public.crm_mailbox_grace_until('org_missing') IS NOT NULL THEN
    RAISE EXCEPTION 'case 7: an unknown workspace has grace';
  END IF;
  IF (SELECT COUNT(*) FROM public.crm_mailbox_release) <> 1 THEN
    RAISE EXCEPTION 'case 7: release rows';
  END IF;
END $$;

-- 8. Activity types: the three new ones are allowed, an unknown one is still refused.
INSERT INTO public.deal_activities (deal_id, organization_id, activity_type, title)
VALUES ('d4840000-0000-4000-8000-000000000001', 'org_mail_a', 'crm_email_out', 'Email sent'),
       ('d4840000-0000-4000-8000-000000000001', 'org_mail_a', 'crm_email_in', 'Reply'),
       ('d4840000-0000-4000-8000-000000000001', 'org_mail_a', 'owner_email', 'Owner email'),
       ('d4840000-0000-4000-8000-000000000001', 'org_mail_a', 'labels_change', 'Labels');
SELECT pg_temp.refused($q$
  INSERT INTO public.deal_activities (deal_id, organization_id, activity_type, title)
  VALUES ('d4840000-0000-4000-8000-000000000001', 'org_mail_a', 'mail_bogus', 'x')
$q$, '23514');

-- 9. Security: no table or function open to anon or authenticated.
DO $$
BEGIN
  IF EXISTS (
    SELECT 1 FROM information_schema.role_table_grants
    WHERE table_schema = 'public' AND table_name LIKE 'crm_mailbox%' AND grantee IN ('anon', 'authenticated')
  ) THEN
    RAISE EXCEPTION 'case 9: a CRM mailbox table is granted to anon or authenticated';
  END IF;
  IF EXISTS (
    SELECT 1 FROM pg_proc p JOIN pg_namespace s ON s.oid = p.pronamespace
    WHERE s.nspname = 'public' AND p.proname LIKE 'crm_mailbox%'
      AND (HAS_FUNCTION_PRIVILEGE('anon', p.oid, 'EXECUTE') OR HAS_FUNCTION_PRIVILEGE('authenticated', p.oid, 'EXECUTE'))
  ) THEN
    RAISE EXCEPTION 'case 9: a CRM mailbox function is open to anon or authenticated';
  END IF;
  IF EXISTS (
    SELECT 1 FROM pg_class c JOIN pg_namespace s ON s.oid = c.relnamespace
    WHERE s.nspname = 'public' AND c.relkind = 'r' AND c.relname LIKE 'crm_mailbox%' AND NOT c.relrowsecurity
  ) THEN
    RAISE EXCEPTION 'case 9: a CRM mailbox table without row level security';
  END IF;
END $$;

ROLLBACK;
\echo 'crm-mailboxes-contract: all cases passed'
