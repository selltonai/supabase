\set ON_ERROR_STOP on

-- 540 and 541 (CRM mail, contract DB-1 to DB-5): email texts, sent files, the storage count, the handover copy and the
-- reply claims. One case per rule of the contract's test list. A disposable database only; everything rolls back.
BEGIN;
SET LOCAL TIME ZONE 'UTC';

CREATE FUNCTION pg_temp.is(p_ok BOOLEAN, p_what TEXT) RETURNS VOID LANGUAGE plpgsql AS $$
BEGIN
  IF p_ok IS NOT TRUE THEN RAISE EXCEPTION 'failed: %', p_what; END IF;
END;
$$;

-- A refusal: runs p_sql, expects SQLSTATE p_state and DETAIL p_detail (NULL: any DETAIL), returns the HINT (or '').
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
    IF v_state <> p_state OR (p_detail IS NOT NULL AND COALESCE(v_detail, '') <> p_detail) THEN
      RAISE EXCEPTION 'expected % % for [%], got % %', p_state, p_detail, LEFT(p_sql, 120), v_state, v_detail;
    END IF;
    RETURN COALESCE(v_hint, '');
  END;
  RAISE EXCEPTION 'expected % % for [%], got no error', p_state, p_detail, LEFT(p_sql, 120);
END;
$$;

INSERT INTO public.organization (id, name) VALUES ('org_mail_a', 'Mail A'), ('org_mail_b', 'Mail B');
INSERT INTO public."user" (id) VALUES ('user_mail_a'), ('user_mail_a2'), ('user_mail_b');
INSERT INTO public.user_organizations (user_id, organization_id, role) VALUES
  ('user_mail_a', 'org_mail_a', 'org:admin'), ('user_mail_a2', 'org_mail_a', 'org:member'), ('user_mail_b', 'org_mail_b', 'org:admin');
INSERT INTO public.companies (id, organization_id, name) VALUES
  ('c5400000-0000-4000-8000-000000000001', 'org_mail_a', 'Mail One'),
  ('c5400000-0000-4000-8000-000000000002', 'org_mail_a', 'Mail Two'),
  ('c5400000-0000-4000-8000-000000000009', 'org_mail_b', 'Mail B Co');
INSERT INTO public.contacts (id, organization_id, name) VALUES
  ('a5400000-0000-4000-8000-000000000001', 'org_mail_a', 'Peter'),
  ('a5400000-0000-4000-8000-000000000002', 'org_mail_a', 'Paula'),
  ('a5400000-0000-4000-8000-000000000009', 'org_mail_b', 'Other');
INSERT INTO public.deals (id, organization_id, company_id, name, stage) VALUES
  ('d5400000-0000-4000-8000-000000000001', 'org_mail_a', 'c5400000-0000-4000-8000-000000000001', 'Deal A', 'NEGOTIATION'),
  ('d5400000-0000-4000-8000-000000000002', 'org_mail_a', 'c5400000-0000-4000-8000-000000000002', 'Deal Won', 'LEAD'),
  ('d5400000-0000-4000-8000-000000000009', 'org_mail_b', 'c5400000-0000-4000-8000-000000000009', 'Deal B', 'LEAD');
UPDATE public.deals SET stage = 'WON' WHERE id = 'd5400000-0000-4000-8000-000000000002';
INSERT INTO public.crm_mailboxes (id, organization_id, user_id, provider, unipile_account_id, address) VALUES
  ('b5400000-0000-4000-8000-000000000001', 'org_mail_a', 'user_mail_a', 'GOOGLE', 'acc_mail_1', 'holder@example.com'),
  ('b5400000-0000-4000-8000-000000000002', 'org_mail_a', 'user_mail_a2', 'OUTLOOK', 'acc_mail_2', 'second@example.com'),
  ('b5400000-0000-4000-8000-000000000009', 'org_mail_b', 'user_mail_b', 'GOOGLE', 'acc_mail_9', 'b@example.com');
