-- Migration 569's contract (PLAN_PHONE_BILLING_Z1_Z5_2026_12_18.md, D1 to D7). Run by tests/run-phone-billing-contract.sh
-- on a disposable database, after 530, 531, 532 and 569 applied twice. Each block is its own transaction.
CREATE OR REPLACE FUNCTION contract_fixture.check(ok boolean, what text) RETURNS void
LANGUAGE plpgsql AS $$
BEGIN
  IF ok IS NOT TRUE THEN RAISE EXCEPTION 'contract: %', what; END IF;
END $$;
CREATE OR REPLACE FUNCTION contract_fixture.add_card(p_org text) RETURNS void LANGUAGE sql AS $$
  INSERT INTO public.billing_customers (organization_id, stripe_customer_id, stripe_payment_method_id, card_last4)
  VALUES (p_org, 'cus_' || p_org, 'pm_' || p_org, '4242')
  ON CONFLICT (organization_id) DO UPDATE SET stripe_payment_method_id = excluded.stripe_payment_method_id, card_last4 = '4242'
$$;

-- Only the servers reach any of it.
DO $$
DECLARE f text;
BEGIN
  FOREACH f IN ARRAY ARRAY['public.phone_billing_address(text)', 'public.phone_billing_state(text)',
    'public.start_phone_grant(text, text, text)',
    'public.phone_billing_email_claim(text, text, timestamptz, text, text, integer)',
    'public.phone_billing_email_release(uuid)', 'public.phone_billing_emails_due(integer)',
    'public.phone_billing_emails_queued(integer, integer, boolean)', 'public.phone_billing_email_sent(uuid, text, text)',
    'public.phone_billing_email_failed(uuid, text, boolean, integer)'] LOOP
    PERFORM contract_fixture.check(NOT has_function_privilege('anon', f, 'EXECUTE')
      AND NOT has_function_privilege('authenticated', f, 'EXECUTE')
      AND has_function_privilege('service_role', f, 'EXECUTE'), 'service role only: ' || f);
    PERFORM contract_fixture.check((SELECT prosecdef AND proconfig IS NOT NULL FROM pg_proc WHERE oid = f::regprocedure),
      'security definer with a search path: ' || f);
  END LOOP;
  PERFORM contract_fixture.check(NOT has_table_privilege('anon', 'public.phone_start_grants', 'SELECT')
    AND NOT has_table_privilege('authenticated', 'public.phone_billing_emails', 'SELECT'), 'tables closed to the browser');
  PERFORM contract_fixture.check((SELECT value = 5.00 AND unit = 'usd' FROM public.billing_settings WHERE key = 'phone_start_grant_usd'),
    'the amount is a setting, 5.00');
END $$;

-- The baseline: a phone workspace paused before 569 is not mailed about that pause.
DO $$
BEGIN
  PERFORM contract_fixture.check((SELECT count(*) = 1 FROM public.phone_billing_emails
    WHERE organization_id = 'org_569beforexxxxxxxxxxxxxxxA' AND kind = 'paused' AND sent_by = 'baseline' AND status = 'sent'),
    'baseline row, once after two applies, never queued');
  PERFORM contract_fixture.check(NOT EXISTS (SELECT 1 FROM public.phone_billing_emails_queued(500, 600, true)
    WHERE organization_id = 'org_569beforexxxxxxxxxxxxxxxA'), 'a baseline row is never sent');
  PERFORM contract_fixture.check(NOT EXISTS (SELECT 1 FROM public.phone_billing_emails_due(500)
    WHERE organization_id = 'org_569beforexxxxxxxxxxxxxxxA'), 'an old pause is not due');
END $$;

-- Z1, D4: the state.
INSERT INTO public.organization (id, name, signup_source) VALUES
  ('org_569phoneonexxxxxxxxxxxxxA', 'Phone one', 'mobile'),
  ('org_569phonetwoxxxxxxxxxxxxxA', 'Phone two, same person', 'mobile'),
  ('org_569webxxxxxxxxxxxxxxxxxxA', 'Web', 'web'),
  ('org_569staffxxxxxxxxxxxxxxxxA', 'Ours', 'mobile'),
  ('org_569failxxxxxxxxxxxxxxxxxA', 'Failed payment', 'mobile'),
  ('org_569blockxxxxxxxxxxxxxxxxA', 'Blocked', 'mobile');
