-- Migration 530's contract (plan section 8, D1 to D12). Run by tests/run-payment-lock-contract.sh on a disposable
-- database, after 453, 454 and 530 applied twice. Each block is its own transaction.
CREATE OR REPLACE FUNCTION contract_fixture.check(ok boolean, what text) RETURNS void
LANGUAGE plpgsql AS $$
BEGIN
  IF ok IS NOT TRUE THEN RAISE EXCEPTION 'contract: %', what; END IF;
END $$;

-- Open as the app and the engine decide it.
CREATE OR REPLACE FUNCTION contract_fixture.is_open(p_org text) RETURNS boolean LANGUAGE sql AS $$
  SELECT CASE
    WHEN work_access_mode = 'force_allow' AND (work_access_until IS NULL OR work_access_until > now()) THEN true
    WHEN work_access_mode = 'force_block' AND (work_access_until IS NULL OR work_access_until > now()) THEN false
    WHEN payment_lock IS NOT NULL THEN false
    ELSE NOT dispatch_suspended END
  FROM public.organization WHERE id = p_org
$$;
CREATE OR REPLACE FUNCTION contract_fixture.lock_of(p_org text) RETURNS text LANGUAGE sql AS $$
  SELECT coalesce(payment_lock, '-') FROM public.organization WHERE id = p_org
$$;
-- The grant's time passes: its row and its override move into the past, nothing else runs.
CREATE OR REPLACE FUNCTION contract_fixture.pass_time(p_org text) RETURNS void LANGUAGE sql AS $$
  UPDATE public.workspace_allowances SET starts_at = now() - interval '20 days', expires_at = now() - interval '1 minute'
   WHERE organization_id = p_org AND status = 'active';
  UPDATE public.organization SET work_access_until = now() - interval '1 minute' WHERE id = p_org;
$$;
CREATE OR REPLACE FUNCTION contract_fixture.add_card(p_org text) RETURNS void LANGUAGE sql AS $$
  INSERT INTO public.billing_customers (organization_id, stripe_customer_id, stripe_payment_method_id, card_last4)
  VALUES (p_org, 'cus_' || p_org, 'pm_' || p_org, '4242')
  ON CONFLICT (organization_id) DO UPDATE SET stripe_payment_method_id = excluded.stripe_payment_method_id, card_last4 = '4242'
$$;

-- D1. New sign-ups --------------------------------------------------------------------------------------
DO $$
BEGIN
  INSERT INTO public.organization (id, name) VALUES ('org_3MpXT6SkEF3nL5lF6mbDOhb9vQA', 'No setting');
  PERFORM contract_fixture.check(contract_fixture.lock_of('org_3MpXT6SkEF3nL5lF6mbDOhb9vQA') = '-', 'D1 no setting: no lock');
  INSERT INTO public.billing_settings (key, value, unit) VALUES ('lock_new_workspaces', 0, 'count');
  INSERT INTO public.organization (id, name) VALUES ('org_3MpXT6SkEF3nL5lF6mbDOhb9vQB', 'Switch 0');
  PERFORM contract_fixture.check(contract_fixture.lock_of('org_3MpXT6SkEF3nL5lF6mbDOhb9vQB') = '-', 'D1 switch 0: no lock');
  UPDATE public.billing_settings SET value = 1 WHERE key = 'lock_new_workspaces';
  INSERT INTO public.organization (id, name) VALUES ('org_3MpXT6SkEF3nL5lF6mbDOhb9vQC', 'Locked');
  PERFORM contract_fixture.check(contract_fixture.lock_of('org_3MpXT6SkEF3nL5lF6mbDOhb9vQC') = 'not_paid'
    AND NOT contract_fixture.is_open('org_3MpXT6SkEF3nL5lF6mbDOhb9vQC'), 'D1 a Clerk sign-up is locked');
  INSERT INTO public.organization (id, name) VALUES ('org_crm_stack_sim_20261203', 'Test sim');
  PERFORM contract_fixture.check(contract_fixture.lock_of('org_crm_stack_sim_20261203') = '-', 'D1 a test id is not locked');
  INSERT INTO public.organization (id, name, signup_source) VALUES ('org_3MpXT6SkEF3nL5lF6mbDOhb9vQD', 'Phone', 'mobile');
  PERFORM contract_fixture.check(contract_fixture.lock_of('org_3MpXT6SkEF3nL5lF6mbDOhb9vQD') = 'not_paid', 'D1 a phone sign-up is locked on the web too');
  INSERT INTO public.organization (id, name) VALUES ('org_3MpXT6SkEF3nL5lF6mbDOhb9vQE', 'Untitled Organization');
  UPDATE public.organization SET signup_source = 'mobile', name = 'Phone later' WHERE id = 'org_3MpXT6SkEF3nL5lF6mbDOhb9vQE';
  PERFORM contract_fixture.check(contract_fixture.lock_of('org_3MpXT6SkEF3nL5lF6mbDOhb9vQE') = 'not_paid', 'D1 still locked when the phone claims it');
  UPDATE public.organization SET signup_source = 'web' WHERE id = 'org_3MpXT6SkEF3nL5lF6mbDOhb9vQC';
  PERFORM contract_fixture.check(contract_fixture.lock_of('org_3MpXT6SkEF3nL5lF6mbDOhb9vQC') = 'not_paid', 'D1 web stays locked');
  INSERT INTO public.organization (id, name) VALUES ('org_3MpXT6SkEF3nL5lF6mbDOhb9vQA', 'Again')
  ON CONFLICT (id) DO UPDATE SET name = excluded.name;
  PERFORM contract_fixture.check(contract_fixture.lock_of('org_3MpXT6SkEF3nL5lF6mbDOhb9vQA') = '-', 'D1 an upsert locks no existing workspace');
END $$;

-- D2. Browsers ------------------------------------------------------------------------------------------
DO $$
DECLARE col text;
BEGIN
  FOREACH col IN ARRAY ARRAY['payment_lock = NULL', 'activation_paid_at = now()', 'work_access_mode = ''force_allow''',
                             'billing_cohort = ''new''', 'fees_paused_at = now()', 'dispatch_suspended = true',
                             'payment_lock_by = ''x'''] LOOP
    BEGIN
      SET LOCAL ROLE anon;
      EXECUTE format('UPDATE public.organization SET %s WHERE id = %L', col, 'org_3MpXT6SkEF3nL5lF6mbDOhb9vQC');
      RAISE EXCEPTION 'contract: D2 anon changed %', col;
    EXCEPTION WHEN insufficient_privilege THEN NULL; END;
    RESET ROLE;
  END LOOP;
  BEGIN
    SET LOCAL ROLE authenticated;
    INSERT INTO public.organization (id, name, activation_paid_at) VALUES ('org_3MpXT6SkEF3nL5lF6mbDOhb9vQF', 'x', now());
    RAISE EXCEPTION 'contract: D2 authenticated inserted an activated workspace';
  EXCEPTION WHEN insufficient_privilege THEN NULL; END;
  RESET ROLE;
  SET LOCAL ROLE authenticated;
  UPDATE public.organization SET name = 'Renamed' WHERE id = 'org_3MpXT6SkEF3nL5lF6mbDOhb9vQC';
  INSERT INTO public.organization (id, name) VALUES ('org_3MpXT6SkEF3nL5lF6mbDOhb9vQG', 'Browser made');
  RESET ROLE;
  PERFORM contract_fixture.check((SELECT name = 'Renamed' FROM public.organization WHERE id = 'org_3MpXT6SkEF3nL5lF6mbDOhb9vQC'),
    'D2 other columns still save');
  PERFORM contract_fixture.check(contract_fixture.lock_of('org_3MpXT6SkEF3nL5lF6mbDOhb9vQG') = 'not_paid', 'D2 a row inserted by a browser is locked too');
  PERFORM contract_fixture.check(
    NOT has_table_privilege('anon', 'public.discount_codes', 'SELECT') AND NOT has_table_privilege('authenticated', 'public.discount_codes', 'INSERT')
    AND NOT has_table_privilege('anon', 'public.activation_fees', 'INSERT') AND NOT has_table_privilege('anon', 'public.discount_code_redemptions', 'SELECT')
    AND has_table_privilege('service_role', 'public.discount_codes', 'UPDATE') AND has_table_privilege('service_role', 'public.activation_fees', 'INSERT'),
    'D2 codes and activation records are server-only');
  PERFORM contract_fixture.check((SELECT count(*) = 13 AND bool_and(NOT has_function_privilege('anon', p.oid, 'EXECUTE')
      AND NOT has_function_privilege('authenticated', p.oid, 'EXECUTE') AND has_function_privilege('service_role', p.oid, 'EXECUTE')
      AND p.prosecdef AND p.proconfig = ARRAY['search_path=public'])
    FROM pg_proc p WHERE p.proname IN ('start_workspace_grant', 'extend_workspace_grant', 'end_workspace_grant',
      'payment_lock_card_added', 'payment_lock_card_removed', 'activate_with_discount_code', 'lock_unpaid_workspace',
      'workspace_card_on_file', 'workspace_is_archived', 'close_past_workspace_grant', 'open_web_seats', 'redeem_package_code', 'activate_package_checkout')),
    'D2 functions: service role only, definer, search_path');
  SET LOCAL ROLE service_role;
  UPDATE public.organization SET payment_lock = NULL WHERE id = 'org_3MpXT6SkEF3nL5lF6mbDOhb9vQG';
  RESET ROLE;