INSERT INTO public.crm_mailbox_messages (id, organization_id, mailbox_id, deal_id, contact_id, direction, kind,
                                         internet_message_id, occurred_at) VALUES
  ('f5400000-0000-4000-8000-000000000001', 'org_mail_a', 'b5400000-0000-4000-8000-000000000001',
   'd5400000-0000-4000-8000-000000000001', 'a5400000-0000-4000-8000-000000000001', 'in', 'reply', '<r1@x>',
   TIMESTAMPTZ '2026-12-01 10:00Z'),
  ('f5400000-0000-4000-8000-000000000002', 'org_mail_a', 'b5400000-0000-4000-8000-000000000001',
   'd5400000-0000-4000-8000-000000000001', 'a5400000-0000-4000-8000-000000000001', 'out', 'own_email', '<o1@x>',
   TIMESTAMPTZ '2026-12-02 09:00Z');
INSERT INTO public.tasks (id, organization_id, title, deal_id, contact_id) VALUES
  ('e5400000-0000-4000-8000-000000000001', 'org_mail_a', 'Play reply task', 'd5400000-0000-4000-8000-000000000001',
   'a5400000-0000-4000-8000-000000000001'),
  ('e5400000-0000-4000-8000-000000000002', 'org_mail_a', 'CRM reply task', 'd5400000-0000-4000-8000-000000000001',
   'a5400000-0000-4000-8000-000000000001');

-- 1. Email texts: stored, the store idempotent (by mailbox email and by Message-ID), cut to 20,000, refusals. --------------
DO $$
DECLARE
  a TEXT := 'org_mail_a'; d UUID := 'd5400000-0000-4000-8000-000000000001';
  peter UUID := 'a5400000-0000-4000-8000-000000000001'; paula UUID := 'a5400000-0000-4000-8000-000000000002';
  v1 UUID; v2 UUID; v3 UUID; v4 UUID;
BEGIN
  v1 := public.crm_store_deal_email_text(a, d, peter, 'f5400000-0000-4000-8000-000000000001', 'in', 'reply', '<r1@x>',
                                         'Re: pricing', 'Yes, send the proposal.', TIMESTAMPTZ '2026-12-01 10:00Z');
  v2 := public.crm_store_deal_email_text(a, d, peter, 'f5400000-0000-4000-8000-000000000001', 'in', 'reply', '<r1@x>',
                                         'Re: pricing', 'Changed text', TIMESTAMPTZ '2026-12-01 10:00Z');
  PERFORM pg_temp.is(v1 IS NOT NULL AND v1 = v2, '1 a second store of the same mailbox email returns the first row');
  v3 := public.crm_store_deal_email_text(a, d, peter, NULL, 'out', 'sellton_send', '<s1@x>', 'Proposal', 'Here it is.',
                                         TIMESTAMPTZ '2026-12-01 11:00Z');
  v4 := public.crm_store_deal_email_text(a, d, peter, NULL, 'out', 'sellton_send', '<s1@x>', 'Proposal', 'Again.',
                                         TIMESTAMPTZ '2026-12-01 11:00Z');
  PERFORM pg_temp.is(v3 = v4, '1 a second store by (deal, person, Message-ID) returns the first row');
  PERFORM pg_temp.is((SELECT COUNT(*) FROM public.deal_email_texts WHERE deal_id = d) = 2, '1 two rows');
  PERFORM pg_temp.is((SELECT body_text FROM public.deal_email_texts WHERE id = v1) = 'Yes, send the proposal.', '1 first text kept');
  -- the same Message-ID for another person is another row (one email to two people)
  PERFORM public.crm_store_deal_email_text(a, d, paula, NULL, 'out', 'sellton_send', '<s1@x>', 'Proposal', 'Here it is.',
                                           TIMESTAMPTZ '2026-12-01 11:00Z');
  PERFORM public.crm_store_deal_email_text(a, d, paula, NULL, 'out', 'own_email', NULL, NULL, REPEAT('x', 25000),
                                           TIMESTAMPTZ '2026-12-03 08:00Z');
  PERFORM pg_temp.is((SELECT LENGTH(body_text) FROM public.deal_email_texts WHERE contact_id = paula AND source = 'own_email') = 20000,
                     '1 cut to 20000');
  PERFORM pg_temp.refused($q$SELECT public.crm_store_deal_email_text('org_mail_a', 'd5400000-0000-4000-8000-000000000001', NULL, NULL, 'in', 'sellton_send', NULL, NULL, 'x', NOW())$q$, '22023', 'bad_source');
  PERFORM pg_temp.refused($q$SELECT public.crm_store_deal_email_text('org_mail_a', 'd5400000-0000-4000-8000-000000000001', NULL, NULL, 'out', 'reply', NULL, NULL, 'x', NOW())$q$, '22023', 'bad_source');
  PERFORM pg_temp.refused($q$SELECT public.crm_store_deal_email_text('org_mail_a', 'd5400000-0000-4000-8000-000000000001', NULL, NULL, 'in', 'reply', NULL, NULL, '   ', NOW())$q$, '22023', 'empty_text');
  PERFORM pg_temp.refused($q$SELECT public.crm_store_deal_email_text('org_mail_a', 'd5400000-0000-4000-8000-000000000009', NULL, NULL, 'in', 'reply', NULL, NULL, 'x', NOW())$q$, 'P0002', 'deal_not_found');
  PERFORM pg_temp.refused($q$SELECT public.crm_store_deal_email_text('org_mail_a', 'd5400000-0000-4000-8000-000000000001', 'a5400000-0000-4000-8000-000000000009', NULL, 'in', 'reply', NULL, NULL, 'x', NOW())$q$, 'P0002', 'contact_not_found');
  PERFORM pg_temp.refused($q$SELECT public.crm_store_deal_email_text('org_mail_b', 'd5400000-0000-4000-8000-000000000009', NULL, 'f5400000-0000-4000-8000-000000000001', 'in', 'reply', NULL, NULL, 'x', NOW())$q$, 'P0002', 'mailbox_message_not_found');