INSERT INTO public."user" (id, email) VALUES ('user_admin_two', 'admin.two@phone.io');
INSERT INTO public.user_organizations (user_id, organization_id, role, joined_at) VALUES
  ('user_member_two', 'org_569phonetwoxxxxxxxxxxxxxA', 'org:member', now() - interval '1 day'),
  ('user_admin_two', 'org_569phonetwoxxxxxxxxxxxxxA', 'org:admin', now());
DO $$
DECLARE r jsonb; s jsonb; v_allowance public.workspace_allowances%ROWTYPE;
BEGIN
  s := public.phone_billing_state('org_nobody_569');
  PERFORM contract_fixture.check(s = '{"state": "active"}'::jsonb, 'unknown workspace: active only, ' || s::text);
  PERFORM contract_fixture.check(public.phone_billing_state(NULL) = '{"state": "active"}'::jsonb, 'no id: active');

  s := public.phone_billing_state('org_569phoneonexxxxxxxxxxxxxA');
  PERFORM contract_fixture.check(s->>'state' = 'paused' AND s->>'reason' = 'no_card' AND (s->>'has_card')::boolean = false
    AND s->>'paused_at' IS NOT NULL, 'a new sign-up before its grant: paused no_card, ' || s::text);

  -- Z2: the grant, a plain Grant of 5 USD for 30 days.
  r := public.start_phone_grant('org_569phoneonexxxxxxxxxxxxxA', 'user_one', ' One@Phone.io ');
  PERFORM contract_fixture.check(r->>'status' = 'granted', 'granted: ' || r::text);
  SELECT * INTO v_allowance FROM public.workspace_allowances WHERE id = (r->>'allowance_id')::uuid;
  PERFORM contract_fixture.check(v_allowance.amount_usd = 5 AND v_allowance.reason = 'Grant: Phone start grant'
    AND v_allowance.dedupe_key = 'phone-start:user_one' AND v_allowance.status = 'active' AND v_allowance.kind = 'pilot'
    AND v_allowance.expires_at BETWEEN now() + interval '29 days 23 hours' AND now() + interval '30 days 1 hour',
    'a Grant the back office reads, 30 days');
  PERFORM contract_fixture.check((SELECT organization_id = 'org_569phoneonexxxxxxxxxxxxxA' AND email = 'one@phone.io'
    AND allowance_id = v_allowance.id FROM public.phone_start_grants WHERE clerk_user_id = 'user_one'), 'the person is recorded');
  s := public.phone_billing_state('org_569phoneonexxxxxxxxxxxxxA');
  PERFORM contract_fixture.check(s->>'state' = 'active' AND s->'reason' = 'null'::jsonb AND s->>'email' = 'one@phone.io'
    AND s->'paused_at' = 'null'::jsonb, 'on the grant: active, ' || s::text);
  PERFORM contract_fixture.check((SELECT payment_lock = 'grant_ended' AND work_access_mode = 'force_allow'
    FROM public.organization WHERE id = 'org_569phoneonexxxxxxxxxxxxxA'), 'the lock is armed under the grant (530)');
  PERFORM contract_fixture.check(NOT EXISTS (SELECT 1 FROM public.org_seats WHERE organization_id = 'org_569phoneonexxxxxxxxxxxxxA'
    AND seat_kind_changed_at IS NOT NULL), 'the grant opens no web seat');

  -- Once per person: a second workspace, and the same email under a new Clerk user.
  r := public.start_phone_grant('org_569phonetwoxxxxxxxxxxxxxA', 'user_one', 'one@phone.io');
  PERFORM contract_fixture.check(r->>'status' = 'already_given' AND r->>'organization_id' = 'org_569phoneonexxxxxxxxxxxxxA',
    'a second workspace gets none: ' || r::text);
  r := public.start_phone_grant('org_569phonetwoxxxxxxxxxxxxxA', 'user_one_again', 'ONE@phone.io');
  PERFORM contract_fixture.check(r->>'status' = 'already_given', 'the same email after Delete my account gets none');
  PERFORM contract_fixture.check(NOT EXISTS (SELECT 1 FROM public.workspace_allowances WHERE organization_id = 'org_569phonetwoxxxxxxxxxxxxxA'),
    'no allowance on the second workspace');
  s := public.phone_billing_state('org_569phonetwoxxxxxxxxxxxxxA');
  PERFORM contract_fixture.check(s->>'state' = 'paused' AND s->>'reason' = 'no_card' AND s->>'email' = 'admin.two@phone.io',
    'the second workspace: paused no_card, mail to its first admin, ' || s::text);

  -- Z3, D3: a card opens a phone workspace locked not_paid; 530 is unchanged, so the web lock stays.
  PERFORM contract_fixture.add_card('org_569phonetwoxxxxxxxxxxxxxA');
  PERFORM public.payment_lock_card_added('org_569phonetwoxxxxxxxxxxxxxA');
  s := public.phone_billing_state('org_569phonetwoxxxxxxxxxxxxxA');
  PERFORM contract_fixture.check(s->>'state' = 'active' AND (s->>'has_card')::boolean, 'a card: active, ' || s::text);
  PERFORM contract_fixture.check((SELECT payment_lock = 'not_paid' FROM public.organization WHERE id = 'org_569phonetwoxxxxxxxxxxxxxA'),
    '530 keeps the web closed (payment-lock contract D13)');
  UPDATE public.billing_customers SET billing_email = 'billing@phone.io' WHERE organization_id = 'org_569phonetwoxxxxxxxxxxxxxA';
  PERFORM contract_fixture.check(public.phone_billing_address('org_569phonetwoxxxxxxxxxxxxxA') = 'billing@phone.io', 'D5 the billing email first');

  -- A web workspace: no phone grant; its card does not open not_paid.
  r := public.start_phone_grant('org_569webxxxxxxxxxxxxxxxxxxA', 'user_web', 'web@web.io');
  PERFORM contract_fixture.check(r->>'status' = 'not_a_phone_signup', 'web: no grant');
  PERFORM contract_fixture.add_card('org_569webxxxxxxxxxxxxxxxxxxA');
  PERFORM public.payment_lock_card_added('org_569webxxxxxxxxxxxxxxxxxxA');
  s := public.phone_billing_state('org_569webxxxxxxxxxxxxxxxxxxA');
  PERFORM contract_fixture.check(s->>'state' = 'paused' AND s->>'reason' = 'no_card', 'web not_paid with a card stays paused');

  -- Free (D8): active whatever the lock; no grant is written for it.
  PERFORM public.free_new_workspace_if_staff('org_569staffxxxxxxxxxxxxxxxxA', 'borce@sellton.ai');
  r := public.start_phone_grant('org_569staffxxxxxxxxxxxxxxxxA', 'user_staff', 'borce@sellton.ai');
  PERFORM contract_fixture.check(r->>'status' = 'already_open'
    AND NOT EXISTS (SELECT 1 FROM public.phone_start_grants WHERE clerk_user_id = 'user_staff'), 'Free gets no grant: ' || r::text);
  PERFORM contract_fixture.check(public.phone_billing_state('org_569staffxxxxxxxxxxxxxxxxA')->>'state' = 'active', 'Free: active');

  -- A failed payment.
  PERFORM contract_fixture.add_card('org_569failxxxxxxxxxxxxxxxxxA');
  PERFORM public.payment_lock_card_added('org_569failxxxxxxxxxxxxxxxxxA');
  UPDATE public.organization SET payment_lock = NULL, dispatch_suspended = true, dispatch_suspended_reason = 'payment_failed',
         dispatch_suspended_at = '2026-12-01 10:00+00' WHERE id = 'org_569failxxxxxxxxxxxxxxxxxA';
  s := public.phone_billing_state('org_569failxxxxxxxxxxxxxxxxxA');
  PERFORM contract_fixture.check(s->>'state' = 'paused' AND s->>'reason' = 'payment_failed'
    AND (s->>'paused_at')::timestamptz = '2026-12-01 10:00+00', 'payment_failed with its time: ' || s::text);
  UPDATE public.organization SET dispatch_suspended = false, dispatch_suspended_reason = NULL, dispatch_suspended_at = NULL
   WHERE id = 'org_569failxxxxxxxxxxxxxxxxxA';
  UPDATE public.billing_customers SET status = 'suspended', failed_at = '2026-12-02 10:00+00' WHERE organization_id = 'org_569failxxxxxxxxxxxxxxxxxA';
  s := public.phone_billing_state('org_569failxxxxxxxxxxxxxxxxxA');
  PERFORM contract_fixture.check(s->>'reason' = 'payment_failed' AND (s->>'paused_at')::timestamptz = '2026-12-02 10:00+00',
    'a suspended card: payment_failed, ' || s::text);

  -- An admin block: paused, no reason.
  UPDATE public.organization SET payment_lock = NULL, work_access_mode = 'force_block', work_access_reason = 'by hand',
         work_access_updated_at = now() WHERE id = 'org_569blockxxxxxxxxxxxxxxxxA';
  s := public.phone_billing_state('org_569blockxxxxxxxxxxxxxxxxA');
  PERFORM contract_fixture.check(s->>'state' = 'paused' AND s->'reason' = 'null'::jsonb, 'admin block: ' || s::text);

  -- The grant spent: grant_used.
  PERFORM public.end_workspace_grant(v_allowance.id, 'spent', 'job', 5);
  s := public.phone_billing_state('org_569phoneonexxxxxxxxxxxxxA');
  PERFORM contract_fixture.check(s->>'state' = 'paused' AND s->>'reason' = 'grant_used' AND s->>'paused_at' IS NOT NULL,
    'grant spent: grant_used, ' || s::text);
  -- A card ends grant_ended (530): active.
  PERFORM contract_fixture.add_card('org_569phoneonexxxxxxxxxxxxxA');
  PERFORM public.payment_lock_card_added('org_569phoneonexxxxxxxxxxxxxA');
  PERFORM contract_fixture.check(public.phone_billing_state('org_569phoneonexxxxxxxxxxxxxA')->>'state' = 'active', 'grant used, then a card: active');
