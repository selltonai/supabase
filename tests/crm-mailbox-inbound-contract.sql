\set ON_ERROR_STOP on

-- 487 (CRM I-11): the inbound side of the CRM mailbox. One case per rule: the event claim (one mailbox, due only,
-- SKIP LOCKED, attempts) and its holder-only finish (done clears the payload, dropped deletes, retry waits and fails at
-- 5), the mail_sent fill (tracking id, else provider id), the deal-person lookup (owner only, person before company),
-- the owner's own email (one row, one activity, last_activity_at moved, refusals), the reply row and the job sweep.
-- Run with tests/run-crm-mailbox-inbound-contract.sh. Everything rolls back.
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

CREATE FUNCTION pg_temp.check(p_ok BOOLEAN, p_what TEXT) RETURNS VOID
LANGUAGE plpgsql AS $$
BEGIN
  IF p_ok IS NOT TRUE THEN
    RAISE EXCEPTION 'check failed: %', p_what;
  END IF;
END;
$$;

-- 352's activity key and its unique index, as on stage (352's task trigger does not fit the bootstrap's tasks table).
ALTER TABLE public.deal_activities ADD COLUMN IF NOT EXISTS source_event_key TEXT;
CREATE UNIQUE INDEX IF NOT EXISTS idx_deal_activities_org_source_event
  ON public.deal_activities (organization_id, source_event_key) WHERE source_event_key IS NOT NULL;

INSERT INTO public.organization (id, name) VALUES ('org_in_a', 'Inbound A'), ('org_in_b', 'Inbound B');
INSERT INTO public."user" (id) VALUES ('user_in_a'), ('user_in_other'), ('user_in_b');
INSERT INTO public.companies (id, organization_id, name) VALUES
  ('c4870000-0000-4000-8000-000000000001', 'org_in_a', 'Inbound One'),
  ('c4870000-0000-4000-8000-000000000002', 'org_in_a', 'Inbound Two');
INSERT INTO public.contacts (id, organization_id, name, email) VALUES
  ('a4870000-0000-4000-8000-000000000001', 'org_in_a', 'Pat Example', 'pat@example.com'),
  ('a4870000-0000-4000-8000-000000000002', 'org_in_a', 'Sam Example', 'sam@example.com'),
  ('a4870000-0000-4000-8000-000000000003', 'org_in_a', 'Kim Example', 'kim@example.com'),
  ('a4870000-0000-4000-8000-000000000009', 'org_in_b', 'Pat Elsewhere', 'pat@example.com');
INSERT INTO public.company_contacts (organization_id, company_id, contact_id) VALUES
  ('org_in_a', 'c4870000-0000-4000-8000-000000000001', 'a4870000-0000-4000-8000-000000000001'),
  ('org_in_a', 'c4870000-0000-4000-8000-000000000001', 'a4870000-0000-4000-8000-000000000002'),
  ('org_in_a', 'c4870000-0000-4000-8000-000000000002', 'a4870000-0000-4000-8000-000000000003');
INSERT INTO public.deals (id, organization_id, company_id, name, stage, owner_user_id, last_activity_at) VALUES
  ('d4870000-0000-4000-8000-000000000001', 'org_in_a', 'c4870000-0000-4000-8000-000000000001', 'Deal One', 'LEAD',
   'user_in_a', NOW() - INTERVAL '30 days'),
  ('d4870000-0000-4000-8000-000000000002', 'org_in_a', 'c4870000-0000-4000-8000-000000000002', 'Deal Two', 'LEAD',
   'user_in_other', NOW() - INTERVAL '30 days');
INSERT INTO public.deal_people (deal_id, organization_id, contact_id) VALUES
  ('d4870000-0000-4000-8000-000000000001', 'org_in_a', 'a4870000-0000-4000-8000-000000000001');
INSERT INTO public.crm_mailboxes (id, organization_id, user_id, provider, unipile_account_id, address) VALUES
  ('b4870000-0000-4000-8000-000000000001', 'org_in_a', 'user_in_a', 'GOOGLE', 'acc_in_1', 'owner@example.com'),
  ('b4870000-0000-4000-8000-000000000002', 'org_in_b', 'user_in_b', 'OUTLOOK', 'acc_in_2', 'b@example.com');