END;
$$;

-- 2. texts_for returns one person's rows only, newest first, within the limit; the list returns the deal's rows. ---------
DO $$
DECLARE
  a TEXT := 'org_mail_a'; d UUID := 'd5400000-0000-4000-8000-000000000001';
  peter UUID := 'a5400000-0000-4000-8000-000000000001'; paula UUID := 'a5400000-0000-4000-8000-000000000002';
  v JSONB;
BEGIN
  PERFORM pg_temp.is((SELECT COUNT(*) FROM public.crm_deal_email_texts_for(a, d, peter)) = 2, '2 Peter has 2');
  PERFORM pg_temp.is((SELECT bool_and(t.body_text NOT LIKE 'xxx%') FROM public.crm_deal_email_texts_for(a, d, peter) t),
                     '2 none of Paula''s rows for Peter');
  PERFORM pg_temp.is((SELECT t.source FROM public.crm_deal_email_texts_for(a, d, peter) t LIMIT 1) = 'sellton_send',
                     '2 newest first');
  PERFORM pg_temp.is((SELECT COUNT(*) FROM public.crm_deal_email_texts_for(a, d, peter, 1)) = 1, '2 limit');
  PERFORM pg_temp.is((SELECT COUNT(*) FROM public.crm_deal_email_texts_for(a, d, NULL)) = 0, '2 no person, no rows');
  PERFORM pg_temp.is((SELECT COUNT(*) FROM public.crm_deal_email_texts_for('org_mail_b', d, peter)) = 0, '2 other workspace');
  v := public.crm_deal_email_texts_list(a, d);
  PERFORM pg_temp.is(JSONB_ARRAY_LENGTH(v) = 4 AND (v->0->>'contact_id')::UUID = paula, '2 list: 4 rows, newest first');
  PERFORM pg_temp.is(public.crm_deal_email_texts_list('org_mail_b', d) = '[]'::JSONB, '2 list of another workspace is empty');
END;
$$;

-- 3. Admin delete: a non-member is refused; the row goes and one email_text_deleted row is written. ------------------------
DO $$
DECLARE
  a TEXT := 'org_mail_a'; d UUID := 'd5400000-0000-4000-8000-000000000001'; v UUID;
BEGIN
  SELECT id INTO v FROM public.deal_email_texts WHERE deal_id = d AND source = 'reply';
  PERFORM pg_temp.refused(FORMAT($q$SELECT public.crm_delete_deal_email_text('org_mail_a', %L, 'user_mail_b')$q$, v), '42501', 'not_member');
  PERFORM pg_temp.refused(FORMAT($q$SELECT public.crm_delete_deal_email_text('org_mail_b', %L, 'user_mail_b')$q$, v), 'P0002', NULL);
  PERFORM pg_temp.is(public.crm_delete_deal_email_text(a, v, 'user_mail_a') = d, '3 delete returns the deal');
  PERFORM pg_temp.is(NOT EXISTS (SELECT 1 FROM public.deal_email_texts WHERE id = v), '3 row gone');
  PERFORM pg_temp.is((SELECT COUNT(*) FROM public.deal_activities WHERE deal_id = d AND activity_type = 'email_text_deleted'
                        AND actor_user_id = 'user_mail_a' AND (metadata->>'deal_email_text_id')::UUID = v) = 1,
                     '3 one activity');
