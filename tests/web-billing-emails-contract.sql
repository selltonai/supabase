-- Contract of 574: one web email per event, the address, the facts in the queue, the phone untouched, the terms record.
BEGIN;
INSERT INTO public.organization (id, name) VALUES
  ('org_574webxxxxxxxxxxxxxxxxxxxA', 'Web A'), ('org_574webxxxxxxxxxxxxxxxxxxxB', 'Web B');
INSERT INTO public.billing_customers (organization_id, billing_email) VALUES ('org_574webxxxxxxxxxxxxxxxxxxxA', 'pay@web.io');

DO $$
DECLARE
  a constant text := 'org_574webxxxxxxxxxxxxxxxxxxxA';
  b constant text := 'org_574webxxxxxxxxxxxxxxxxxxxB';
  r jsonb; v_id uuid; q record; n integer;
BEGIN
  r := public.web_billing_email_queue(a, 'web_suspension', 'in_1', '{"outstanding_usd": 24.18}');
  ASSERT r->>'status' = 'queued', r::text;
  v_id := (r->>'id')::uuid;
  r := public.web_billing_email_queue(a, 'web_suspension', 'in_1', '{"outstanding_usd": 99}');
  ASSERT r->>'status' = 'already_queued' AND (r->>'id')::uuid = v_id, 'the same event was queued twice: ' || r;
  ASSERT public.web_billing_email_queue(a, 'web_suspension', 'in_2')->>'status' = 'queued', 'a second stop must be told';
  ASSERT public.web_billing_email_queue(a, 'web_spend_warning', '2026-12:50')->>'status' = 'queued';
  ASSERT public.web_billing_email_queue(a, 'web_spend_limit', '2026-12:50')->>'status' = 'queued';
  ASSERT public.web_billing_email_queue(a, 'web_spend_warning', '2027-01:50')->>'status' = 'queued', 'a new month must be told';

  ASSERT public.web_billing_email_queue(b, 'web_suspension', 'in_3')->>'status' = 'no_address';
  ASSERT public.web_billing_email_queue('org_none', 'web_suspension', 'in_3')->>'status' = 'unknown_organization';
  ASSERT public.web_billing_email_queue(a, 'welcome', 'x')->>'status' = 'invalid_request', 'a phone kind is not queued here';
  ASSERT public.web_billing_email_queue(a, 'web_suspension', ' ')->>'status' = 'invalid_request';

  SELECT * INTO q FROM public.phone_billing_emails_queued(100, 600, true) x WHERE x.id = v_id;
  ASSERT q.email = 'pay@web.io' AND q.sent_by = 'event' AND (q.facts->>'outstanding_usd')::numeric = 24.18, q::text;
  SELECT count(*) INTO n FROM public.phone_billing_emails_queued(100, 600, false) x WHERE x.organization_id = a;
  ASSERT n = 5, 'queued: ' || n;
  SELECT count(*) INTO n FROM public.phone_billing_emails_queued(100, 600, false) x WHERE x.organization_id = a;
  ASSERT n = 0, 'a leased email was taken twice';
  ASSERT public.phone_billing_email_sent(v_id, 'dry_run', NULL), 'not marked sent';
  ASSERT public.web_billing_email_queue(a, 'web_suspension', 'in_1')->>'status' = 'already_queued', 'a sent email went again';

  -- The phone keeps its once-per-pause rule.
  ASSERT (public.phone_billing_email_claim(a, 'paused', '2026-12-01', 'cron', 'pay@web.io')->>'claimed')::boolean;
  ASSERT NOT (public.phone_billing_email_claim(a, 'paused', '2026-12-01', 'cron', 'pay@web.io')->>'claimed')::boolean;

  INSERT INTO public.billing_terms_acceptances (organization_id, user_id, terms_version, source) VALUES (a, 'user_1', '2026-12-23', 'add_card');
  BEGIN
    INSERT INTO public.billing_terms_acceptances (organization_id, user_id, terms_version, source) VALUES (a, 'user_1', '2026-12-23', 'billing_page');
    RAISE EXCEPTION 'one person accepted one version twice';
  EXCEPTION WHEN unique_violation THEN NULL;
  END;
  DELETE FROM public.organization WHERE id = a;
  ASSERT EXISTS (SELECT 1 FROM public.billing_terms_acceptances WHERE organization_id = a), 'the acceptance went with the workspace';
  ASSERT NOT has_table_privilege('anon', 'public.billing_terms_acceptances', 'SELECT')
     AND NOT has_table_privilege('authenticated', 'public.billing_terms_acceptances', 'INSERT')
     AND NOT has_table_privilege('service_role', 'public.billing_terms_acceptances', 'DELETE'), 'the terms record is open';
  ASSERT NOT has_function_privilege('authenticated', 'public.web_billing_email_queue(text, text, text, jsonb)', 'EXECUTE');
END $$;
ROLLBACK;