-- 1. Claim: one mailbox's due events, oldest first; another mailbox's event and a later not_before are not taken.
SELECT pg_temp.check(public.crm_mailbox_store_event('acc_in_1', 'em_1', 'mail_received', '{"n": 1}') = 'stored', 'store 1');
SELECT pg_temp.check(public.crm_mailbox_store_event('acc_in_1', 'em_2', 'mail_sent', '{"n": 2}') = 'stored', 'store 2');
SELECT pg_temp.check(public.crm_mailbox_store_event('acc_in_1', 'em_3', 'mail_sent', '{"n": 3}') = 'stored', 'store 3');
SELECT pg_temp.check(public.crm_mailbox_store_event('acc_in_2', 'em_9', 'mail_sent', '{"n": 9}') = 'stored', 'store 9');
UPDATE public.crm_mailbox_events SET not_before = NOW() + INTERVAL '1 hour' WHERE email_id = 'em_3';
SELECT pg_temp.refused($q$SELECT * FROM public.crm_mailbox_claim_events(NULL, 5, 60)$q$, '22023');

CREATE TEMP TABLE claimed AS
SELECT * FROM public.crm_mailbox_claim_events('b4870000-0000-4000-8000-000000000001', 10, 60);
SELECT pg_temp.check((SELECT COUNT(*) FROM claimed) = 2, 'two due events of the mailbox are claimed');
SELECT pg_temp.check((SELECT BOOL_AND(status = 'running' AND attempts = 1 AND locked_until > NOW()) FROM claimed),
                     'claimed rows are running with one attempt');
SELECT pg_temp.check(NOT EXISTS (SELECT 1 FROM claimed WHERE email_id IN ('em_3', 'em_9')), 'later and other events stay');
SELECT pg_temp.check((SELECT COUNT(*) FROM public.crm_mailbox_claim_events('b4870000-0000-4000-8000-000000000001', 10, 60)) = 0,
                     'a second claim takes nothing while the lock holds');

-- 2. Finish: only the holder; done clears the payload; dropped deletes; retry waits.
SELECT pg_temp.check(
  public.crm_mailbox_finish_event((SELECT id FROM claimed WHERE email_id = 'em_1'), NOW(), 'done', 'x') = FALSE,
  'a wrong lock token ends nothing');
SELECT pg_temp.refused($q$SELECT public.crm_mailbox_finish_event(1, NOW(), 'sent')$q$, '22023');
SELECT pg_temp.check(
  public.crm_mailbox_finish_event((SELECT id FROM claimed WHERE email_id = 'em_1'),
                                  (SELECT locked_until FROM claimed WHERE email_id = 'em_1'), 'dropped', 'no_match'),
  'dropped answers true');
SELECT pg_temp.check(NOT EXISTS (SELECT 1 FROM public.crm_mailbox_events WHERE email_id = 'em_1'),
                     'a dropped event is deleted (C54)');
SELECT pg_temp.check(
  public.crm_mailbox_finish_event((SELECT id FROM claimed WHERE email_id = 'em_2'),
                                  (SELECT locked_until FROM claimed WHERE email_id = 'em_2'), 'retry', 'send_not_recorded',
                                  NOW() + INTERVAL '2 minutes'),
  'retry answers true');
SELECT pg_temp.check((SELECT status = 'waiting' AND not_before > NOW() AND payload IS NOT NULL AND result = 'send_not_recorded'
                      FROM public.crm_mailbox_events WHERE email_id = 'em_2'), 'a retry waits with its payload');
-- A retry at 5 attempts fails and clears the payload.
UPDATE public.crm_mailbox_events SET not_before = NULL, attempts = 4 WHERE email_id = 'em_2';
CREATE TEMP TABLE claimed2 AS
SELECT * FROM public.crm_mailbox_claim_events('b4870000-0000-4000-8000-000000000001', 10, 60);
SELECT pg_temp.check((SELECT attempts FROM claimed2 WHERE email_id = 'em_2') = 5, 'fifth attempt');
SELECT pg_temp.check(public.crm_mailbox_finish_event((SELECT id FROM claimed2), (SELECT locked_until FROM claimed2), 'retry'),
                     'retry at five answers true');
SELECT pg_temp.check((SELECT status = 'failed' AND payload IS NULL AND result = 'retries_exhausted' AND processed_at IS NOT NULL
                      FROM public.crm_mailbox_events WHERE email_id = 'em_2'), 'a fifth retry fails and clears the payload');