END;
$$;

-- 4. Sent files: an email attachment is added with its job and timeline row; idempotent; the kind stays out of the
--    files UI functions; the direction check; a closed deal; the two caps apart (20 and 50). --------------------------------
DO $$
DECLARE
  a TEXT := 'org_mail_a'; d UUID := 'd5400000-0000-4000-8000-000000000001';
  peter UUID := 'a5400000-0000-4000-8000-000000000001';
  p TEXT := 'deal-files/org_mail_a/d5400000-0000-4000-8000-000000000001/';
  v1 UUID; v2 UUID; f public.deal_files; i INTEGER; h TEXT;
BEGIN
  v1 := public.crm_add_email_attachment(a, d, 'Proposal.pdf', 'application/pdf', 1000, p || 'mail/proposal.pdf', peter,
                                        'f5400000-0000-4000-8000-000000000002', NULL);
  SELECT * INTO f FROM public.deal_files WHERE id = v1;
  PERFORM pg_temp.is(f.kind = 'email_attachment' AND f.direction = 'out' AND f.text_status = 'waiting'
                     AND f.contact_id = peter AND f.source_mailbox_message_id = 'f5400000-0000-4000-8000-000000000002'
                     AND f.sent_on = DATE '2026-12-02', '4 row');
  PERFORM pg_temp.is((SELECT COUNT(*) FROM public.crm_jobs WHERE kind = 'deal_file_read' AND payload->>'file_id' = v1::TEXT) = 1,
                     '4 read job');
  PERFORM pg_temp.is((SELECT COUNT(*) FROM public.deal_activities WHERE deal_id = d AND activity_type = 'file_added'
                        AND metadata->>'kind' = 'email_attachment') = 1, '4 timeline row');
  v2 := public.crm_add_email_attachment(a, d, 'Proposal.pdf', 'application/pdf', 1000, p || 'mail/proposal.pdf', peter,
                                        'f5400000-0000-4000-8000-000000000002', NULL);
  PERFORM pg_temp.is(v1 = v2 AND (SELECT COUNT(*) FROM public.crm_jobs WHERE kind = 'deal_file_read' AND payload->>'file_id' = v1::TEXT) = 1,
                     '4 idempotent on the storage path, one job');
  PERFORM pg_temp.refused(FORMAT($q$SELECT public.crm_add_deal_file('org_mail_a', %L, 'x.pdf', 'application/pdf', 10, %L, 'email_attachment')$q$, d, p || 'x.pdf'), '22023', 'bad_kind');
  PERFORM pg_temp.refused(FORMAT($q$SELECT public.crm_update_deal_file('org_mail_a', %L, %L, 'email_attachment', NULL)$q$, d, v1), '22023', 'bad_kind');
  PERFORM pg_temp.refused(FORMAT($q$INSERT INTO public.deal_files (organization_id, deal_id, file_name, mime_type, size_bytes, storage_path, kind, direction) VALUES ('org_mail_a', %L, 'y.pdf', 'application/pdf', 10, %L, 'proposal', 'out')$q$, d, p || 'y.pdf'), '23514', NULL);
  PERFORM pg_temp.refused(FORMAT($q$INSERT INTO public.deal_files (organization_id, deal_id, file_name, mime_type, size_bytes, storage_path, kind) VALUES ('org_mail_a', %L, 'z.pdf', 'application/pdf', 10, %L, 'email_attachment')$q$, d, p || 'z.pdf'), '23514', NULL);
  PERFORM pg_temp.refused($q$SELECT public.crm_add_email_attachment('org_mail_a', 'd5400000-0000-4000-8000-000000000002', 'w.pdf', 'application/pdf', 10, 'deal-files/org_mail_a/d5400000-0000-4000-8000-000000000002/w.pdf', NULL, NULL)$q$, '23514', 'deal_closed');
  PERFORM pg_temp.refused(FORMAT($q$SELECT public.crm_add_email_attachment('org_mail_a', %L, 'big.pdf', 'application/pdf', 20971521, %L, NULL, NULL)$q$, d, p || 'big.pdf'), '23514', 'file_too_large');
  PERFORM pg_temp.refused(FORMAT($q$SELECT public.crm_add_email_attachment('org_mail_b', %L, 'o.pdf', 'application/pdf', 10, %L, NULL, NULL)$q$, d, p || 'o.pdf'), 'P0002', NULL);

  -- 20 files of the team's kinds next to 50 sent files
  FOR i IN 1..20 LOOP
    PERFORM public.crm_add_deal_file(a, d, 'n' || i || '.txt', 'text/plain', 10, p || 'n' || i || '.txt', 'notes');
  END LOOP;
  h := pg_temp.refused(FORMAT($q$SELECT public.crm_add_deal_file('org_mail_a', %L, 'n21.txt', 'text/plain', 10, %L, 'notes')$q$, d, p || 'n21.txt'), '23514', 'deal_files_limit');
  PERFORM pg_temp.is((h::JSONB->>'count')::INTEGER = 20, '4 the 20 cap counts the team''s files only');
  FOR i IN 2..50 LOOP
    PERFORM public.crm_add_email_attachment(a, d, 'm' || i || '.pdf', 'application/pdf', 10, p || 'mail/m' || i || '.pdf', NULL, NULL);
  END LOOP;
  PERFORM pg_temp.is((SELECT COUNT(*) FROM public.deal_files WHERE deal_id = d AND kind = 'email_attachment') = 50, '4 fifty sent files');
  h := pg_temp.refused(FORMAT($q$SELECT public.crm_add_email_attachment('org_mail_a', %L, 'm51.pdf', 'application/pdf', 10, %L, NULL, NULL)$q$, d, p || 'mail/m51.pdf'), '23514', 'email_attachment_limit');
  PERFORM pg_temp.is((h::JSONB->>'count')::INTEGER = 50 AND (h::JSONB->>'limit')::INTEGER = 50, '4 the 50 cap hint');
  PERFORM pg_temp.refused(FORMAT($q$SELECT public.crm_add_deal_file('org_mail_a', %L, 'n22.txt', 'text/plain', 10, %L, 'notes')$q$, d, p || 'n22.txt'), '23514', 'deal_files_limit');
  -- remove works for a sent file
  PERFORM pg_temp.is(public.crm_remove_deal_file(a, d, v1) = p || 'mail/proposal.pdf', '4 remove returns the path');
  PERFORM public.crm_add_email_attachment(a, d, 'Proposal.pdf', 'application/pdf', 1000, p || 'mail/proposal2.pdf', peter, NULL, 'user_mail_a');