END $$;

-- The setting turns it off; a bad request writes nothing.
INSERT INTO public.organization (id, name, signup_source) VALUES ('org_569offxxxxxxxxxxxxxxxxxxA', 'Off', 'mobile');
DO $$
DECLARE r jsonb;
BEGIN
  UPDATE public.billing_settings SET value = 0 WHERE key = 'phone_start_grant_usd';
  r := public.start_phone_grant('org_569offxxxxxxxxxxxxxxxxxxA', 'user_off', 'off@phone.io');
  PERFORM contract_fixture.check(r->>'status' = 'off' AND NOT EXISTS (SELECT 1 FROM public.phone_start_grants WHERE clerk_user_id = 'user_off'), 'off');
  UPDATE public.billing_settings SET value = 5 WHERE key = 'phone_start_grant_usd';
  PERFORM contract_fixture.check(public.start_phone_grant('org_569offxxxxxxxxxxxxxxxxxxA', ' ', 'x@y.io')->>'status' = 'invalid_request', 'no user');
  PERFORM contract_fixture.check(public.start_phone_grant('org_missing_569', 'user_m', 'x@y.io')->>'status' = 'unknown_organization', 'no workspace');
END $$;

-- Z4, D6, D7: the emails.
DO $$
DECLARE r jsonb; v_id uuid; i int; v_key timestamptz;
BEGIN
  -- The welcome is due once the grant row exists, once.
  UPDATE public.phone_start_grants SET granted_at = now() WHERE clerk_user_id = 'user_one';
  PERFORM contract_fixture.check(EXISTS (SELECT 1 FROM public.phone_billing_emails_due(500)
    WHERE organization_id = 'org_569phoneonexxxxxxxxxxxxxA' AND kind = 'welcome' AND amount_usd = 5 AND expires_at IS NOT NULL
      AND seat_price_usd IS NOT DISTINCT FROM (SELECT value FROM public.billing_settings WHERE key = 'seat_mobile_4w_usd')),
    'welcome due, with the seat price');
  r := public.phone_billing_email_claim('org_569phoneonexxxxxxxxxxxxxA', 'welcome', NULL, 'cron', 'one@phone.io');
  PERFORM contract_fixture.check((r->>'claimed')::boolean, 'welcome claimed');
  r := public.phone_billing_email_claim('org_569phoneonexxxxxxxxxxxxxA', 'welcome', NULL, 'cron', 'one@phone.io');
  PERFORM contract_fixture.check(NOT (r->>'claimed')::boolean AND r->>'reason' = 'already_sent', 'welcome once: ' || r::text);
  PERFORM contract_fixture.check(NOT EXISTS (SELECT 1 FROM public.phone_billing_emails_due(500)
    WHERE organization_id = 'org_569phoneonexxxxxxxxxxxxxA' AND kind = 'welcome'), 'welcome no longer due');

  -- A no_card pause of a workspace made in the last 15 minutes waits for the webhook's grant.
  INSERT INTO public.organization (id, name, signup_source) VALUES ('org_569newxxxxxxxxxxxxxxxxxxA', 'Just made', 'mobile');
  PERFORM contract_fixture.check(NOT EXISTS (SELECT 1 FROM public.phone_billing_emails_due(500)
    WHERE organization_id = 'org_569newxxxxxxxxxxxxxxxxxxA'), 'a new sign-up waits');
  UPDATE public.organization SET created_at = now() - interval '1 hour' WHERE id = 'org_569newxxxxxxxxxxxxxxxxxxA';
  SELECT pause_key INTO v_key FROM public.phone_billing_emails_due(500)
   WHERE organization_id = 'org_569newxxxxxxxxxxxxxxxxxxA' AND kind = 'paused';
  PERFORM contract_fixture.check(v_key = (SELECT payment_locked_at FROM public.organization WHERE id = 'org_569newxxxxxxxxxxxxxxxxxxA'),
    'then the paused email is due for its pause');

  -- Paused once per pause; a failed send is released and due again.
  r := public.phone_billing_email_claim('org_569newxxxxxxxxxxxxxxxxxxA', 'paused', v_key, 'cron', NULL);
  v_id := (r->>'id')::uuid;
  PERFORM contract_fixture.check((SELECT status = 'queued' AND next_attempt_at > now() + interval '9 minutes'
    FROM public.phone_billing_emails WHERE id = v_id), 'a cron claim is queued and leased while the cron sends it');
  PERFORM contract_fixture.check(NOT EXISTS (SELECT 1 FROM public.phone_billing_emails_queued(500, 600, true) q WHERE q.id = v_id),
    'the queue does not take a cron claim inside its lease');
  PERFORM contract_fixture.check(NOT EXISTS (SELECT 1 FROM public.phone_billing_emails_due(500)
    WHERE organization_id = 'org_569newxxxxxxxxxxxxxxxxxxA'), 'claimed, not due');
  PERFORM public.phone_billing_email_release(v_id);
  PERFORM contract_fixture.check(EXISTS (SELECT 1 FROM public.phone_billing_emails_due(500)
    WHERE organization_id = 'org_569newxxxxxxxxxxxxxxxxxxA'), 'released, due again');
  r := public.phone_billing_email_claim('org_569newxxxxxxxxxxxxxxxxxxA', 'paused', v_key, 'cron', NULL);
  v_id := (r->>'id')::uuid;
  PERFORM contract_fixture.check(public.phone_billing_email_sent(v_id, 'sendgrid', 'sg-1'), 'marked sent');
  PERFORM contract_fixture.check((SELECT status = 'sent' AND sent_at IS NOT NULL AND attempts = 1 AND provider = 'sendgrid'
    AND provider_message_id = 'sg-1' AND next_attempt_at IS NULL FROM public.phone_billing_emails WHERE id = v_id), 'the sent row');
  PERFORM contract_fixture.check(NOT public.phone_billing_email_sent(v_id, 'sendgrid', 'sg-2'), 'sent once');
  PERFORM public.phone_billing_email_release(v_id);
  PERFORM contract_fixture.check(EXISTS (SELECT 1 FROM public.phone_billing_emails WHERE id = v_id), 'a sent row is never released');
  PERFORM contract_fixture.check((public.phone_billing_email_claim('org_569newxxxxxxxxxxxxxxxxxxA', 'paused', v_key, 'cron', NULL)->>'claimed')::boolean = false,
    'one email per pause');
  PERFORM contract_fixture.check(public.phone_billing_email_claim('org_569newxxxxxxxxxxxxxxxxxxA', 'paused', v_key, 'payment_failed', NULL)->>'reason' = 'invalid_request',
    'Modal no longer claims for the failed payment path');
  -- A new pause is a new email.
  PERFORM contract_fixture.check((public.phone_billing_email_claim('org_569newxxxxxxxxxxxxxxxxxxA', 'paused', v_key + interval '1 day', 'cron', NULL)->>'claimed')::boolean,
    'a new pause, a new email');

  -- The failed payment email is due for a failed phone workspace; not for a blocked one.
  UPDATE public.billing_customers SET status = 'active' WHERE organization_id = 'org_569failxxxxxxxxxxxxxxxxxA';
  UPDATE public.organization SET dispatch_suspended = true, dispatch_suspended_reason = 'payment_failed', dispatch_suspended_at = now()
   WHERE id = 'org_569failxxxxxxxxxxxxxxxxxA';
  PERFORM contract_fixture.check(EXISTS (SELECT 1 FROM public.phone_billing_emails_due(500)
    WHERE organization_id = 'org_569failxxxxxxxxxxxxxxxxxA' AND kind = 'payment_failed'), 'payment failed due');
  PERFORM contract_fixture.check(NOT EXISTS (SELECT 1 FROM public.phone_billing_emails_due(500)
    WHERE organization_id = 'org_569blockxxxxxxxxxxxxxxxxA'), 'an admin block sends nothing');
  PERFORM contract_fixture.check(NOT EXISTS (SELECT 1 FROM public.phone_billing_emails_due(500)
    WHERE organization_id = 'org_569webxxxxxxxxxxxxxxxxxxA'), 'a web workspace gets no phone email');

  -- Resend: queued, not sent; a second tap while it waits gives the same row.
  r := public.phone_billing_email_claim('org_569newxxxxxxxxxxxxxxxxxxA', 'paused', v_key, 'resend', 'x@phone.io');
  v_id := (r->>'id')::uuid;
  PERFORM contract_fixture.check((r->>'claimed')::boolean AND (SELECT status = 'queued' AND next_attempt_at IS NULL
    FROM public.phone_billing_emails WHERE id = v_id), 'a resend is queued, due at once');
  r := public.phone_billing_email_claim('org_569newxxxxxxxxxxxxxxxxxxA', 'paused', v_key, 'resend', 'X@phone.io');
  PERFORM contract_fixture.check((r->>'id')::uuid = v_id AND (r->>'already_queued')::boolean, 'a second tap: the same row, ' || r::text);
  -- The queue: a peek leases nothing, a take leases the row so a second run does not take it.
  PERFORM contract_fixture.check(EXISTS (SELECT 1 FROM public.phone_billing_emails_queued(500, 600, true) q
    WHERE q.id = v_id AND q.kind = 'paused' AND q.email = 'x@phone.io' AND q.sent_by = 'resend' AND q.amount_usd IS NULL), 'peek');
  PERFORM contract_fixture.check((SELECT next_attempt_at IS NULL FROM public.phone_billing_emails WHERE id = v_id), 'a peek leases nothing');
  PERFORM contract_fixture.check(EXISTS (SELECT 1 FROM public.phone_billing_emails_queued(500, 600, false) q WHERE q.id = v_id), 'taken');
  PERFORM contract_fixture.check(NOT EXISTS (SELECT 1 FROM public.phone_billing_emails_queued(500, 600, false) q WHERE q.id = v_id),
    'leased: a second run does not take it');
  -- A failed attempt is kept and tried again later; the fifth gives up and the failed one does not count.
  r := public.phone_billing_email_failed(v_id, 'SendGrid 500: down');
  PERFORM contract_fixture.check(r->>'status' = 'queued' AND (r->>'attempts')::int = 1 AND (SELECT last_error = 'SendGrid 500: down'
    AND next_attempt_at > now() FROM public.phone_billing_emails WHERE id = v_id), 'first failure: queued again, ' || r::text);
  FOR i IN 2..5 LOOP
    UPDATE public.phone_billing_emails SET next_attempt_at = now() - interval '1 second' WHERE id = v_id;
    PERFORM contract_fixture.check(EXISTS (SELECT 1 FROM public.phone_billing_emails_queued(500, 600, false) q WHERE q.id = v_id),
      'its time came: taken again ' || i);
    r := public.phone_billing_email_failed(v_id, 'SendGrid 500: down');
  END LOOP;
  PERFORM contract_fixture.check(r->>'status' = 'failed' AND (r->>'attempts')::int = 5, 'the fifth failure stops it, ' || r::text);
  PERFORM contract_fixture.check(NOT EXISTS (SELECT 1 FROM public.phone_billing_emails_queued(500, 600, true) q WHERE q.id = v_id),
    'a failed row leaves the queue');
  PERFORM contract_fixture.check(NOT (public.phone_billing_email_failed(v_id, 'again')->>'recorded')::boolean, 'a failed row stays failed');
  -- 3 a day per workspace, then the limit; a failed resend does not count.
  FOR i IN 1..3 LOOP
    r := public.phone_billing_email_claim('org_569newxxxxxxxxxxxxxxxxxxA', 'paused', v_key, 'resend', 'x@phone.io');
    PERFORM contract_fixture.check((r->>'claimed')::boolean AND NOT coalesce((r->>'already_queued')::boolean, false), 'resend ' || i);
    PERFORM contract_fixture.check(public.phone_billing_email_sent((r->>'id')::uuid, 'sendgrid', NULL), 'resend sent ' || i);
  END LOOP;
  r := public.phone_billing_email_claim('org_569newxxxxxxxxxxxxxxxxxxA', 'paused', v_key, 'resend', 'x@phone.io');
  PERFORM contract_fixture.check(NOT (r->>'claimed')::boolean AND r->>'reason' = 'limit', 'the fourth: limit, ' || r::text);
  UPDATE public.phone_billing_emails SET created_at = now() - interval '25 hours' WHERE organization_id = 'org_569newxxxxxxxxxxxxxxxxxxA' AND sent_by = 'resend';
  r := public.phone_billing_email_claim('org_569newxxxxxxxxxxxxxxxxxxA', 'paused', v_key, 'resend', NULL);
  PERFORM contract_fixture.check((r->>'claimed')::boolean, 'a day later: allowed again');
  -- An address that must not be mailed: stopped at once with the reason, no attempt counted.
  r := public.phone_billing_email_failed((r->>'id')::uuid, 'suppressed: bounce', true);
  PERFORM contract_fixture.check(r->>'status' = 'failed' AND (r->>'attempts')::int = 0, 'final: ' || r::text);
  -- The welcome's facts come with the queued row.
  r := public.phone_billing_email_claim('org_569phoneonexxxxxxxxxxxxxA', 'welcome', NULL, 'resend', 'one@phone.io');
  PERFORM contract_fixture.check(EXISTS (SELECT 1 FROM public.phone_billing_emails_queued(500, 600, true) q
    WHERE q.id = (r->>'id')::uuid AND q.amount_usd = 5 AND q.expires_at IS NOT NULL), 'a queued welcome carries the grant');
  PERFORM contract_fixture.check(public.phone_billing_email_claim('org_missing_569', 'paused', NULL, 'resend', NULL)->>'reason' = 'unknown_organization', 'no workspace');
  PERFORM contract_fixture.check(public.phone_billing_email_claim('org_569newxxxxxxxxxxxxxxxxxxA', 'other', NULL, 'cron', NULL)->>'reason' = 'invalid_request', 'bad kind');