-- An expired lock is taken back; at 5 attempts it is failed instead.
UPDATE public.crm_mailbox_events SET not_before = NULL WHERE email_id = 'em_3';
CREATE TEMP TABLE claimed3 AS
SELECT * FROM public.crm_mailbox_claim_events('b4870000-0000-4000-8000-000000000001', 10, 60);
UPDATE public.crm_mailbox_events SET locked_until = NOW() - INTERVAL '1 second' WHERE email_id = 'em_3';
SELECT pg_temp.check((SELECT attempts FROM public.crm_mailbox_claim_events('b4870000-0000-4000-8000-000000000001', 10, 60)) = 2,
                     'an expired lock is taken back as a new attempt');
UPDATE public.crm_mailbox_events SET locked_until = NOW() - INTERVAL '1 second', attempts = 5 WHERE email_id = 'em_3';
SELECT pg_temp.check((SELECT COUNT(*) FROM public.crm_mailbox_claim_events('b4870000-0000-4000-8000-000000000001', 10, 60)) = 0,
                     'an exhausted expired event is not claimed');
SELECT pg_temp.check((SELECT status = 'failed' AND payload IS NULL FROM public.crm_mailbox_events WHERE email_id = 'em_3'),
                     'an exhausted expired event is failed');

-- 3. mail_sent fill: tracking id first, else provider id; a set value is kept; no row = NULL.
INSERT INTO public.tasks (id, organization_id, title, deal_id, contact_id) VALUES
  ('e4870000-0000-4000-8000-000000000001', 'org_in_a', 'Deal email 1', 'd4870000-0000-4000-8000-000000000001',
   'a4870000-0000-4000-8000-000000000001'),
  ('e4870000-0000-4000-8000-000000000002', 'org_in_a', 'Deal email 2', 'd4870000-0000-4000-8000-000000000001',
   'a4870000-0000-4000-8000-000000000001');
INSERT INTO public.crm_mailbox_messages (id, organization_id, mailbox_id, deal_id, contact_id, task_id, direction, kind,
                                         send_status, tracking_id, provider_id) VALUES
  ('f4870000-0000-4000-8000-000000000001', 'org_in_a', 'b4870000-0000-4000-8000-000000000001',
   'd4870000-0000-4000-8000-000000000001', 'a4870000-0000-4000-8000-000000000001',
   'e4870000-0000-4000-8000-000000000001', 'out', 'deal_email', 'sent', 'trk_1', 'prov_1'),
  ('f4870000-0000-4000-8000-000000000002', 'org_in_a', 'b4870000-0000-4000-8000-000000000001',
   'd4870000-0000-4000-8000-000000000001', 'a4870000-0000-4000-8000-000000000001',
   'e4870000-0000-4000-8000-000000000002', 'out', 'deal_email', 'sent', NULL, 'prov_2');
SELECT pg_temp.check(public.crm_mailbox_fill_sent('b4870000-0000-4000-8000-000000000001', 'trk_1', 'prov_2', 'uem_1', '<m1@x>')
                     = 'f4870000-0000-4000-8000-000000000001', 'the tracking id wins over the provider id');
SELECT pg_temp.check(public.crm_mailbox_fill_sent('b4870000-0000-4000-8000-000000000001', 'trk_none', 'prov_2', 'uem_2', '<m2@x>')
                     = 'f4870000-0000-4000-8000-000000000002', 'the provider id when the tracking id matches nothing');
SELECT pg_temp.check(public.crm_mailbox_fill_sent('b4870000-0000-4000-8000-000000000001', 'trk_1', NULL, 'uem_other', '<other@x>')
                     = 'f4870000-0000-4000-8000-000000000001', 'a second fill finds the row');
SELECT pg_temp.check((SELECT unipile_email_id = 'uem_1' AND internet_message_id = '<m1@x>' FROM public.crm_mailbox_messages
                      WHERE id = 'f4870000-0000-4000-8000-000000000001'), 'a filled value is kept');
SELECT pg_temp.check(public.crm_mailbox_fill_sent('b4870000-0000-4000-8000-000000000001', 'trk_x', 'prov_x', 'uem_x', NULL) IS NULL,
                     'no row = NULL');
SELECT pg_temp.check(public.crm_mailbox_fill_sent('b4870000-0000-4000-8000-000000000002', 'trk_1', 'prov_1', 'uem_y', NULL) IS NULL,
                     'another mailbox''s row is never filled');