END;
$$;

-- 5. The excerpt function keeps its signature and columns and includes sent files. -------------------------------------------
DO $$
DECLARE
  a TEXT := 'org_mail_a'; d UUID := 'd5400000-0000-4000-8000-000000000001'; v UUID; r RECORD;
BEGIN
  PERFORM pg_temp.is((SELECT pg_get_function_identity_arguments('public.crm_deal_file_excerpts'::regproc)) =
                     'p_organization_id text, p_deal_id uuid, p_query text, p_limit integer', '5 arguments');
  PERFORM pg_temp.is((SELECT pg_get_function_result('public.crm_deal_file_excerpts'::regproc)) =
                     'TABLE(deal_file_id uuid, file_name text, kind text, sent_on date, chunk_position integer, excerpt text, matched boolean)',
                     '5 columns');
  SELECT id INTO v FROM public.deal_files WHERE deal_id = d AND storage_path LIKE '%/mail/proposal2.pdf';
  PERFORM public.crm_finish_deal_file_read(a, v, ARRAY['Price: 24,000 EUR for the year.'], 1, NULL);
  SELECT * INTO r FROM public.crm_deal_file_excerpts(a, d, 'price EUR', 3) LIMIT 1;
  PERFORM pg_temp.is(r.deal_file_id = v AND r.kind = 'email_attachment' AND r.matched, '5 a sent file is in the excerpts');
  PERFORM pg_temp.is(NOT EXISTS (SELECT 1 FROM public.crm_deal_file_excerpts(a, 'd5400000-0000-4000-8000-000000000002', 'price', 3)),
                     '5 not in another deal');