END $$;

-- D3. A Grant starts ------------------------------------------------------------------------------------
INSERT INTO public.organization (id, name, payment_lock, payment_lock_by) VALUES
  ('g_start', 'Start', 'not_paid', 'system:signup'), ('g_open', 'Open by hand', NULL, NULL), ('g_paying', 'Paying', NULL, NULL),
  ('g_existing', 'Existing', NULL, NULL), ('g_failed', 'Failed', NULL, NULL), ('g_blocked', 'Blocked', NULL, NULL),
  ('g_oldbudget', 'Old budget', NULL, NULL), ('g_goodwill', 'Goodwill', NULL, NULL), ('g_usage', 'Usage grant', NULL, NULL),
  ('g_arch', 'Archived', NULL, NULL), ('g_ima', 'Ima like', NULL, NULL), ('g_card', 'Card, not started', NULL, NULL);
DO $$
DECLARE r jsonb; a record; o record; b record;
BEGIN
  INSERT INTO public.billing_customers (organization_id, monthly_spend_limit, auto_charge_enabled) VALUES ('g_start', 100, false);
  r := public.start_workspace_grant('g_start', 100, 14, 'two weeks', 'borce@sellton.ai', 'k1', true, NULL);
  PERFORM contract_fixture.check(r->>'status' = 'started', 'D3 started: ' || r::text);
  SELECT * INTO a FROM public.workspace_allowances WHERE organization_id = 'g_start';
  PERFORM contract_fixture.check(a.kind = 'pilot' AND a.status = 'active' AND a.amount_usd = 100 AND a.reason = 'Grant: two weeks'
    AND a.expires_at = now() + interval '14 days' AND a.approved_at IS NOT NULL AND NOT a.invoiced, 'D3 the row: ' || row_to_json(a));
  SELECT * INTO o FROM public.organization WHERE id = 'g_start';
  PERFORM contract_fixture.check(o.work_access_mode = 'force_allow' AND o.work_access_reason LIKE 'Allowance: Grant 100.00 USD until %'
    AND o.work_access_until = a.expires_at AND o.payment_lock = 'grant_ended' AND o.activation_paid_at IS NULL
    AND o.billing_cohort = 'new' AND contract_fixture.is_open('g_start'), 'D3 open, armed, not activated: ' || row_to_json(o));
  SELECT * INTO b FROM public.billing_customers WHERE organization_id = 'g_start';
  PERFORM contract_fixture.check(b.monthly_spend_limit IS NULL AND b.auto_charge_enabled, 'D3 the grant is the only limit');
  r := public.start_workspace_grant('g_start', 100, 14, 'two weeks', 'borce@sellton.ai', 'k1', true, NULL);
  PERFORM contract_fixture.check(r->>'status' = 'already_done', 'D3 same key twice');
  r := public.start_workspace_grant('g_start', 50, 7, 'again', 'borce@sellton.ai', 'k2', true, NULL);
  PERFORM contract_fixture.check(r->>'status' = 'grant_running', 'D3 one at a time');
  r := public.start_workspace_grant('g_start', 0, 7, 'x', 'a', NULL);
  PERFORM contract_fixture.check(r->>'status' = 'invalid_request'
    AND (public.start_workspace_grant('g_start', 5, 0, 'x', 'a', NULL))->>'status' = 'invalid_request'
    AND (public.start_workspace_grant('g_start', 5, 7, ' ', 'a', NULL))->>'status' = 'invalid_request'
    AND (public.start_workspace_grant('nope', 5, 7, 'x', 'a', NULL))->>'status' = 'unknown_organization', 'D3 bad requests');

  UPDATE public.organization SET work_access_mode = 'force_allow', work_access_reason = 'Trail' WHERE id = 'g_open';
  PERFORM contract_fixture.check((public.start_workspace_grant('g_open', 5, 7, 'x', 'a', NULL, false))->>'status' = 'already_open', 'D3 a code never replaces a manual override');
  r := public.start_workspace_grant('g_open', 5, 7, 'x', 'a', NULL, true);
  PERFORM contract_fixture.check(r->>'status' = 'started'
    AND (SELECT work_access_until IS NOT NULL FROM public.organization WHERE id = 'g_open'), 'D3 staff replace it');

  PERFORM contract_fixture.add_card('g_paying');
  UPDATE public.billing_customers SET billing_started_at = now() - interval '30 days' WHERE organization_id = 'g_paying';
  UPDATE public.organization SET billing_cohort = 'existing' WHERE id = 'g_existing';
  UPDATE public.organization SET dispatch_suspended = true, dispatch_suspended_reason = 'payment_failed' WHERE id = 'g_failed';
  UPDATE public.organization SET work_access_mode = 'force_block', work_access_reason = 'Debt' WHERE id = 'g_blocked';
  UPDATE public.organization SET dispatch_suspended = true, dispatch_suspended_reason = 'archived' WHERE id = 'g_arch';
  PERFORM contract_fixture.check((public.start_workspace_grant('g_paying', 5, 7, 'x', 'a', NULL, true))->>'status' = 'paying', 'D3 paying');
  PERFORM contract_fixture.check((public.start_workspace_grant('g_existing', 5, 7, 'x', 'a', NULL, true))->>'status' = 'paying', 'D3 existing cohort');
  PERFORM contract_fixture.check((public.start_workspace_grant('g_failed', 5, 7, 'x', 'a', NULL, true))->>'status' = 'payment_failed', 'D3 failed payment');
  PERFORM contract_fixture.check((public.start_workspace_grant('g_blocked', 5, 7, 'x', 'a', NULL, true))->>'status' = 'blocked_by_admin', 'D3 blocked by staff');
  PERFORM contract_fixture.check((public.start_workspace_grant('g_arch', 5, 7, 'x', 'a', NULL, true))->>'status' = 'archived', 'D3 archived');
  PERFORM contract_fixture.check((SELECT count(*) = 0 FROM public.workspace_allowances
    WHERE organization_id IN ('g_paying', 'g_existing', 'g_failed', 'g_blocked', 'g_arch')), 'D3 refusals write nothing');

  UPDATE public.organization SET work_access_mode = 'force_block', work_access_reason = 'Allowance spent: x', fees_paused_at = now(),
    dispatch_suspended = true, dispatch_suspended_reason = 'card_required' WHERE id = 'g_oldbudget';
  r := public.start_workspace_grant('g_oldbudget', 5, 7, 'x', 'a', NULL, true);
  PERFORM contract_fixture.check(r->>'status' = 'started'
    AND contract_fixture.is_open('g_oldbudget')
    AND (SELECT fees_paused_at IS NULL AND NOT dispatch_suspended FROM public.organization WHERE id = 'g_oldbudget'), 'D3 after an old budget');

  INSERT INTO public.workspace_allowances (organization_id, kind, amount_usd, expires_at, reason, set_by, approved_by, approved_at, status, on_end)
  VALUES ('g_goodwill', 'goodwill', 25, now() + interval '30 days', 'Usage grant: sorry', 's', 's', now(), 'active', 'continue_billed'),
         ('g_usage', 'pilot', 25, now() + interval '30 days', 'Usage grant: deal', 's', 's', now(), 'active', 'continue_billed');
  r := public.start_workspace_grant('g_goodwill', 5, 7, 'x', 'a', NULL, true);
  PERFORM contract_fixture.check(r->>'status' = 'started' AND r->>'replaced_goodwill_id' IS NOT NULL
    AND (SELECT count(*) = 1 FROM public.workspace_allowances WHERE organization_id = 'g_goodwill' AND status = 'ended' AND kind = 'goodwill'), 'D3 goodwill gives way');
  PERFORM contract_fixture.check((public.start_workspace_grant('g_usage', 5, 7, 'x', 'a', NULL, true))->>'status' = 'grant_running', 'D3 a package grant stays');

  INSERT INTO public.billing_customers (organization_id, billing_started_at, card_added_at) VALUES ('g_ima', now() - interval '200 days', now() - interval '200 days');
  PERFORM public.start_workspace_grant('g_ima', 5, 7, 'x', 'a', NULL, true);
  PERFORM contract_fixture.check((SELECT billing_started_at IS NULL AND card_added_at IS NULL FROM public.billing_customers WHERE organization_id = 'g_ima')
    AND (SELECT billing_cohort = 'new' FROM public.organization WHERE id = 'g_ima'), 'D3 the old billing start goes');

  PERFORM contract_fixture.add_card('g_card');
  r := public.start_workspace_grant('g_card', 5, 7, 'x', 'a', NULL, true);
  PERFORM contract_fixture.check(r->>'status' = 'started'
    AND contract_fixture.lock_of('g_card') = '-', 'D3 a card on file: no lock armed');