-- 4. Deal-person lookup: the person's own deal of the owner; a company person; not another owner's deal; not the
--    mailbox's own address; case of the address.
SELECT pg_temp.check((SELECT deal_id = 'd4870000-0000-4000-8000-000000000001' AND contact_id = 'a4870000-0000-4000-8000-000000000001'
                             AND via = 'person'
                      FROM public.crm_mailbox_find_deal_person('b4870000-0000-4000-8000-000000000001', 'Pat@Example.com')),
                     'a deal person of the owner, address in another case');
SELECT pg_temp.check((SELECT via = 'company' FROM public.crm_mailbox_find_deal_person('b4870000-0000-4000-8000-000000000001',
                                                                                     'sam@example.com')),
                     'a person of the deal''s company');
SELECT pg_temp.check(NOT EXISTS (SELECT 1 FROM public.crm_mailbox_find_deal_person('b4870000-0000-4000-8000-000000000001',
                                                                                 'kim@example.com')),
                     'a deal owned by someone else is not matched');
SELECT pg_temp.check(NOT EXISTS (SELECT 1 FROM public.crm_mailbox_find_deal_person('b4870000-0000-4000-8000-000000000001',
                                                                                 'stranger@example.com')),
                     'an unknown address matches nothing');
SELECT pg_temp.check(NOT EXISTS (SELECT 1 FROM public.crm_mailbox_find_deal_person('b4870000-0000-4000-8000-000000000001',
                                                                                 'OWNER@example.com')),
                     'the mailbox''s own address matches nothing');
SELECT pg_temp.check(NOT EXISTS (SELECT 1 FROM public.crm_mailbox_find_deal_person('b4870000-0000-4000-8000-000000000002',
                                                                                 'pat@example.com')),
                     'another workspace''s person has no deal of that owner');

-- 5. The owner's own email: one row, one owner_email activity, last_activity_at moved; repeat writes nothing.
SELECT pg_temp.refused($q$SELECT public.crm_mailbox_log_own_email('b4870000-0000-4000-8000-000000000001',
  'd4870000-0000-4000-8000-000000000001', 'a4870000-0000-4000-8000-000000000001', ' ', NULL, NULL, NULL, NULL, NULL, NULL)$q$,
  '22023');
CREATE TEMP TABLE own AS
SELECT public.crm_mailbox_log_own_email('b4870000-0000-4000-8000-000000000001', 'd4870000-0000-4000-8000-000000000001',
  'a4870000-0000-4000-8000-000000000001', 'uem_own_1', 'prov_own_1', '<own1@x>', '<m1@x>', 'pat@example.com',
  'Next steps', REPEAT('a', 700), NOW() - INTERVAL '1 minute') AS id;
SELECT pg_temp.check((SELECT id FROM own) IS NOT NULL, 'own email logged');
SELECT pg_temp.check((SELECT kind = 'own_email' AND direction = 'out' AND send_status IS NULL AND from_address = 'owner@example.com'
                             AND subject = 'Next steps'
                      FROM public.crm_mailbox_messages WHERE id = (SELECT id FROM own)), 'own_email row');
SELECT pg_temp.check((SELECT COUNT(*) = 1 AND BOOL_AND(actor = 'user' AND actor_user_id = 'user_in_a' AND title = 'Next steps'
                             AND LENGTH(metadata->>'preview') = 500 AND bumps_last_activity)
                      FROM public.deal_activities WHERE activity_type = 'owner_email'), 'one owner_email activity');
SELECT pg_temp.check((SELECT last_activity_at > NOW() - INTERVAL '1 day' FROM public.deals
                      WHERE id = 'd4870000-0000-4000-8000-000000000001'), 'the follow-up clock moved (last_activity_at)');
SELECT pg_temp.check(public.crm_mailbox_log_own_email('b4870000-0000-4000-8000-000000000001',
  'd4870000-0000-4000-8000-000000000001', 'a4870000-0000-4000-8000-000000000001', 'uem_own_1', NULL, NULL, NULL, NULL,
  'Again', NULL) = (SELECT id FROM own), 'a repeat returns the first row');
SELECT pg_temp.check((SELECT COUNT(*) FROM public.deal_activities WHERE activity_type = 'owner_email') = 1,
                     'a repeat writes no second activity');
SELECT pg_temp.check(public.crm_mailbox_log_own_email('b4870000-0000-4000-8000-000000000001',
  'd4870000-0000-4000-8000-000000000002', 'a4870000-0000-4000-8000-000000000003', 'uem_own_2', NULL, NULL, NULL, NULL,
  'Not mine', NULL) IS NULL, 'another owner''s deal is refused');