END;
$$;

-- 6. Storage per workspace; the job kind email_attachment_fetch. -------------------------------------------------------------
DO $$
DECLARE
  v JSONB := public.crm_deal_file_storage('org_mail_a');
BEGIN
  PERFORM pg_temp.is((v->>'files')::INTEGER = 70 AND (v->>'email_attachment_files')::INTEGER = 50
                     AND (v->>'email_attachment_bytes')::BIGINT = 49 * 10 + 1000 AND (v->>'bytes')::BIGINT = 200 + 49 * 10 + 1000,
                     '6 storage ' || v::TEXT);
  PERFORM pg_temp.is(public.crm_deal_file_storage('org_mail_none') =
                     '{"files": 0, "bytes": 0, "email_attachment_files": 0, "email_attachment_bytes": 0}'::JSONB, '6 empty');
  PERFORM public.crm_enqueue_job('org_mail_a', 'email_attachment_fetch',
    JSONB_BUILD_OBJECT('mailbox_id', 'b5400000-0000-4000-8000-000000000001', 'unipile_email_id', 'u1', 'attachment_id', 'at1'),
    'email_attachment_fetch:u1:at1', NULL);
  PERFORM pg_temp.is((SELECT COUNT(*) FROM public.crm_jobs WHERE kind = 'email_attachment_fetch') = 1, '6 fetch job');
END;
$$;

-- 7. Handover copy: the kind with no send status; the expected record (idempotent); the match refuses another mailbox,
--    another Message-ID, an old record, a record already matched to another email. -------------------------------------
DO $$
DECLARE
  a TEXT := 'org_mail_a'; d UUID := 'd5400000-0000-4000-8000-000000000001'; peter UUID := 'a5400000-0000-4000-8000-000000000001';
  mb UUID := 'b5400000-0000-4000-8000-000000000001'; mb2 UUID := 'b5400000-0000-4000-8000-000000000002';
  e1 UUID; e2 UUID; m1 UUID; m2 UUID; m3 UUID; v JSONB;
BEGIN
  INSERT INTO public.crm_mailbox_messages (organization_id, mailbox_id, deal_id, contact_id, direction, kind, internet_message_id)
  VALUES (a, mb, d, peter, 'in', 'handover_copy', '<h1@gmail>') RETURNING id INTO m1;
  INSERT INTO public.crm_mailbox_messages (organization_id, mailbox_id, direction, kind, internet_message_id)
  VALUES (a, mb, 'in', 'handover_copy', '<h1@gmail>') RETURNING id INTO m2;
  INSERT INTO public.crm_mailbox_messages (organization_id, mailbox_id, direction, kind, internet_message_id)
  VALUES (a, mb2, 'in', 'handover_copy', '<h1@gmail>') RETURNING id INTO m3;
  PERFORM pg_temp.refused($q$INSERT INTO public.crm_mailbox_messages (organization_id, mailbox_id, direction, kind, send_status) VALUES ('org_mail_a', 'b5400000-0000-4000-8000-000000000001', 'in', 'handover_copy', 'sent')$q$, '23514', NULL);
  PERFORM pg_temp.refused($q$INSERT INTO public.crm_mailbox_messages (organization_id, mailbox_id, direction, kind) VALUES ('org_mail_a', 'b5400000-0000-4000-8000-000000000001', 'out', 'handover_copy')$q$, '23514', NULL);

  e1 := public.crm_expect_handover_copy(a, d, peter, mb, '<h1@gmail>', 'Re: your note', NOW() - INTERVAL '1 hour');
  e2 := public.crm_expect_handover_copy(a, d, peter, mb, 'h1@gmail', 'Re: your note', NOW());
  PERFORM pg_temp.is(e1 = e2, '7 expect is idempotent on (mailbox, Message-ID)');
  PERFORM public.crm_expect_handover_copy(a, d, peter, mb, '<old@gmail>', 'Old', NOW() - INTERVAL '8 days');
  PERFORM pg_temp.refused($q$SELECT public.crm_expect_handover_copy('org_mail_a', 'd5400000-0000-4000-8000-000000000001', NULL, 'b5400000-0000-4000-8000-000000000009', '<x@y>', NULL, NULL)$q$, 'P0002', 'mailbox_not_found');

  v := public.crm_match_handover_copy(a, mb2, '<h1@gmail>', m3);
  PERFORM pg_temp.is(NOT (v->>'matched')::BOOLEAN, '7 another mailbox does not match');
  v := public.crm_match_handover_copy(a, mb, '<h2@gmail>', m1);
  PERFORM pg_temp.is(NOT (v->>'matched')::BOOLEAN, '7 another Message-ID does not match');
  v := public.crm_match_handover_copy(a, mb, '<old@gmail>', m1);
  PERFORM pg_temp.is(NOT (v->>'matched')::BOOLEAN, '7 an old record does not match');
  v := public.crm_match_handover_copy('org_mail_b', mb, '<h1@gmail>', NULL);
  PERFORM pg_temp.is(NOT (v->>'matched')::BOOLEAN, '7 another workspace does not match');
  v := public.crm_match_handover_copy(a, mb, ' <h1@gmail> ', m1);
  PERFORM pg_temp.is((v->>'matched')::BOOLEAN AND (v->>'deal_id')::UUID = d AND (v->>'contact_id')::UUID = peter, '7 match ' || v::TEXT);
  PERFORM pg_temp.is((SELECT matched_message_id FROM public.crm_handover_copy_expected WHERE id = e1) = m1, '7 matched email kept');
  v := public.crm_match_handover_copy(a, mb, '<h1@gmail>', m1);
  PERFORM pg_temp.is((v->>'matched')::BOOLEAN, '7 the same email again matches (retry)');
  v := public.crm_match_handover_copy(a, mb, '<h1@gmail>', m2);
  PERFORM pg_temp.is(NOT (v->>'matched')::BOOLEAN, '7 a second email with the same Message-ID does not match');
  PERFORM pg_temp.refused(FORMAT($q$SELECT public.crm_match_handover_copy('org_mail_a', %L, '<h1@gmail>', %L)$q$, mb, m3), 'P0002', 'mailbox_message_not_found');