END $$;

-- D4, D5, D6. Time passes, more, the end -----------------------------------------------------------------
DO $$
DECLARE r jsonb; v uuid;
BEGIN
  SELECT id INTO v FROM public.workspace_allowances WHERE organization_id = 'g_start' AND status = 'active';
  r := public.extend_workspace_grant(v, 50, 7, 'borce@sellton.ai');
  PERFORM contract_fixture.check(r->>'status' = 'extended' AND (r->>'amount_usd')::numeric = 150
    AND (SELECT work_access_until = expires_at FROM public.organization o JOIN public.workspace_allowances a ON a.id = v WHERE o.id = 'g_start'),
    'D5 extended: ' || r::text);
  UPDATE public.workspace_allowances SET spent_usd = 130, last_alert_percent = 80 WHERE id = v;
  PERFORM public.extend_workspace_grant(v, 150, 0, 'b');
  PERFORM contract_fixture.check((SELECT last_alert_percent = 0 FROM public.workspace_allowances WHERE id = v), 'D5 alerts start again below 50%');
  -- Most of the time is gone: dollars alone do not repeat an alert.
  UPDATE public.workspace_allowances SET starts_at = now() - interval '200 days', last_alert_percent = 80 WHERE id = v;
  PERFORM public.extend_workspace_grant(v, 10, 0, 'b');
  PERFORM contract_fixture.check((SELECT last_alert_percent = 80 FROM public.workspace_allowances WHERE id = v), 'D5 time counts too');
  PERFORM contract_fixture.check((public.extend_workspace_grant(v, 0, 0, 'b'))->>'status' = 'invalid_request'
    AND (public.extend_workspace_grant(gen_random_uuid(), 5, 0, 'b'))->>'status' = 'not_running', 'D5 refusals');

  PERFORM contract_fixture.pass_time('g_start');
  PERFORM contract_fixture.check(NOT contract_fixture.is_open('g_start') AND contract_fixture.lock_of('g_start') = 'grant_ended',
    'D4 the date passes: locked with no job');
  PERFORM contract_fixture.check((public.extend_workspace_grant(v, 5, 5, 'b'))->>'status' = 'not_running', 'D5 not after its end');
  r := public.end_workspace_grant(v, 'expired', 'job', 64);
  PERFORM contract_fixture.check(r->>'status' = 'ended' AND (r->>'locked')::boolean
    AND (SELECT status = 'expired' AND spent_usd = 64 AND ended_at = expires_at FROM public.workspace_allowances WHERE id = v)
    AND (SELECT work_access_mode = 'auto' AND payment_lock = 'grant_ended' AND fees_paused_at IS NULL FROM public.organization WHERE id = 'g_start'),
    'D6 expired: ' || r::text);
  PERFORM contract_fixture.check((public.end_workspace_grant(v, 'expired', 'job'))->>'status' = 'not_running', 'D6 twice');

  SELECT id INTO v FROM public.workspace_allowances WHERE organization_id = 'g_card' AND status = 'active';
  r := public.end_workspace_grant(v, 'spent', 'job', 5);
  PERFORM contract_fixture.check(NOT (r->>'locked')::boolean AND contract_fixture.is_open('g_card'), 'D6 a card on file goes on: ' || r::text);

  SELECT id INTO v FROM public.workspace_allowances WHERE organization_id = 'g_oldbudget' AND status = 'active';
  r := public.end_workspace_grant(v, 'ended', 'borce@sellton.ai');
  PERFORM contract_fixture.check(NOT contract_fixture.is_open('g_oldbudget'), 'D6 ended by staff locks');
  r := public.start_workspace_grant('g_start', 10, 3, 'again', 'a', NULL, true);
  PERFORM contract_fixture.check(r->>'status' = 'started'
    AND contract_fixture.is_open('g_start'), 'D6 a second Grant after the first');
END $$;

-- D7. Cards ---------------------------------------------------------------------------------------------
INSERT INTO public.organization (id, name, payment_lock, payment_lock_by) VALUES
  ('c_new', 'Never paid', 'not_paid', 'system:signup'), ('c_grant', 'Grant', 'not_paid', 'system:signup'), ('c_code', 'Code', 'card_required', 'x'),
  ('c_free', 'No lock', NULL, NULL);