SELECT pg_temp.check(public.crm_mailbox_log_own_email('b4870000-0000-4000-8000-000000000002',
  'd4870000-0000-4000-8000-000000000001', 'a4870000-0000-4000-8000-000000000001', 'uem_own_3', NULL, NULL, NULL, NULL,
  'Other workspace', NULL) IS NULL, 'another workspace''s mailbox is refused');
SELECT pg_temp.check(NOT EXISTS (SELECT 1 FROM public.crm_mailbox_messages WHERE unipile_email_id IN ('uem_own_2', 'uem_own_3')),
                     'a refusal writes nothing');

-- 6. A matched reply: one reply row; a repeat returns it; a deal of another workspace is refused.
CREATE TEMP TABLE reply AS
SELECT public.crm_mailbox_record_reply('b4870000-0000-4000-8000-000000000001', 'd4870000-0000-4000-8000-000000000001',
  'a4870000-0000-4000-8000-000000000001', 'uem_in_1', 'prov_in_1', '<in1@x>', '<m1@x>', 'pat@example.com', 'Re: hello',
  NOW()) AS id;
SELECT pg_temp.check((SELECT kind = 'reply' AND direction = 'in' AND in_reply_to_message_id = '<m1@x>'
                             AND to_address = 'owner@example.com' AND from_address = 'pat@example.com'
                      FROM public.crm_mailbox_messages WHERE id = (SELECT id FROM reply)), 'reply row');
SELECT pg_temp.check(public.crm_mailbox_record_reply('b4870000-0000-4000-8000-000000000001', 'd4870000-0000-4000-8000-000000000001',
  'a4870000-0000-4000-8000-000000000001', 'uem_in_1', NULL, NULL, NULL, NULL, NULL, NULL) = (SELECT id FROM reply),
  'a repeated reply returns the first row');
SELECT pg_temp.check(public.crm_mailbox_record_reply('b4870000-0000-4000-8000-000000000002', 'd4870000-0000-4000-8000-000000000001',
  'a4870000-0000-4000-8000-000000000001', 'uem_in_2', NULL, NULL, NULL, NULL, NULL, NULL) IS NULL,
  'a deal of another workspace is refused');
SELECT pg_temp.check((SELECT COUNT(*) FROM public.deal_activities WHERE activity_type IN ('crm_email_in', 'email_in')) = 0,
                     'the reply row writes no activity (the reply path does)');

-- 7. The job sweep: one webhook_process job per mailbox with due events; a second sweep adds none.
DELETE FROM public.crm_mailbox_events;
SELECT public.crm_mailbox_store_event('acc_in_1', 'em_10', 'mail_received', '{}'::JSONB);
SELECT public.crm_mailbox_store_event('acc_in_1', 'em_11', 'mail_sent', '{}'::JSONB);
SELECT public.crm_mailbox_store_event('acc_in_2', 'em_12', 'mail_sent', '{}'::JSONB);
SELECT pg_temp.check(public.crm_mailbox_queue_event_jobs() = 2, 'two mailboxes queued');
SELECT pg_temp.check(public.crm_mailbox_queue_event_jobs() = 2, 'the second sweep returns the open jobs');
SELECT pg_temp.check((SELECT COUNT(*) FROM public.crm_jobs WHERE kind = 'webhook_process') = 2, 'one job per mailbox');
SELECT pg_temp.check((SELECT payload->>'source' = 'crm_mailbox' AND payload->>'mailbox_id' = 'b4870000-0000-4000-8000-000000000001'
                             AND payload->>'workspace_id' = 'org_in_a' AND organization_id = 'org_in_a'
                      FROM public.crm_jobs WHERE dedupe_key = 'webhook_process:mailbox:b4870000-0000-4000-8000-000000000001'),
                     'job payload');
UPDATE public.crm_jobs SET status = 'done';
UPDATE public.crm_mailbox_events SET not_before = NOW() + INTERVAL '5 minutes';
SELECT pg_temp.check(public.crm_mailbox_queue_event_jobs() = 0, 'events waiting for later queue nothing');

-- 8. Grants: service role only.
SELECT pg_temp.check(NOT HAS_FUNCTION_PRIVILEGE('anon', 'public.crm_mailbox_claim_events(UUID, INTEGER, INTEGER)', 'EXECUTE'),
                     'anon cannot claim');
SELECT pg_temp.check(HAS_FUNCTION_PRIVILEGE('service_role', 'public.crm_mailbox_queue_event_jobs()', 'EXECUTE'),
                     'service role can sweep');

ROLLBACK;
