\set ON_ERROR_STOP on

-- 560 (PLAN_CRM_TWO_WAY_SIGNALS_AND_SYNC_2026_12_16.md, lane D, build 5): outreach logged on the CRM person. The touches of
-- D62 (an email or a LinkedIn invitation or message Sellton sent, a reply by email or on LinkedIn), only for a linked
-- person (D65, D72), only after the switch's from (D70), never twice, at most 500 waiting per connection; what a note says
-- (D64, no body); the count before the backfill choice of switch 4. No vendor is assumed: two made-up providers. Run with
-- tests/run-crm-touch-notes-contract.sh. Everything rolls back.
BEGIN;
SET LOCAL TIME ZONE 'UTC';
-- the columns and tables the touches read, where these fixtures lack them (stage has them all)
ALTER TABLE tasks ADD COLUMN IF NOT EXISTS send_status text DEFAULT 'not_sent';
ALTER TABLE tasks ADD COLUMN IF NOT EXISTS sent_at timestamptz;
ALTER TABLE tasks ADD COLUMN IF NOT EXISTS completed_at timestamptz;
ALTER TABLE tasks ADD COLUMN IF NOT EXISTS completed_by_user_id text;
ALTER TABLE tasks ADD COLUMN IF NOT EXISTS subject text;
CREATE TABLE IF NOT EXISTS linkedin_threads (
  id uuid PRIMARY KEY DEFAULT gen_random_uuid(), organization_id text NOT NULL, owner_user_id text NOT NULL,
  contact_id uuid, unipile_chat_id text NOT NULL UNIQUE);
CREATE TABLE IF NOT EXISTS linkedin_messages (
  id uuid PRIMARY KEY DEFAULT gen_random_uuid(), organization_id text NOT NULL, user_id text NOT NULL,
  unipile_chat_id text, direction text NOT NULL, occurred_at timestamptz NOT NULL DEFAULT now());

INSERT INTO organization (id, name) VALUES ('tn-a', 'A'), ('tn-b', 'B');
INSERT INTO "user" (id, email) VALUES ('tn-u1', 'ada@example.com'), ('tn-u2', 'ben@example.com');
INSERT INTO user_organizations (user_id, organization_id, role) VALUES ('tn-u1', 'tn-a', 'org:admin'), ('tn-u2', 'tn-b', 'org:admin');
INSERT INTO crm_providers (provider, display_name, is_crm) VALUES ('acme_crm', 'Acme CRM', true), ('other_crm', 'Other CRM', true)
ON CONFLICT (provider) DO NOTHING;

CREATE FUNCTION pg_temp.person(p_name text, p_org text DEFAULT 'tn-a') RETURNS uuid LANGUAGE sql AS $$
  INSERT INTO contacts (organization_id, name, email) VALUES (p_org, p_name, lower(p_name) || '@example.com') RETURNING id $$;
CREATE FUNCTION pg_temp.link(p_object text, p_id uuid, p_connection uuid, p_org text DEFAULT 'tn-a') RETURNS void LANGUAGE sql AS $$
  INSERT INTO crm_external_ids (organization_id, connection_id, object, sellton_id, remote_id)
  VALUES (p_org, p_connection, p_object, p_id, p_object || ':' || p_id::text) $$;
CREATE FUNCTION pg_temp.email(p_contact uuid, p_at timestamptz, p_status text DEFAULT 'sent_success', p_deal uuid DEFAULT NULL,
                              p_org text DEFAULT 'tn-a') RETURNS uuid LANGUAGE sql AS $$
  INSERT INTO tasks (organization_id, contact_id, deal_id, status, send_status, sent_at, subject, assigned_to_user_id, metadata)
  VALUES (p_org, p_contact, p_deal, 'completed', p_status, p_at, 'A short question', 'tn-u1',
          '{"email_number": 2, "recipientEmail": "x@example.com"}') RETURNING id $$;