DO $$
DECLARE r jsonb; v uuid;
BEGIN
  PERFORM contract_fixture.add_card('c_new'); PERFORM contract_fixture.add_card('c_code'); PERFORM contract_fixture.add_card('c_free');
  r := public.payment_lock_card_added('c_new');
  PERFORM contract_fixture.check(NOT (r->>'cleared')::boolean AND contract_fixture.lock_of('c_new') = 'not_paid', 'D7 only a card never opens a new workspace');
  r := public.payment_lock_card_added('c_code');
  PERFORM contract_fixture.check((r->>'cleared')::boolean AND contract_fixture.is_open('c_code'), 'D7 card only code, then a card');
  r := public.payment_lock_card_added('c_free');
  PERFORM contract_fixture.check(NOT (r->>'cleared')::boolean
    AND (SELECT activation_paid_at IS NULL FROM public.organization WHERE id = 'c_free'), 'D7 no lock: nothing changes');

  PERFORM public.start_workspace_grant('c_grant', 10, 7, 'x', 'a', NULL, true);
  PERFORM contract_fixture.check(NOT (public.payment_lock_card_added('c_grant')->>'cleared')::boolean, 'D7 without a card it clears nothing');
  PERFORM contract_fixture.add_card('c_grant');
  r := public.payment_lock_card_added('c_grant');
  PERFORM contract_fixture.check((r->>'cleared')::boolean AND (SELECT activation_paid_at IS NOT NULL FROM public.organization WHERE id = 'c_grant'),
    'D7 a card during a Grant');
  UPDATE public.billing_customers SET stripe_payment_method_id = NULL, card_last4 = NULL WHERE organization_id = 'c_grant';
  r := public.payment_lock_card_removed('c_grant');
  PERFORM contract_fixture.check((r->>'grant_running')::boolean AND contract_fixture.is_open('c_grant')
    AND contract_fixture.lock_of('c_grant') = 'grant_ended', 'D7 card removed during a Grant');
  PERFORM contract_fixture.check(NOT (public.payment_lock_card_removed('c_code')->>'grant_running')::boolean, 'D7 card removed with no Grant');
  PERFORM contract_fixture.pass_time('c_grant');
  PERFORM contract_fixture.check(NOT contract_fixture.is_open('c_grant'), 'D7 and then locks at its date');
  PERFORM contract_fixture.add_card('c_grant');
  PERFORM public.payment_lock_card_added('c_grant');
  PERFORM contract_fixture.check(contract_fixture.is_open('c_grant'), 'D7 a card before the job closed the row');
  SELECT id INTO v FROM public.workspace_allowances WHERE organization_id = 'c_grant' AND status = 'active';
  PERFORM public.end_workspace_grant(v, 'expired', 'job', 3);
  PERFORM contract_fixture.check(contract_fixture.is_open('c_grant') AND contract_fixture.lock_of('c_grant') = '-', 'D7 the late job does not lock a card');
END $$;

-- D8. Codes ---------------------------------------------------------------------------------------------
INSERT INTO public.organization (id, name, payment_lock, payment_lock_by) VALUES
  ('k_grant', 'Grant code', 'not_paid', 's'), ('k_card', 'Card code', 'not_paid', 's'), ('k_pkg', 'Package code', 'not_paid', 's'),
  ('k_pkg_card', 'Package code, card', 'not_paid', 's'), ('k_wrong', 'Wrong', 'not_paid', 's'), ('k_run', 'Running', 'not_paid', 's'),
  ('k_free', 'Free by hand', NULL, NULL), ('k_other', 'Other', 'not_paid', 's'), ('k_debt', 'Debt', NULL, NULL);
INSERT INTO public.package_codes (code, kind, package_id, grant_usd, validity_days, price_usd, email_domain, email_exact, invoice_ref, expires_at, created_by, note) VALUES
  ('G-100', 'grant', NULL, 100, 14, 0, 'flowvex.lv', NULL, NULL, now() + interval '30 days', 'borce@sellton.ai', 'Two weeks'),
  ('G-RUN', 'grant', NULL, 100, 14, 0, NULL, 'a@run.io', NULL, now() + interval '30 days', 'borce@sellton.ai', NULL),
  ('G-FREE', 'grant', NULL, 100, 14, 0, NULL, 'a@free.io', NULL, now() + interval '30 days', 'borce@sellton.ai', NULL),
  ('C-01', 'card_only', NULL, NULL, NULL, 0, NULL, 'a@card.io', NULL, now() + interval '30 days', 'borce@sellton.ai', NULL),
  ('C-02', 'card_only', NULL, NULL, NULL, 0, NULL, 'a@card.io', NULL, now() + interval '30 days', 'borce@sellton.ai', NULL),
  ('P-TEAM', 'package', 'team', NULL, NULL, 4000, 'pkg.io', NULL, 'INV-1', now() + interval '30 days', 'borce@sellton.ai', NULL),
  ('P-CARD', 'package', 'solo', NULL, NULL, 500, 'pkg2.io', NULL, 'INV-2', now() + interval '30 days', 'borce@sellton.ai', NULL),
  ('P-RUN', 'package', NULL, 700, 60, 900, 'run.io', NULL, 'INV-3', now() + interval '30 days', 'borce@sellton.ai', NULL),
  ('P-DEBT', 'package', 'solo', NULL, NULL, 500, 'debt.io', NULL, 'INV-4', now() + interval '30 days', 'borce@sellton.ai', NULL),
  ('G-OLD', 'grant', NULL, 5, 5, 0, 'wrong.io', NULL, NULL, now() - interval '1 day', 'borce@sellton.ai', NULL);