END;
$$;

-- 8. One reply, one task: both orders, the holder takeover, a non-holder CRM copy, the task set by the holder only. ---------
DO $$
DECLARE
  a TEXT := 'org_mail_a'; d UUID := 'd5400000-0000-4000-8000-000000000001'; peter UUID := 'a5400000-0000-4000-8000-000000000001';
  tp UUID := 'e5400000-0000-4000-8000-000000000001'; tc UUID := 'e5400000-0000-4000-8000-000000000002'; v JSONB;
BEGIN
  -- play first, then the holder's CRM copy takes it over and is told the play task to cancel
  v := public.crm_claim_reply(a, '<rep1@x>', 'play', peter, NULL, FALSE);
  PERFORM pg_temp.is((v->>'won')::BOOLEAN AND (v->>'first')::BOOLEAN, '8 play first wins');
  PERFORM pg_temp.is(public.crm_set_reply_claim_task(a, 'rep1@x', 'play', tp), '8 play sets its task');
  v := public.crm_claim_reply(a, 'rep1@x', 'crm', peter, d, TRUE);
  PERFORM pg_temp.is((v->>'won')::BOOLEAN AND NOT (v->>'first')::BOOLEAN AND v->>'existing_entry' = 'play'
                     AND (v->>'existing_task_id')::UUID = tp, '8 holder takes over ' || v::TEXT);
  PERFORM pg_temp.is(NOT public.crm_set_reply_claim_task(a, '<rep1@x>', 'play', tp), '8 play no longer sets the task');
  PERFORM pg_temp.is(public.crm_set_reply_claim_task(a, '<rep1@x>', 'crm', tc), '8 crm sets its task');
  v := public.crm_claim_reply(a, '<rep1@x>', 'play', peter, NULL, FALSE);
  PERFORM pg_temp.is(NOT (v->>'won')::BOOLEAN AND v->>'existing_entry' = 'crm' AND (v->>'existing_task_id')::UUID = tc,
                     '8 a later play entry loses');
  PERFORM pg_temp.is((SELECT entry = 'crm' AND deal_id = d AND task_id = tc FROM public.crm_reply_claims
                       WHERE organization_id = a AND internet_message_id = 'rep1@x'), '8 claim row');
  -- crm first, then play loses
  v := public.crm_claim_reply(a, '<rep2@x>', 'crm', peter, d, TRUE);
  PERFORM pg_temp.is((v->>'won')::BOOLEAN AND (v->>'first')::BOOLEAN, '8 crm first wins');
  v := public.crm_claim_reply(a, '<rep2@x>', 'play', peter, NULL, FALSE);
  PERFORM pg_temp.is(NOT (v->>'won')::BOOLEAN AND v->>'existing_entry' = 'crm', '8 play after crm loses');
  -- play first, a CRM copy that is not the holder's loses
  PERFORM public.crm_claim_reply(a, '<rep3@x>', 'play', peter, NULL, FALSE);
  v := public.crm_claim_reply(a, '<rep3@x>', 'crm', peter, d, FALSE);
  PERFORM pg_temp.is(NOT (v->>'won')::BOOLEAN AND v->>'existing_entry' = 'play', '8 non-holder crm copy loses');
  -- the same Message-ID in another workspace is its own claim
  v := public.crm_claim_reply('org_mail_b', '<rep1@x>', 'play', NULL, NULL, FALSE);
  PERFORM pg_temp.is((v->>'won')::BOOLEAN AND (v->>'first')::BOOLEAN, '8 another workspace claims on its own');
  PERFORM pg_temp.refused($q$SELECT public.crm_claim_reply('org_mail_a', '  ', 'play', NULL, NULL, FALSE)$q$, '22023', NULL);
  PERFORM pg_temp.refused($q$SELECT public.crm_claim_reply('org_mail_a', '<z@x>', 'mail', NULL, NULL, FALSE)$q$, '22023', 'bad_entry');
  PERFORM pg_temp.refused($q$SELECT public.crm_claim_reply('org_mail_a', '<z@x>', 'crm', NULL, 'd5400000-0000-4000-8000-000000000009', TRUE)$q$, 'P0002', 'deal_not_found');