CREATE FUNCTION pg_temp.li(p_contact uuid, p_at timestamptz, p_kind text, p_dispatched boolean DEFAULT true) RETURNS uuid
LANGUAGE sql AS $$
  INSERT INTO tasks (organization_id, contact_id, status, completed_at, assigned_to_user_id, metadata)
  VALUES ('tn-a', p_contact, 'completed', p_at, 'tn-u1',
          jsonb_build_object('channel', 'linkedin', 'linkedin_action_type', p_kind)
          || CASE WHEN p_dispatched THEN jsonb_build_object('last_dispatch', jsonb_build_object('dispatched_at', p_at, 'approved_by_user_id', 'tn-u1'))
                  ELSE '{}'::jsonb END) RETURNING id $$;
CREATE FUNCTION pg_temp.keys(p_connection uuid) RETURNS text LANGUAGE sql AS $$
  SELECT COALESCE(string_agg(split_part(n.source_key, ':', 1) || ':' || split_part(n.source_key, ':', 2), ',' ORDER BY n.source_key), '')
    FROM crm_system_notes n WHERE n.connection_id = p_connection AND n.kind = 'touch' $$;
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
  c crm_connections; cb crm_connections; ann uuid; bob uuid; cy uuid; dee uuid; eve uuid; gone uuid; other uuid;
  sent uuid; early uuid; deal uuid; inv uuid; msg uuid; s jsonb; n int; nid uuid;