DO $$
DECLARE r jsonb; o record;
BEGIN
  BEGIN INSERT INTO public.package_codes (code, kind, price_usd, email_domain, expires_at, created_by) VALUES ('X-11', 'grant', 0, 'a.io', now(), 's');
    RAISE EXCEPTION 'contract: D8 a grant code with no amount'; EXCEPTION WHEN check_violation THEN NULL; END;
  BEGIN INSERT INTO public.package_codes (code, kind, grant_usd, validity_days, price_usd, email_domain, expires_at, created_by) VALUES ('X-22', 'card_only', 5, 5, 0, 'a.io', now(), 's');
    RAISE EXCEPTION 'contract: D8 a card-only code with an amount'; EXCEPTION WHEN check_violation THEN NULL; END;
  BEGIN INSERT INTO public.package_codes (code, package_id, price_usd, email_domain, expires_at, created_by) VALUES ('X-33', 'solo', 500, 'a.io', now(), 's');
    RAISE EXCEPTION 'contract: D8 a package code with no invoice'; EXCEPTION WHEN check_violation THEN NULL; END;

  r := public.redeem_package_code('g-100', 'k_wrong', 'x@gmail.com', 'u');
  PERFORM contract_fixture.check(r = '{"ok": false, "reason": "email_mismatch"}'::jsonb, 'D8 wrong email: ' || r::text);
  r := public.redeem_package_code(' g-100 ', 'k_grant', 'Toms@FlowVex.lv', 'u');
  PERFORM contract_fixture.check((r->>'ok')::boolean AND r->>'kind' = 'grant' AND NOT (r->>'blocked')::boolean
    AND (r->>'grant_usd')::numeric = 100 AND r->>'validity_days' = '14' AND r->>'expires_at' IS NOT NULL, 'D8 grant code: ' || r::text);
  SELECT * INTO o FROM public.organization WHERE id = 'k_grant';
  PERFORM contract_fixture.check(contract_fixture.is_open('k_grant') AND o.activation_paid_at IS NULL AND o.payment_lock = 'grant_ended', 'D8 open at once, not activated');
  PERFORM contract_fixture.check((SELECT count(*) = 0 FROM public.activation_fees WHERE organization_id = 'k_grant')
    AND (SELECT count(*) = 0 FROM public.cs_recommendations WHERE organization_id = 'k_grant'), 'D8 no fee row, nothing to approve');
  r := public.redeem_package_code('G-100', 'k_grant', 'toms@flowvex.lv', 'u');
  PERFORM contract_fixture.check((r->>'already_redeemed')::boolean AND NOT (r->>'blocked')::boolean, 'D8 retried: ' || r::text);
  r := public.redeem_package_code('G-100', 'k_other', 'b@flowvex.lv', 'u');
  PERFORM contract_fixture.check(r->>'reason' = 'used', 'D8 one use');
  r := public.redeem_package_code('G-OLD', 'k_wrong', 'a@wrong.io', 'u');
  PERFORM contract_fixture.check(r->>'reason' = 'expired', 'D8 expired');

  PERFORM public.start_workspace_grant('k_run', 10, 5, 'x', 'a', NULL, true);
  r := public.redeem_package_code('G-RUN', 'k_run', 'a@run.io', 'u');
  PERFORM contract_fixture.check(r->>'reason' = 'already_activated_with_grant'
    AND (SELECT redeemed_at IS NULL FROM public.package_codes WHERE code = 'G-RUN'), 'D8 a Grant is running: ' || r::text);
  UPDATE public.organization SET work_access_mode = 'force_allow', work_access_reason = 'Client' WHERE id = 'k_free';
  r := public.redeem_package_code('G-FREE', 'k_free', 'a@free.io', 'u');
  PERFORM contract_fixture.check(r->>'reason' = 'already_open' AND (SELECT work_access_reason = 'Client' FROM public.organization WHERE id = 'k_free'), 'D8 free by hand: ' || r::text);

  r := public.redeem_package_code('C-01', 'k_card', 'a@card.io', 'u');
  PERFORM contract_fixture.check((r->>'ok')::boolean AND r->>'kind' = 'card_only' AND (r->>'blocked')::boolean, 'D8 card only: ' || r::text);
  PERFORM contract_fixture.check(NOT contract_fixture.is_open('k_card') AND contract_fixture.lock_of('k_card') = 'card_required'
    AND (SELECT activation_paid_at IS NOT NULL FROM public.organization WHERE id = 'k_card')
    AND (SELECT count(*) = 0 FROM public.workspace_allowances WHERE organization_id = 'k_card'), 'D8 card only: locked, no usage');
  r := public.redeem_package_code('C-02', 'k_card', 'a@card.io', 'u');
  PERFORM contract_fixture.check(r->>'reason' = 'already_activated', 'D8 card only twice: ' || r::text);
  PERFORM contract_fixture.add_card('k_card'); PERFORM public.payment_lock_card_added('k_card');
  PERFORM contract_fixture.check(contract_fixture.is_open('k_card'), 'D8 card only, then the card');

  r := public.redeem_package_code('P-TEAM', 'k_pkg', 'a@pkg.io', 'u');
  PERFORM contract_fixture.check((r->>'ok')::boolean AND r->>'kind' = 'package' AND NOT (r->>'blocked')::boolean AND (r->>'grant_usd')::numeric = 2000, 'D8 package: ' || r::text);
  PERFORM contract_fixture.check(contract_fixture.is_open('k_pkg') AND contract_fixture.lock_of('k_pkg') = 'card_required'
    AND (SELECT kind = 'prepaid' AND reason = 'Usage grant: Team · INV-1' AND invoiced AND on_end = 'continue_billed' AND approved_by = 'borce@sellton.ai'
           FROM public.workspace_allowances WHERE organization_id = 'k_pkg')
    AND (SELECT invoiced_price_cents = 400000 AND amount_paid_cents = 0 FROM public.activation_fees WHERE organization_id = 'k_pkg')
    AND (SELECT activation_paid_at IS NOT NULL FROM public.organization WHERE id = 'k_pkg'), 'D8 package opens at once');
  PERFORM contract_fixture.pass_time('k_pkg');
  PERFORM contract_fixture.check(NOT contract_fixture.is_open('k_pkg'), 'D8 a package with no card locks at its end, whatever auto charge says');
  PERFORM contract_fixture.add_card('k_pkg_card');
  r := public.redeem_package_code('P-CARD', 'k_pkg_card', 'a@pkg2.io', 'u');
  PERFORM contract_fixture.check(contract_fixture.is_open('k_pkg_card') AND contract_fixture.lock_of('k_pkg_card') = '-'
    AND (SELECT work_access_mode = 'auto' FROM public.organization WHERE id = 'k_pkg_card'), 'D8 package with a card works on auto');
  r := public.redeem_package_code('P-RUN', 'k_run', 'a@run.io', 'u');
  PERFORM contract_fixture.check((r->>'ok')::boolean AND r->>'ended_allowance_id' IS NOT NULL
    AND (SELECT count(*) = 1 FROM public.workspace_allowances WHERE organization_id = 'k_run' AND status = 'active' AND amount_usd = 700), 'D8 a paid deal replaces a running Grant: ' || r::text);
  UPDATE public.organization SET dispatch_suspended = true, dispatch_suspended_reason = 'payment_failed' WHERE id = 'k_debt';
  r := public.redeem_package_code('P-DEBT', 'k_debt', 'a@debt.io', 'u');
  PERFORM contract_fixture.check(r->>'reason' = 'payment_failed', 'D8 a failed payment is not opened by a code');
END $$;

-- D9. A purchase ----------------------------------------------------------------------------------------
INSERT INTO public.organization (id, name, payment_lock, payment_lock_by) VALUES
  ('b_new', 'New', 'not_paid', 's'), ('b_ended', 'Ended grant', 'grant_ended', 's'), ('b_run', 'Running', 'not_paid', 's'),
  ('b_block', 'Old block', NULL, NULL), ('b_staff', 'Staff block', NULL, NULL), ('b_short', 'Short', 'not_paid', 's'), ('b_good', 'Goodwill', NULL, NULL);
DO $$
DECLARE r jsonb;
BEGIN
  r := public.activate_package_checkout('cs_b1', 'b_new', 'solo', 50000, 'usd', 'pi_b1', 'u');
  PERFORM contract_fixture.check(r->>'status' = 'activated' AND contract_fixture.is_open('b_new') AND contract_fixture.lock_of('b_new') = '-', 'D9 new');
  r := public.activate_package_checkout('cs_b2', 'b_ended', 'solo', 50000, 'usd', 'pi_b2', 'u');
  PERFORM contract_fixture.check(r->>'status' = 'activated' AND contract_fixture.is_open('b_ended'), 'D9 after a Grant ended');
  PERFORM public.start_workspace_grant('b_run', 10, 5, 'x', 'a', NULL, true);
  r := public.activate_package_checkout('cs_b3', 'b_run', 'solo', 50000, 'usd', 'pi_b3', 'u');
  PERFORM contract_fixture.check(r->>'status' = 'activated' AND r->>'ended_allowance_id' IS NOT NULL AND contract_fixture.is_open('b_run')
    AND (SELECT work_access_mode = 'auto' AND payment_lock IS NULL FROM public.organization WHERE id = 'b_run'), 'D9 during a Grant: ' || r::text);
  UPDATE public.organization SET work_access_mode = 'force_block', work_access_reason = 'Allowance expired: x', fees_paused_at = now(),
    dispatch_suspended = true, dispatch_suspended_reason = 'backoffice_manual_block' WHERE id = 'b_block';
  r := public.activate_package_checkout('cs_b4', 'b_block', 'solo', 50000, 'usd', 'pi_b4', 'u');
  PERFORM contract_fixture.check(r->>'status' = 'activated' AND contract_fixture.is_open('b_block')
    AND (SELECT fees_paused_at IS NULL FROM public.organization WHERE id = 'b_block'), 'D9 after an old budget');
  UPDATE public.organization SET work_access_mode = 'force_block', work_access_reason = 'Debt', dispatch_suspended = true,
    dispatch_suspended_reason = 'backoffice_manual_block' WHERE id = 'b_staff';
  PERFORM public.activate_package_checkout('cs_b5', 'b_staff', 'solo', 50000, 'usd', 'pi_b5', 'u');
  PERFORM contract_fixture.check(NOT contract_fixture.is_open('b_staff'), 'D9 a block by staff stays');
  r := public.activate_package_checkout('cs_b6', 'b_short', 'solo', 100, 'usd', 'pi_b6', 'u');
  PERFORM contract_fixture.check(r->>'status' = 'amount_mismatch', 'D9 too little paid');
  INSERT INTO public.workspace_allowances (organization_id, kind, amount_usd, expires_at, reason, set_by, approved_by, approved_at, status, on_end)
  VALUES ('b_good', 'goodwill', 25, now() + interval '30 days', 'Usage grant: sorry', 's', 's', now(), 'active', 'continue_billed');
  r := public.activate_package_checkout('cs_b7', 'b_good', 'solo', 50000, 'usd', 'pi_b7', 'u');
  PERFORM contract_fixture.check(r->>'status' = 'activated', 'D9 goodwill does not stop a purchase: ' || r::text);
  UPDATE public.organization SET payment_lock = 'card_required' WHERE id = 'b_new';
  r := public.activate_package_checkout('cs_b1', 'b_new', 'solo', 50000, 'usd', 'pi_b1', 'u');
  PERFORM contract_fixture.check(r->>'status' = 'already_done' AND contract_fixture.lock_of('b_new') = 'card_required', 'D9 a retry opens nothing');