END;
$$;

-- 9. Deleting the deal deletes its email texts, its files (sent ones too) and its expected copies; claims keep no deal. -----
DO $$
DECLARE
  d UUID := 'd5400000-0000-4000-8000-000000000001';
BEGIN
  PERFORM pg_temp.is((SELECT COUNT(*) FROM public.deal_email_texts WHERE deal_id = d) = 3, '9 texts before');
  DELETE FROM public.deals WHERE id = d;
  PERFORM pg_temp.is(NOT EXISTS (SELECT 1 FROM public.deal_email_texts WHERE deal_id = d), '9 texts gone');
  PERFORM pg_temp.is(NOT EXISTS (SELECT 1 FROM public.deal_files WHERE deal_id = d), '9 files gone');
  PERFORM pg_temp.is(NOT EXISTS (SELECT 1 FROM public.crm_handover_copy_expected WHERE deal_id = d), '9 expected copies gone');
  PERFORM pg_temp.is(NOT EXISTS (SELECT 1 FROM public.crm_reply_claims WHERE deal_id = d), '9 claims keep no deal');
END;
$$;

-- 10. Rights: no table or function of 540 and 541 is open to anon or authenticated. ----------------------------------------
DO $$
BEGIN
  PERFORM pg_temp.is((SELECT COUNT(*) FROM information_schema.role_table_grants
                       WHERE table_name IN ('deal_email_texts', 'crm_handover_copy_expected', 'crm_reply_claims')
                         AND grantee IN ('anon', 'authenticated')) = 0, '10 no table grants');
  PERFORM pg_temp.is((SELECT COUNT(*) FROM pg_proc p JOIN pg_namespace n ON n.oid = p.pronamespace
                       WHERE n.nspname = 'public'
                         AND p.proname IN ('crm_store_deal_email_text', 'crm_deal_email_texts_for', 'crm_deal_email_texts_list',
                                           'crm_delete_deal_email_text', 'crm_add_email_attachment', 'crm_deal_file_storage',
                                           'crm_expect_handover_copy', 'crm_match_handover_copy', 'crm_claim_reply',
                                           'crm_set_reply_claim_task', 'crm_mail_check_refs', 'crm_mail_message_id_norm')
                         AND (has_function_privilege('anon', p.oid, 'EXECUTE') OR has_function_privilege('authenticated', p.oid, 'EXECUTE'))) = 0,
                     '10 no function grants');
END;
$$;

ROLLBACK;