END $$;

-- Delete my account: the workspace goes, its emails go with it, the record of the grant stays (D2).
DO $$
BEGIN
  DELETE FROM public.workspace_allowances WHERE organization_id = 'org_569phoneonexxxxxxxxxxxxxA';
  DELETE FROM public.billing_customers WHERE organization_id = 'org_569phoneonexxxxxxxxxxxxxA';
  DELETE FROM public.organization WHERE id = 'org_569phoneonexxxxxxxxxxxxxA';
  PERFORM contract_fixture.check(EXISTS (SELECT 1 FROM public.phone_start_grants WHERE clerk_user_id = 'user_one')
    AND NOT EXISTS (SELECT 1 FROM public.phone_billing_emails WHERE organization_id = 'org_569phoneonexxxxxxxxxxxxxA'), 'D2');
  PERFORM contract_fixture.check(NOT EXISTS (SELECT 1 FROM public.phone_billing_emails_due(500)
    WHERE organization_id = 'org_569phoneonexxxxxxxxxxxxxA'), 'a deleted workspace is never mailed');
  INSERT INTO public.organization (id, name, signup_source) VALUES ('org_569againxxxxxxxxxxxxxxxxA', 'Again', 'mobile');
  PERFORM contract_fixture.check(public.start_phone_grant('org_569againxxxxxxxxxxxxxxxxA', 'user_one', 'one@phone.io')->>'status' = 'already_given',
    'a new sign-up of the same person: no second grant');
END $$;