END $$;

-- D10, D11. STAGEFREE100, lock by staff -------------------------------------------------------------------
INSERT INTO public.discount_codes (code) VALUES ('STAGEFREE100');
INSERT INTO public.organization (id, name, payment_lock, payment_lock_by) VALUES
  ('s_new', 'New', 'not_paid', 's'), ('s_run', 'Running', 'not_paid', 's'), ('s_debt', 'Debt', NULL, NULL), ('s_card', 'Card', 'not_paid', 's'),
  ('l_open', 'Open', NULL, NULL), ('l_trail', 'Trail', NULL, NULL), ('l_act', 'Activated', NULL, NULL), ('l_card', 'Card', NULL, NULL), ('l_grant', 'Grant', NULL, NULL);
DO $$
DECLARE r jsonb;
BEGIN
  r := public.activate_with_discount_code('s_new', 'STAGEFREE100', 'u', 150000);
  PERFORM contract_fixture.check(r->>'status' = 'activated' AND NOT contract_fixture.is_open('s_new') AND contract_fixture.lock_of('s_new') = 'card_required'
    AND (SELECT dispatch_suspended_reason = 'card_required' FROM public.organization WHERE id = 's_new'), 'D10 locked until a card');
  PERFORM contract_fixture.check((SELECT source = 'discount_code' AND discount_code = 'STAGEFREE100' AND amount_discounted_cents = 150000
    FROM public.activation_fees WHERE organization_id = 's_new'), 'D10 the fee row');
  PERFORM contract_fixture.check((public.activate_with_discount_code('s_new', 'STAGEFREE100', 'u', 1))->>'status' = 'already_activated', 'D10 once');
  PERFORM public.start_workspace_grant('s_run', 10, 5, 'x', 'a', NULL, true);
  r := public.activate_with_discount_code('s_run', 'STAGEFREE100', 'u', 1);
  PERFORM contract_fixture.check(r->>'status' = 'activated' AND contract_fixture.is_open('s_run')
    AND (SELECT NOT dispatch_suspended FROM public.organization WHERE id = 's_run'), 'D10 a running Grant goes on');
  UPDATE public.organization SET dispatch_suspended = true, dispatch_suspended_reason = 'payment_failed' WHERE id = 's_debt';
  PERFORM public.activate_with_discount_code('s_debt', 'STAGEFREE100', 'u', 1);
  PERFORM contract_fixture.check((SELECT dispatch_suspended_reason = 'payment_failed' FROM public.organization WHERE id = 's_debt'), 'D10 another block keeps its reason');
  PERFORM contract_fixture.add_card('s_card');
  PERFORM public.activate_with_discount_code('s_card', 'STAGEFREE100', 'u', 1);
  PERFORM contract_fixture.check(contract_fixture.is_open('s_card'), 'D10 a card on file opens');

  r := public.lock_unpaid_workspace('l_open', 'b');
  PERFORM contract_fixture.check(r->>'payment_lock' = 'not_paid'
    AND NOT contract_fixture.is_open('l_open'), 'D11 locked');
  PERFORM contract_fixture.check((public.lock_unpaid_workspace('l_open', 'b'))->>'status' = 'already_locked', 'D11 twice');
  UPDATE public.organization SET work_access_mode = 'force_allow', work_access_reason = 'Trail', work_access_until = now() + interval '9 days' WHERE id = 'l_trail';
  r := public.lock_unpaid_workspace('l_trail', 'b');
  PERFORM contract_fixture.check(r->>'status' = 'locked'
    AND NOT contract_fixture.is_open('l_trail'), 'D11 an override goes');
  UPDATE public.organization SET activation_paid_at = now() WHERE id = 'l_act';
  PERFORM contract_fixture.check((public.lock_unpaid_workspace('l_act', 'b'))->>'payment_lock' = 'card_required', 'D11 activated: a card opens it');
  PERFORM contract_fixture.add_card('l_card');
  r := public.lock_unpaid_workspace('l_card', 'b');
  PERFORM contract_fixture.check(r->>'status' = 'card_on_file'
    AND contract_fixture.is_open('l_card'), 'D11 never one with a card');
  PERFORM public.start_workspace_grant('l_grant', 10, 5, 'x', 'a', NULL, true);
  PERFORM contract_fixture.check((public.lock_unpaid_workspace('l_grant', 'b'))->>'status' = 'grant_running', 'D11 never during a Grant');
END $$;

-- D12. The review's cases ---------------------------------------------------------------------------------
INSERT INTO public.organization (id, name) VALUES ('org_3MpXT6SkEF3nL5lF6mbDOhb9vQH', 'Two step');
DO $$
BEGIN
  PERFORM contract_fixture.check(contract_fixture.lock_of('org_3MpXT6SkEF3nL5lF6mbDOhb9vQH') = 'not_paid', 'D12 locked');
  BEGIN
    SET LOCAL ROLE anon;
    UPDATE public.organization SET signup_source = 'mobile' WHERE id = 'org_3MpXT6SkEF3nL5lF6mbDOhb9vQH';
    RAISE EXCEPTION 'contract: D12 a browser set signup_source';
  EXCEPTION WHEN insufficient_privilege THEN NULL; END;
  RESET ROLE;
  BEGIN
    SET LOCAL ROLE anon;
    INSERT INTO public.organization (id, name, signup_source) VALUES ('org_3MpXT6SkEF3nL5lF6mbDOhb9vQI', 'x', 'mobile');
    RAISE EXCEPTION 'contract: D12 a browser inserted a phone workspace';
  EXCEPTION WHEN insufficient_privilege THEN NULL; END;
  RESET ROLE;
  SET LOCAL ROLE anon;
  INSERT INTO public.organization (id, name, payment_lock) VALUES ('org_3MpXT6SkEF3nL5lF6mbDOhb9vQJ', 'x', 'card_required');
  RESET ROLE;
  PERFORM contract_fixture.check(contract_fixture.lock_of('org_3MpXT6SkEF3nL5lF6mbDOhb9vQJ') = 'not_paid', 'D12 a browser cannot pick its lock');
END $$;

INSERT INTO public.organization (id, name, payment_lock, payment_lock_by) VALUES
  ('v_old', 'Old budget', NULL, NULL), ('v_card', 'Card at start', NULL, NULL), ('v_late', 'Late job', 'not_paid', 's'),
  ('v_ext', 'Extend race', 'not_paid', 's'), ('v_freed', 'Freed', 'not_paid', 's'), ('v_removed', 'Card removed', NULL, NULL),
  ('v_buy', 'Removed then bought', NULL, NULL), ('v_exist', 'Existing', NULL, NULL), ('v_phone', 'Phone', NULL, NULL),
  ('v_billed', 'Billed before', NULL, NULL), ('v_admin', 'Admin block', NULL, NULL), ('v_activated', 'Activated, not_paid', 'not_paid', 's'),
  ('v_bill', 'Billing start', 'not_paid', 's'), ('v_susp', 'Suspended card', NULL, NULL);
INSERT INTO public.package_codes (code, kind, package_id, grant_usd, validity_days, price_usd, email_domain, invoice_ref, expires_at, created_by) VALUES
  ('G-LATE', 'grant', NULL, 10, 5, 0, 'late.io', NULL, now() + interval '3 days', 's'),
  ('P-REM', 'package', 'solo', NULL, NULL, 500, 'rem.io', 'INV-9', now() + interval '3 days', 's'),
  ('P-ADM', 'package', 'solo', NULL, NULL, 500, 'adm.io', 'INV-8', now() + interval '3 days', 's');