BEGIN
  c := crm_connect('tn-a', 'acme_crm', '1', 'api_token', '{}', 'tn-u1');
  cb := crm_connect('tn-b', 'other_crm', '2', 'api_token', '{}', 'tn-u2');
  ann := pg_temp.person('Ann'); bob := pg_temp.person('Bob'); cy := pg_temp.person('Cy'); dee := pg_temp.person('Dee');
  eve := pg_temp.person('Eve'); gone := pg_temp.person('Gone'); other := pg_temp.person('Other', 'tn-b');
  PERFORM pg_temp.link('person', ann, c.id); PERFORM pg_temp.link('person', cy, c.id); PERFORM pg_temp.link('person', dee, c.id);
  PERFORM pg_temp.link('person', eve, c.id); PERFORM pg_temp.link('person', gone, c.id);
  PERFORM pg_temp.link('person', other, cb.id, 'tn-b');
  UPDATE crm_external_ids SET tombstoned_at = now() WHERE sellton_id = gone;   -- merged or deleted in the CRM (D72)
  deal := gen_random_uuid();   -- tasks.deal_id only names it here

  sent := pg_temp.email(ann, now() - interval '2 days', 'sent_success', deal);
  early := pg_temp.email(ann, now() - interval '20 days');
  PERFORM pg_temp.email(bob, now() - interval '2 days');                     -- not linked (D65)
  PERFORM pg_temp.email(gone, now() - interval '2 days');                    -- tombstoned (D72)
  PERFORM pg_temp.email(ann, now() - interval '1 day', 'sending');           -- not sent yet
  PERFORM pg_temp.email(ann, now() - interval '1 day', 'sent_failed');
  PERFORM pg_temp.email(other, now() - interval '1 day', 'sent_success', NULL, 'tn-b');
  inv := pg_temp.li(cy, now() - interval '3 days', 'invitation');
  msg := pg_temp.li(cy, now() - interval '1 day', 'message');
  PERFORM pg_temp.li(cy, now() - interval '1 day', 'message', false);       -- completed without a send mark
  UPDATE contacts SET last_incoming_email_at = now() - interval '5 hours' WHERE id = dee;
  INSERT INTO linkedin_threads (organization_id, owner_user_id, contact_id, unipile_chat_id) VALUES ('tn-a', 'tn-u1', eve, 'chat-eve');
  INSERT INTO linkedin_messages (organization_id, user_id, unipile_chat_id, direction, occurred_at) VALUES
    ('tn-a', 'tn-u1', 'chat-eve', 'inbound', date_trunc('day', now()) - interval '1 day' + interval '9 hours'),
    ('tn-a', 'tn-u1', 'chat-eve', 'inbound', date_trunc('day', now()) - interval '1 day' + interval '10 hours'),
    ('tn-a', 'tn-u1', 'chat-eve', 'outbound', date_trunc('day', now()) - interval '1 day' + interval '11 hours');

  -- 1. off by default (D70): nothing is queued
  PERFORM pg_temp.expect('off', crm_touch_notes_queue('tn-a')::text, '0');
  PERFORM pg_temp.expect('off keys', pg_temp.keys(c.id), '');

  -- 2. the start of switch 4: in the past (the backfill choice), never in the future; other switches still take none
  PERFORM pg_temp.refused('future start', format('SELECT crm_set_connection_switch(%L, %L, %L, true, %L, now() + interval ''1 day'')', 'tn-a', c.id, 'push_touches', 'tn-u1'), 'from_not_allowed');
  PERFORM pg_temp.refused('no backfill for tasks', format('SELECT crm_set_connection_switch(%L, %L, %L, true, %L, now() - interval ''1 day'')', 'tn-a', c.id, 'push_tasks', 'tn-u1'), 'from_not_allowed');
  PERFORM pg_temp.refused('signals still 30 days', format('SELECT crm_set_connection_switch(%L, %L, %L, true, %L, now() - interval ''31 days'')', 'tn-a', c.id, 'push_signals', 'tn-u1'), 'from_not_allowed');

  -- 3. the count before the choice: 10 days = Ann's mail, Cy's invitation and message, Dee's and Eve's replies; all adds the early mail
  PERFORM pg_temp.expect('estimate 10', crm_touch_notes_estimate('tn-a', c.id, 10)::text, '{"people": 4, "touches": 5}');
  PERFORM pg_temp.expect('estimate all', crm_touch_notes_estimate('tn-a', c.id, NULL)::text, '{"people": 4, "touches": 6}');

  -- 4. on from 10 days back: one note each, the reply burst is one line, nothing before the start, nothing unlinked
  PERFORM crm_set_connection_switch('tn-a', c.id, 'push_touches', true, 'tn-u1', now() - interval '10 days');
  PERFORM pg_temp.expect('queued', crm_touch_notes_queue('tn-a')::text, '5');
  PERFORM pg_temp.expect('keys', pg_temp.keys(c.id), 'reply:email,reply:linkedin,tasks:' || least(inv, msg, sent)::text || ','
    || 'tasks:' || (SELECT x FROM unnest(ARRAY[inv, msg, sent]) x ORDER BY x OFFSET 1 LIMIT 1)::text || ','
    || 'tasks:' || greatest(inv, msg, sent)::text);
  PERFORM pg_temp.expect('person rows only', (SELECT string_agg(DISTINCT object, ',') FROM crm_system_notes WHERE connection_id = c.id), 'person');
  PERFORM pg_temp.expect('outbox', (SELECT count(*) FROM crm_sync_outbox WHERE connection_id = c.id AND object = 'note'
                                     AND operation = 'create' AND fields = ARRAY['touch'])::text, '5');
  PERFORM pg_temp.expect('other workspace untouched', (SELECT count(*) FROM crm_system_notes WHERE connection_id = cb.id)::text, '0');

  -- 5. twice = nothing more (D20 pattern); a new send after the run is queued at the next
  PERFORM pg_temp.expect('again', crm_touch_notes_queue('tn-a')::text, '0');
  PERFORM pg_temp.email(cy, now() - interval '1 minute');
  PERFORM pg_temp.expect('a new send', crm_touch_notes_queue('tn-a')::text, '1');

  -- 6. what the note says (D64): no body, no reply text; the deal the send names (D65)
  SELECT id INTO nid FROM crm_system_notes WHERE connection_id = c.id AND source_key = 'tasks:' || sent::text;
  s := crm_touch_note_source('tn-a', nid);
  PERFORM pg_temp.expect('email action', s ->> 'action', 'email_sent');
  PERFORM pg_temp.expect('email subject', s ->> 'subject', 'A short question');
  PERFORM pg_temp.expect('email step', s ->> 'step', '2');
  PERFORM pg_temp.expect('email sender', s ->> 'sender', 'ada');
  PERFORM pg_temp.expect('email deal', s ->> 'deal_id', deal::text);
  PERFORM pg_temp.expect('email keys', (SELECT string_agg(k, ',' ORDER BY k) FROM jsonb_object_keys(s) k), 'action,deal_id,occurred_at,sender,step,subject');
  SELECT id INTO nid FROM crm_system_notes WHERE connection_id = c.id AND source_key = 'tasks:' || inv::text;
  s := crm_touch_note_source('tn-a', nid);
  PERFORM pg_temp.expect('invitation', concat_ws('|', s ->> 'action', s ->> 'subject', s ->> 'step', s ->> 'sender'), 'linkedin_invitation|ada');
  SELECT id INTO nid FROM crm_system_notes WHERE connection_id = c.id AND source_key = 'tasks:' || msg::text;
  PERFORM pg_temp.expect('message', crm_touch_note_source('tn-a', nid) ->> 'action', 'linkedin_message');
  SELECT id INTO nid FROM crm_system_notes WHERE connection_id = c.id AND source_key LIKE 'reply:email:%';
  s := crm_touch_note_source('tn-a', nid);
  PERFORM pg_temp.expect('email reply', concat_ws('|', s ->> 'action', s ->> 'occurred_at'), 'email_reply|' || to_char(now() - interval '5 hours', 'YYYY-MM-DD'));
  SELECT id INTO nid FROM crm_system_notes WHERE connection_id = c.id AND source_key LIKE 'reply:linkedin:%';
  PERFORM pg_temp.expect('linkedin reply', crm_touch_note_source('tn-a', nid) ->> 'action', 'linkedin_reply');
  PERFORM pg_temp.expect('another workspace reads nothing', crm_touch_note_source('tn-b', nid)::text, NULL);
  DELETE FROM tasks WHERE id = sent;
  SELECT id INTO nid FROM crm_system_notes WHERE connection_id = c.id AND source_key = 'tasks:' || sent::text;
  PERFORM pg_temp.expect('source gone', crm_touch_note_source('tn-a', nid)::text, NULL);

  -- 7. at most 500 touch rows wait per connection: the rest waits for the next sweep
  INSERT INTO crm_sync_outbox (organization_id, connection_id, object, sellton_id, operation, fields)
  SELECT 'tn-a', c.id, 'note', gen_random_uuid(), 'create', ARRAY['touch'] FROM generate_series(1, 493);
  PERFORM pg_temp.email(cy, now() - interval '30 seconds'); PERFORM pg_temp.email(dee, now() - interval '20 seconds');
  PERFORM pg_temp.expect('room for one', crm_touch_notes_queue('tn-a')::text, '1');
  PERFORM pg_temp.expect('full', crm_touch_notes_queue('tn-a')::text, '0');
  DELETE FROM crm_sync_outbox WHERE connection_id = c.id AND fields = ARRAY['touch'] AND status = 'waiting'
     AND sellton_id NOT IN (SELECT id FROM crm_system_notes);
  PERFORM pg_temp.expect('room again', crm_touch_notes_queue('tn-a')::text, '1');

  -- 8. off stops (D95): nothing new is queued, what was queued stays
  PERFORM crm_set_connection_switch('tn-a', c.id, 'push_touches', false, 'tn-u1');
  PERFORM pg_temp.email(eve, now() - interval '5 seconds');
  PERFORM pg_temp.expect('off again', crm_touch_notes_queue('tn-a')::text, '0');
  SELECT count(*) INTO n FROM crm_system_notes WHERE connection_id = c.id;
  PERFORM pg_temp.expect('kept', n::text, '8');

  -- 9. a disconnected connection takes nothing
  PERFORM crm_set_connection_switch('tn-a', c.id, 'push_touches', true, 'tn-u1');
  UPDATE crm_connections SET status = 'disconnected' WHERE id = c.id;
  PERFORM pg_temp.expect('disconnected', crm_touch_notes_queue('tn-a')::text, '0');
END $$;

ROLLBACK;
\echo 'crm-touch-notes-contract: ok'