DO $$
DECLARE r jsonb; v uuid; d timestamptz;
BEGIN
  -- 2: a Grant over an ended budget, then a card: open.
  UPDATE public.organization SET work_access_mode = 'force_block', work_access_reason = 'Allowance spent: x',
    dispatch_suspended = true, dispatch_suspended_reason = 'backoffice_manual_block' WHERE id = 'v_old';
  PERFORM public.start_workspace_grant('v_old', 5, 5, 'x', 'a', NULL, true);
  PERFORM contract_fixture.add_card('v_old'); PERFORM public.payment_lock_card_added('v_old');
  SELECT id INTO v FROM public.workspace_allowances WHERE organization_id = 'v_old' AND status = 'active';
  PERFORM public.end_workspace_grant(v, 'spent', 'job', 5);
  PERFORM contract_fixture.check(contract_fixture.is_open('v_old'), 'D12 an old budget leaves no stop');

  -- 3 and 8: a card at the start: limit and auto charge stay, the end activates.
  PERFORM contract_fixture.add_card('v_card');
  UPDATE public.billing_customers SET monthly_spend_limit = 300, auto_charge_enabled = false WHERE organization_id = 'v_card';
  PERFORM public.start_workspace_grant('v_card', 5, 5, 'x', 'a', NULL, true);
  SELECT id INTO v FROM public.workspace_allowances WHERE organization_id = 'v_card' AND status = 'active';
  PERFORM public.end_workspace_grant(v, 'spent', 'job', 5);
  PERFORM contract_fixture.check((SELECT monthly_spend_limit = 300 AND NOT auto_charge_enabled FROM public.billing_customers WHERE organization_id = 'v_card')
    AND (SELECT activation_paid_at IS NOT NULL AND payment_lock IS NULL FROM public.organization WHERE id = 'v_card'), 'D12 a card at the start');

  -- 5: the date passed, the job is late: a new code and a lock both work.
  PERFORM public.start_workspace_grant('v_late', 5, 5, 'x', 'a', NULL, true);
  PERFORM contract_fixture.pass_time('v_late');
  r := public.redeem_package_code('G-LATE', 'v_late', 'a@late.io', 'u');
  PERFORM contract_fixture.check((r->>'ok')::boolean AND contract_fixture.is_open('v_late'), 'D12 a new code before the job: ' || r::text);
  PERFORM contract_fixture.pass_time('v_late');
  r := public.lock_unpaid_workspace('v_late', 'b');
  PERFORM contract_fixture.check(r->>'status' = 'already_locked', 'D12 a past Grant does not count as running: ' || r::text);

  -- 6: an extension between the job's read and its end.
  PERFORM public.start_workspace_grant('v_ext', 5, 5, 'x', 'a', NULL, true);
  SELECT id, expires_at INTO v, d FROM public.workspace_allowances WHERE organization_id = 'v_ext' AND status = 'active';
  PERFORM public.extend_workspace_grant(v, 100, 0, 'b');
  r := public.end_workspace_grant(v, 'spent', 'job', 5, 5, d);
  PERFORM contract_fixture.check(r->>'status' = 'not_running' AND contract_fixture.is_open('v_ext'), 'D12 a stale end: ' || r::text);
  r := public.end_workspace_grant(v, 'spent', 'job', 105, 105, d);
  PERFORM contract_fixture.check(r->>'status' = 'ended', 'D12 a current end: ' || r::text);

  -- 7: freed by staff (activated, unlocked) during the Grant: its end locks nothing.
  PERFORM public.start_workspace_grant('v_freed', 5, 5, 'x', 'a', NULL, true);
  UPDATE public.organization SET activation_paid_at = now(), payment_lock = NULL WHERE id = 'v_freed';
  SELECT id INTO v FROM public.workspace_allowances WHERE organization_id = 'v_freed' AND status = 'active';
  r := public.end_workspace_grant(v, 'ended', 'b');
  PERFORM contract_fixture.check(NOT (r->>'locked')::boolean AND contract_fixture.is_open('v_freed'), 'D12 freed stays free');

  -- 10: card_removed, then a paid deal, and a purchase.
  UPDATE public.organization SET activation_paid_at = now(), dispatch_suspended = true, dispatch_suspended_reason = 'card_removed',
    fees_paused_at = now() WHERE id IN ('v_removed', 'v_buy');
  r := public.redeem_package_code('P-REM', 'v_removed', 'a@rem.io', 'u');
  PERFORM contract_fixture.check((r->>'ok')::boolean AND contract_fixture.is_open('v_removed')
    AND (SELECT NOT dispatch_suspended AND fees_paused_at IS NULL FROM public.organization WHERE id = 'v_removed'), 'D12 a paid deal after a removed card: ' || r::text);
  PERFORM public.activate_package_checkout('cs_v', 'v_buy', 'solo', 50000, 'usd', 'pi_v', 'u');
  PERFORM contract_fixture.check(contract_fixture.is_open('v_buy'), 'D12 a purchase after a removed card');

  -- 4: who can be locked.
  UPDATE public.organization SET billing_cohort = 'existing' WHERE id = 'v_exist';
  UPDATE public.organization SET signup_source = 'mobile' WHERE id = 'v_phone';
  INSERT INTO public.billing_customers (organization_id, billing_started_at) VALUES ('v_billed', now() - interval '90 days');
  PERFORM contract_fixture.check((public.lock_unpaid_workspace('v_exist', 'b'))->>'status' = 'paying'
    AND (public.lock_unpaid_workspace('v_phone', 'b'))->>'payment_lock' = 'not_paid'
    AND (public.lock_unpaid_workspace('v_billed', 'b'))->>'payment_lock' = 'card_required', 'D12 who can be locked');

  -- 22: staff's block refuses every code.
  UPDATE public.organization SET work_access_mode = 'force_block', work_access_reason = 'Debt' WHERE id = 'v_admin';
  r := public.redeem_package_code('P-ADM', 'v_admin', 'a@adm.io', 'u');
  PERFORM contract_fixture.check(r->>'reason' = 'blocked_by_admin' AND (SELECT redeemed_at IS NULL FROM public.package_codes WHERE code = 'P-ADM'), 'D12 blocked by staff: ' || r::text);

  -- 17: activated but still not_paid: a card opens it.
  UPDATE public.organization SET activation_paid_at = now() WHERE id = 'v_activated';
  PERFORM contract_fixture.add_card('v_activated');
  r := public.payment_lock_card_added('v_activated');
  PERFORM contract_fixture.check((r->>'cleared')::boolean AND contract_fixture.is_open('v_activated'), 'D12 no dead end');

  -- 15: card added and removed during the Grant: billing starts again only at the next card.
  PERFORM public.start_workspace_grant('v_bill', 5, 5, 'x', 'a', NULL, true);
  PERFORM contract_fixture.add_card('v_bill'); PERFORM public.payment_lock_card_added('v_bill');
  UPDATE public.billing_customers SET billing_started_at = now() WHERE organization_id = 'v_bill';
  UPDATE public.billing_customers SET stripe_payment_method_id = NULL, card_last4 = NULL WHERE organization_id = 'v_bill';
  PERFORM public.payment_lock_card_removed('v_bill');
  PERFORM contract_fixture.check((SELECT billing_started_at IS NULL FROM public.billing_customers WHERE organization_id = 'v_bill'), 'D12 the billing start goes with the card');

  -- 21: a suspended customer with a card gets no Grant.
  PERFORM contract_fixture.add_card('v_susp');
  UPDATE public.billing_customers SET status = 'suspended' WHERE organization_id = 'v_susp';
  PERFORM contract_fixture.check((public.start_workspace_grant('v_susp', 5, 5, 'x', 'a', NULL, true))->>'status' = 'payment_failed', 'D12 suspended');

  -- A refund of a package after it opened the workspace: the grant ends, as 454, nothing locks or unlocks.
  r := public.end_package_grant_for_payment('pi_v', 'refund', 50000, 50000);
  PERFORM contract_fixture.check(r->>'status' = 'ended', 'D12 refund: ' || r::text);
END $$;

-- D13. Phone sign-ups -------------------------------------------------------------------------------------
INSERT INTO public.organization (id, name, signup_source, payment_lock, payment_lock_by) VALUES
  ('p_code', 'P code', 'mobile', 'not_paid', 's'), ('p_hand', 'P hand', 'mobile', 'not_paid', 's'), ('p_buy', 'P buy', 'mobile', 'not_paid', 's'),
  ('p_card', 'P card', 'mobile', 'not_paid', 's'), ('p_web', 'Web', 'web', 'not_paid', 's');
INSERT INTO public.org_seats (organization_id, clerk_user_id, clerk_membership_id, seat_kind, seat_kind_changed_at) VALUES
  ('p_code', 'u1', 'm1', 'phone', NULL), ('p_code', 'u2', 'm2', 'phone', NULL), ('p_hand', 'u3', 'm3', 'phone', NULL),
  ('p_hand', 'u4', 'm4', 'phone', now()), ('p_buy', 'u5', 'm5', 'web', NULL), ('p_web', 'u6', 'm6', 'web', NULL);
INSERT INTO public.package_codes (code, kind, grant_usd, validity_days, price_usd, email_domain, expires_at, created_by)
VALUES ('G-PHONE', 'grant', 10, 5, 0, 'phone.io', now() + interval '3 days', 's'), ('G-WEB', 'grant', 10, 5, 0, 'web.io', now() + interval '3 days', 's');
DO $$
DECLARE r jsonb;
BEGIN
  r := public.redeem_package_code('G-PHONE', 'p_code', 'a@phone.io', 'u1');
  PERFORM contract_fixture.check((r->>'ok')::boolean
    AND (SELECT seat_kind = 'web' AND seat_kind_changed_at IS NOT NULL AND seat_kind_changed_by = 'system:package_code' FROM public.org_seats WHERE clerk_user_id = 'u1')
    AND (SELECT seat_kind = 'phone' FROM public.org_seats WHERE clerk_user_id = 'u2'), 'D13 a code gives its person a web seat: ' || r::text);
  PERFORM public.start_workspace_grant('p_hand', 10, 5, 'x', 'borce@sellton.ai', NULL, true);
  PERFORM contract_fixture.check((SELECT seat_kind = 'web' FROM public.org_seats WHERE clerk_user_id = 'u3')
    AND (SELECT seat_kind = 'phone' FROM public.org_seats WHERE clerk_user_id = 'u4'), 'D13 by hand: seats nobody decided');
  PERFORM public.activate_package_checkout('cs_p', 'p_buy', 'solo', 50000, 'usd', 'pi_p', 'u5');
  PERFORM contract_fixture.check((SELECT seat_kind_changed_at IS NOT NULL FROM public.org_seats WHERE clerk_user_id = 'u5') AND contract_fixture.is_open('p_buy'), 'D13 a package');
  -- The phone plan's own card opens no web.
  PERFORM contract_fixture.add_card('p_card'); PERFORM public.payment_lock_card_added('p_card');
  PERFORM contract_fixture.check(contract_fixture.lock_of('p_card') = 'not_paid', 'D13 a card for the phone plan opens no web');
  PERFORM public.redeem_package_code('G-WEB', 'p_web', 'a@web.io', 'u6');
  PERFORM contract_fixture.check((SELECT seat_kind_changed_at IS NULL FROM public.org_seats WHERE clerk_user_id = 'u6'), 'D13 a web workspace keeps its seats');
END $$;

-- D14. Free (532) -----------------------------------------------------------------------------------------
INSERT INTO public.organization (id, name) VALUES ('org_532xxxxxxxxxxxxxxxxxxxxxA', 'Ours'), ('org_532xxxxxxxxxxxxxxxxxxxxxB', 'Customer'),
  ('org_532xxxxxxxxxxxxxxxxxxxxxC', 'Ours, IMA');
INSERT INTO public.organization (id, name) VALUES ('f_card', 'Free with card'), ('f_none', 'Free no card'), ('f_grant', 'Grant');
DO $$
DECLARE r jsonb;
BEGIN
  r := public.free_new_workspace_if_staff('org_532xxxxxxxxxxxxxxxxxxxxxA', ' Borce@Sellton.ai ');
  PERFORM contract_fixture.check((r->>'freed')::boolean AND contract_fixture.is_open('org_532xxxxxxxxxxxxxxxxxxxxxA')
    AND (SELECT work_access_reason = 'Free: created by borce@sellton.ai' AND work_access_until IS NULL FROM public.organization WHERE id = 'org_532xxxxxxxxxxxxxxxxxxxxxA')
    AND (SELECT NOT auto_charge_enabled FROM public.billing_customers WHERE organization_id = 'org_532xxxxxxxxxxxxxxxxxxxxxA'), 'D14 ours opens as Free: ' || r::text);
  r := public.free_new_workspace_if_staff('org_532xxxxxxxxxxxxxxxxxxxxxC', 'nasko@internationalmarketingagency.com');
  PERFORM contract_fixture.check((r->>'freed')::boolean, 'D14 IMA too');
  r := public.free_new_workspace_if_staff('org_532xxxxxxxxxxxxxxxxxxxxxB', 'toms@flowvex.lv');
  PERFORM contract_fixture.check(NOT (r->>'freed')::boolean AND NOT contract_fixture.is_open('org_532xxxxxxxxxxxxxxxxxxxxxB'), 'D14 a customer stays locked');
  r := public.free_new_workspace_if_staff('org_532xxxxxxxxxxxxxxxxxxxxxB', 'evil@notsellton.ai');
  PERFORM contract_fixture.check(NOT (r->>'freed')::boolean, 'D14 only the exact domain');
  UPDATE public.organization SET payment_lock = 'grant_ended', payment_lock_by = 'x' WHERE id = 'org_532xxxxxxxxxxxxxxxxxxxxxB';
  r := public.free_new_workspace_if_staff('org_532xxxxxxxxxxxxxxxxxxxxxB', 'a@sellton.ai');
  PERFORM contract_fixture.check(NOT (r->>'freed')::boolean, 'D14 only a workspace the sign-up just locked');

  -- Free with a card: never billed, also when the card turns auto charge on.
  PERFORM contract_fixture.add_card('f_card');
  r := public.set_workspace_free('f_card', 'partner', 'borce@sellton.ai');
  UPDATE public.billing_customers SET auto_charge_enabled = true WHERE organization_id = 'f_card';
  PERFORM contract_fixture.check(r->>'status' = 'free' AND (SELECT NOT auto_charge_enabled FROM public.billing_customers WHERE organization_id = 'f_card'), 'D14 Free stays unbilled');
  r := public.end_workspace_free('f_card', 'borce@sellton.ai');
  PERFORM contract_fixture.check(r->>'status' = 'paying' AND contract_fixture.is_open('f_card')
    AND (SELECT auto_charge_enabled FROM public.billing_customers WHERE organization_id = 'f_card'), 'D14 end Free with a card: billed from now');
  PERFORM public.set_workspace_free('f_none', 'ours', 'b');
  r := public.end_workspace_free('f_none', 'b');
  PERFORM contract_fixture.check(r->>'payment_lock' = 'not_paid' AND NOT contract_fixture.is_open('f_none'), 'D14 end Free without a card: locked');
  PERFORM contract_fixture.check((public.end_workspace_free('f_none', 'b'))->>'status' = 'not_free', 'D14 not free any more');
  PERFORM public.start_workspace_grant('f_grant', 5, 5, 'x', 'a', NULL, true);
  PERFORM contract_fixture.check((public.set_workspace_free('f_grant', 'x', 'b'))->>'status' = 'grant_running'
    AND (public.set_workspace_free('f_none', ' ', 'b'))->>'status' = 'invalid_request', 'D14 refusals');
  PERFORM contract_fixture.check(NOT has_table_privilege('anon', 'public.free_signup_domains', 'SELECT')
    AND NOT has_function_privilege('authenticated', 'public.set_workspace_free(text, text, text)', 'EXECUTE'), 'D14 server only');
END $$;
