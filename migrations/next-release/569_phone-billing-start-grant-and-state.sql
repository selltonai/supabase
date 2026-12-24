-- ============================================================
-- Migration: 569_phone-billing-start-grant-and-state (stage: next-release/569; renumber at promotion if 569 is taken)
-- Date:      2026-12-18
-- Ticket:    Phone billing Z1 to Z5 (PLAN_PHONE_BILLING_Z1_Z5_2026_12_18.md, confirmed by Borce 18 Dec:
--            "D1 - 30 days. Build on defaults")
-- Purpose:   What the phone app needs on Sellton's side, on top of 530 to 532 (nothing of them changes):
--            1. phone_start_grants: one 5 USD start grant per person (Clerk user), kept when the workspace is deleted
--               (no key to organization, D2). start_phone_grant gives it through 530's start_workspace_grant, so it is
--               a plain Grant ('Grant: Phone start grant') that the back office's 15-minute job ends when spent.
--               The amount is billing_settings.phone_start_grant_usd (5.00; 0 turns the grant off); 30 days (D1).
--            2. phone_billing_state: the answer of Modal's GET /billing/mobile/state (Z1, D4), in one read.
--               A phone workspace still locked not_paid but with a card on file reads active (Z3, D3): its card pays
--               the phone plan. 530's payment_lock_card_added is NOT changed, so the web stays closed as 530 decided
--               ("a card for the phone plan opens no web", tests/payment-lock-contract.sql D13).
--            3. phone_billing_emails: one row per phone billing email (welcome, paused, payment_failed), for "once
--               per pause" and the resend limit (D6, D7), and the queue the back office sends from (Borce 18 Dec:
--               billing mail goes through the back office's SendGrid, not gmail-api). A row is claimed 'queued'
--               before the send and marked 'sent' after it. The back office's phone:billing-emails command (every
--               minute) sends the due list (claim, send, mark sent, release on failure) and the queued resends
--               (send, mark sent, or record the failure; it gives up after 5 attempts, status 'failed').
--               Workspaces paused before this migration get a 'baseline' row, so the first run tells nobody old news.
-- Projects:  selltonai-database/supabase (owner). selltonai calls start_phone_grant from the Clerk webhook;
--            selltonai-modal calls phone_billing_state (GET /billing/mobile/state) and phone_billing_email_claim
--            (POST /billing/mobile/resend queues the email; Modal sends no phone billing email).
--            backoffice: phone:billing-emails calls phone_billing_emails_due, phone_billing_email_claim,
--            phone_billing_email_release, phone_billing_emails_queued, phone_billing_email_sent and
--            phone_billing_email_failed (service role, as every back office read); the grant is a Grant it already
--            reads (cs:allowances sums usage with no app filter).
-- Contract:  Additive: two tables, one billing_settings row, nine functions. Service role only.
-- Depends:   379 (signup_source), 382 (billing_settings), 427 (workspace_allowances), 530, 531, 532.
-- Rollback:  rollback/569_phone-billing-start-grant-and-state.rollback.sql
-- ============================================================

SET LOCAL lock_timeout = '10s';

-- 1. Tables ---------------------------------------------------------------------------------------------

-- Once per person (D2): no key to organization, so the row outlives Delete my account.
CREATE TABLE IF NOT EXISTS public.phone_start_grants (
  clerk_user_id   text PRIMARY KEY CHECK (char_length(clerk_user_id) BETWEEN 1 AND 200),
  organization_id text NOT NULL,
  email           text,
  allowance_id    uuid,
  granted_at      timestamptz NOT NULL DEFAULT now()
);
CREATE INDEX IF NOT EXISTS idx_phone_start_grants_organization_id ON public.phone_start_grants (organization_id);
CREATE INDEX IF NOT EXISTS idx_phone_start_grants_email ON public.phone_start_grants (lower(email)) WHERE email IS NOT NULL;
ALTER TABLE public.phone_start_grants ENABLE ROW LEVEL SECURITY;
REVOKE ALL ON TABLE public.phone_start_grants FROM PUBLIC, anon, authenticated;
GRANT ALL ON TABLE public.phone_start_grants TO service_role;
COMMENT ON TABLE public.phone_start_grants IS
  '569: the phone start grant, once per person (Clerk user, or the same email after Delete my account). No key to organization on purpose.';

-- status: queued (claimed, not sent yet; next_attempt_at is when the queue may take it, a lease while a send runs),
-- sent, failed (given up after 5 attempts, or skipped for a reason in last_error, e.g. a bounced address).
CREATE TABLE IF NOT EXISTS public.phone_billing_emails (
  id                  uuid PRIMARY KEY DEFAULT gen_random_uuid(),
  organization_id     text NOT NULL REFERENCES public.organization (id) ON DELETE CASCADE,
  kind                text NOT NULL CHECK (kind IN ('welcome', 'paused', 'payment_failed')),
  pause_key           timestamptz,
  sent_by             text NOT NULL CHECK (sent_by IN ('cron', 'resend', 'baseline')),
  email               text,
  status              text NOT NULL DEFAULT 'queued' CHECK (status IN ('queued', 'sent', 'failed')),
  created_at          timestamptz NOT NULL DEFAULT now(),
  next_attempt_at     timestamptz,
  attempts            integer NOT NULL DEFAULT 0 CHECK (attempts >= 0),
  last_error          text,
  provider            text,
  provider_message_id text,
  sent_at             timestamptz
);
-- Once per workspace (welcome) and once per pause (paused, payment_failed); a resend is never counted here.
CREATE UNIQUE INDEX IF NOT EXISTS uq_phone_billing_emails_once
  ON public.phone_billing_emails (organization_id, kind, coalesce(pause_key, '-infinity'::timestamptz))
  WHERE sent_by <> 'resend';
CREATE INDEX IF NOT EXISTS idx_phone_billing_emails_org_created ON public.phone_billing_emails (organization_id, created_at);
CREATE INDEX IF NOT EXISTS idx_phone_billing_emails_queued
  ON public.phone_billing_emails (next_attempt_at NULLS FIRST, created_at) WHERE status = 'queued';
ALTER TABLE public.phone_billing_emails ENABLE ROW LEVEL SECURITY;
REVOKE ALL ON TABLE public.phone_billing_emails FROM PUBLIC, anon, authenticated;
GRANT ALL ON TABLE public.phone_billing_emails TO service_role;
COMMENT ON TABLE public.phone_billing_emails IS
  '569: each phone billing email (welcome, paused, payment_failed) by the back office''s cron, a resend queued by Modal, or a baseline row written by the migration; the queue the back office sends from (status queued, sent, failed). pause_key = the paused_at it was sent for.';

INSERT INTO public.billing_settings (key, value, unit, description) VALUES
  ('phone_start_grant_usd', 5.00, 'usd', 'Usage given once per person at a phone sign-up, for 30 days; 0 turns it off')
ON CONFLICT (key) DO NOTHING;

-- 2. Helpers --------------------------------------------------------------------------------------------

-- Where the phone billing emails go (D5): the billing email, else the creator's email of the start grant, else the
-- workspace's first admin.
CREATE OR REPLACE FUNCTION public.phone_billing_address(p_org_id text)
RETURNS text
LANGUAGE sql
STABLE
SECURITY DEFINER
SET search_path = public
AS $$
  SELECT coalesce(
    (SELECT nullif(btrim(billing_email), '') FROM public.billing_customers WHERE organization_id = p_org_id),
    (SELECT nullif(btrim(email), '') FROM public.phone_start_grants WHERE organization_id = p_org_id
      ORDER BY granted_at DESC LIMIT 1),
    (SELECT nullif(btrim(u.email), '') FROM public.user_organizations uo JOIN public."user" u ON u.id = uo.user_id
      WHERE uo.organization_id = p_org_id AND uo.role = 'org:admin' AND nullif(btrim(u.email), '') IS NOT NULL
      ORDER BY uo.joined_at NULLS LAST, uo.user_id LIMIT 1)
  );
$$;

-- The Z1 answer (D4), in this order: unknown workspace, a running allow (a Grant, Free, an admin allow), a failed
-- payment, grant_ended, not_paid or card_required (a phone workspace with a card on file reads active, D3), an admin
-- block, else active.
CREATE OR REPLACE FUNCTION public.phone_billing_state(p_org_id text)
RETURNS jsonb
LANGUAGE plpgsql
STABLE
SECURITY DEFINER
SET search_path = public
AS $$
DECLARE
  v_org public.organization%ROWTYPE;
  v_customer public.billing_customers%ROWTYPE;
  v_card boolean;
  v_running boolean;
  v_state text := 'active';
  v_reason text;
  v_paused_at timestamptz;
BEGIN
  IF p_org_id IS NULL THEN
    RETURN jsonb_build_object('state', 'active');
  END IF;
  SELECT * INTO v_org FROM public.organization WHERE id = p_org_id;
  IF NOT FOUND THEN
    RETURN jsonb_build_object('state', 'active');
  END IF;
  SELECT * INTO v_customer FROM public.billing_customers WHERE organization_id = p_org_id;
  v_card := public.workspace_card_on_file(p_org_id);
  v_running := v_org.work_access_mode IS DISTINCT FROM 'auto' AND v_org.work_access_mode IS NOT NULL
               AND (v_org.work_access_until IS NULL OR v_org.work_access_until > now());

  IF v_running AND v_org.work_access_mode = 'force_allow' THEN
    v_state := 'active';
  ELSIF (coalesce(v_org.dispatch_suspended, false) AND v_org.dispatch_suspended_reason = 'payment_failed')
        OR (v_card AND v_customer.status = 'suspended') THEN
    v_state := 'paused'; v_reason := 'payment_failed';
    v_paused_at := coalesce(CASE WHEN v_org.dispatch_suspended_reason = 'payment_failed' THEN v_org.dispatch_suspended_at END,
                            v_customer.failed_at, v_customer.updated_at);
  ELSIF v_org.payment_lock = 'grant_ended' THEN
    v_state := 'paused'; v_reason := 'grant_used'; v_paused_at := v_org.payment_locked_at;
  ELSIF v_org.payment_lock = 'not_paid' AND v_card AND v_org.signup_source = 'mobile' THEN
    v_state := 'active';
  ELSIF v_org.payment_lock IN ('not_paid', 'card_required') THEN
    v_state := 'paused'; v_reason := 'no_card'; v_paused_at := v_org.payment_locked_at;
  ELSIF v_running AND v_org.work_access_mode = 'force_block' THEN
    v_state := 'paused'; v_reason := NULL; v_paused_at := v_org.work_access_updated_at;
  END IF;

  RETURN jsonb_build_object(
    'state', v_state,
    'reason', v_reason,
    'has_card', v_card,
    'email', public.phone_billing_address(p_org_id),
    'paused_at', CASE WHEN v_state = 'paused' THEN v_paused_at END
  );
END;
$$;

-- 3. The start grant (Z2) -------------------------------------------------------------------------------

-- Statuses: granted | already_given | not_a_phone_signup | unknown_organization | invalid_request | off, or the status
-- of start_workspace_grant when it gave nothing (already_open for a Free workspace, archived, paying, ...).
CREATE OR REPLACE FUNCTION public.start_phone_grant(p_org_id text, p_clerk_user_id text, p_email text)
RETURNS jsonb
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = public
AS $$
DECLARE
  v_user text := nullif(btrim(coalesce(p_clerk_user_id, '')), '');
  v_email text := nullif(lower(btrim(coalesce(p_email, ''))), '');
  v_source text;
  v_amount numeric;
  v_given public.phone_start_grants%ROWTYPE;
  r jsonb;
BEGIN
  IF p_org_id IS NULL OR v_user IS NULL THEN
    RETURN jsonb_build_object('status', 'invalid_request');
  END IF;
  IF v_email IS NOT NULL AND position('@' IN v_email) = 0 THEN
    v_email := NULL;
  END IF;
  SELECT signup_source INTO v_source FROM public.organization WHERE id = p_org_id;
  IF NOT FOUND THEN
    RETURN jsonb_build_object('status', 'unknown_organization');
  END IF;
  IF v_source IS DISTINCT FROM 'mobile' THEN
    RETURN jsonb_build_object('status', 'not_a_phone_signup');
  END IF;

  -- One person at a time, so two sign-ups of one person never both pass the check below.
  PERFORM pg_advisory_xact_lock(hashtext('phone-start:' || v_user));
  IF v_email IS NOT NULL THEN
    PERFORM pg_advisory_xact_lock(hashtext('phone-start:' || v_email));
  END IF;
  SELECT * INTO v_given FROM public.phone_start_grants
   WHERE clerk_user_id = v_user OR (v_email IS NOT NULL AND lower(email) = v_email)
   ORDER BY granted_at LIMIT 1;
  IF FOUND THEN
    RETURN jsonb_build_object('status', 'already_given', 'organization_id', v_given.organization_id,
                              'allowance_id', v_given.allowance_id);
  END IF;

  SELECT value INTO v_amount FROM public.billing_settings WHERE key = 'phone_start_grant_usd';
  IF v_amount IS NULL OR v_amount <= 0 THEN
    RETURN jsonb_build_object('status', 'off');
  END IF;

  r := public.start_workspace_grant(p_org_id, v_amount, 30, 'Phone start grant', 'system:phone_signup',
                                    'phone-start:' || v_user, false);
  IF r->>'status' NOT IN ('started', 'already_done') THEN
    RETURN r;
  END IF;
  INSERT INTO public.phone_start_grants (clerk_user_id, organization_id, email, allowance_id)
  VALUES (v_user, p_org_id, v_email, (r->>'allowance_id')::uuid);
  RETURN jsonb_build_object('status', 'granted', 'allowance_id', r->>'allowance_id', 'amount_usd', r->'amount_usd',
                            'expires_at', r->'expires_at');
END;
$$;

-- 4. The emails (Z4) ------------------------------------------------------------------------------------

-- Claim one email before sending it; the row is 'queued' until the back office marks it sent. p_by:
--   cron    the back office's due list: once per workspace and kind and pause; leased for 10 minutes while the cron
--           sends it (if the cron dies, the queue takes it after the lease);
--   resend  Modal's POST /billing/mobile/resend: at most p_daily_limit in 24 hours per workspace (D7), a failed one
--           does not count; a resend already queued for the same email is answered with its id, no second row.
-- Answers {claimed, id} or {claimed: false, reason}.
CREATE OR REPLACE FUNCTION public.phone_billing_email_claim(
  p_org_id text,
  p_kind text,
  p_pause_key timestamptz,
  p_by text,
  p_email text,
  p_daily_limit integer DEFAULT 3
)
RETURNS jsonb
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = public
AS $$
DECLARE
  v_id uuid;
  v_count integer;
BEGIN
  IF p_org_id IS NULL OR p_kind IS NULL OR p_kind NOT IN ('welcome', 'paused', 'payment_failed')
     OR p_by IS NULL OR p_by NOT IN ('cron', 'resend') THEN
    RETURN jsonb_build_object('claimed', false, 'reason', 'invalid_request');
  END IF;
  IF NOT EXISTS (SELECT 1 FROM public.organization WHERE id = p_org_id) THEN
    RETURN jsonb_build_object('claimed', false, 'reason', 'unknown_organization');
  END IF;
  PERFORM pg_advisory_xact_lock(hashtext('phone-billing-email:' || p_org_id));
  IF p_by = 'resend' THEN
    SELECT id INTO v_id FROM public.phone_billing_emails
     WHERE organization_id = p_org_id AND sent_by = 'resend' AND status = 'queued' AND kind = p_kind
       AND coalesce(pause_key, '-infinity'::timestamptz) = coalesce(p_pause_key, '-infinity'::timestamptz)
       AND lower(coalesce(email, '')) = lower(coalesce(left(p_email, 320), ''))
     ORDER BY created_at LIMIT 1;
    IF FOUND THEN
      RETURN jsonb_build_object('claimed', true, 'id', v_id, 'already_queued', true);
    END IF;
    SELECT count(*) INTO v_count FROM public.phone_billing_emails
     WHERE organization_id = p_org_id AND sent_by = 'resend' AND status <> 'failed'
       AND created_at > now() - interval '24 hours';
    IF v_count >= greatest(coalesce(p_daily_limit, 3), 0) THEN
      RETURN jsonb_build_object('claimed', false, 'reason', 'limit', 'sent_today', v_count);
    END IF;
  ELSIF EXISTS (SELECT 1 FROM public.phone_billing_emails
                 WHERE organization_id = p_org_id AND kind = p_kind AND sent_by <> 'resend'
                   AND coalesce(pause_key, '-infinity'::timestamptz) = coalesce(p_pause_key, '-infinity'::timestamptz)) THEN
    RETURN jsonb_build_object('claimed', false, 'reason', 'already_sent');
  END IF;
  INSERT INTO public.phone_billing_emails (organization_id, kind, pause_key, sent_by, email, status, next_attempt_at)
  VALUES (p_org_id, p_kind, p_pause_key, p_by, left(p_email, 320), 'queued',
          CASE WHEN p_by = 'cron' THEN now() + interval '10 minutes' END)
  RETURNING id INTO v_id;
  RETURN jsonb_build_object('claimed', true, 'id', v_id);
END;
$$;

-- The cron's send failed: the claim goes, so the email is due again at the next run. A sent or baseline row stays.
CREATE OR REPLACE FUNCTION public.phone_billing_email_release(p_id uuid)
RETURNS void
LANGUAGE sql
SECURITY DEFINER
SET search_path = public
AS $$
  DELETE FROM public.phone_billing_emails WHERE id = p_id AND sent_by <> 'baseline' AND status <> 'sent';
$$;

-- The queue (the resends, and a cron claim whose lease ran out): up to p_limit queued rows whose time has come, each
-- leased for p_lease_seconds so a second run does not take it, with the facts the email needs (the start grant's
-- amount and end for a welcome, the phone seat price). p_peek: read only, no lease (the back office's dry run).
CREATE OR REPLACE FUNCTION public.phone_billing_emails_queued(
  p_limit integer DEFAULT 100,
  p_lease_seconds integer DEFAULT 600,
  p_peek boolean DEFAULT false
)
RETURNS TABLE (id uuid, organization_id text, kind text, pause_key timestamptz, email text, sent_by text,
               attempts integer, amount_usd numeric, expires_at timestamptz, seat_price_usd numeric)
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = public
AS $$
BEGIN
  RETURN QUERY
  WITH picked AS (
    SELECT q.id
      FROM public.phone_billing_emails q
     WHERE q.status = 'queued' AND (q.next_attempt_at IS NULL OR q.next_attempt_at <= now())
     ORDER BY q.next_attempt_at NULLS FIRST, q.created_at
     LIMIT greatest(coalesce(p_limit, 100), 1)
     FOR UPDATE SKIP LOCKED
  ),
  leased AS (
    UPDATE public.phone_billing_emails l
       SET next_attempt_at = now() + make_interval(secs => greatest(coalesce(p_lease_seconds, 600), 30))
      FROM picked
     WHERE l.id = picked.id AND NOT coalesce(p_peek, false)
    RETURNING l.id
  )
  SELECT e.id, e.organization_id, e.kind, e.pause_key, e.email, e.sent_by, e.attempts,
         CASE WHEN e.kind = 'welcome' THEN g.amount_usd END,
         CASE WHEN e.kind = 'welcome' THEN g.expires_at END,
         (SELECT b.value FROM public.billing_settings b WHERE b.key = 'seat_mobile_4w_usd')
    FROM picked
    JOIN public.phone_billing_emails e ON e.id = picked.id
    LEFT JOIN LATERAL (
      SELECT a.amount_usd, a.expires_at
        FROM public.phone_start_grants s
        JOIN public.workspace_allowances a ON a.id = s.allowance_id
       WHERE s.organization_id = e.organization_id
       ORDER BY s.granted_at DESC LIMIT 1
    ) g ON true
   ORDER BY e.next_attempt_at NULLS FIRST, e.created_at;
END;
$$;

-- The email went: the row is 'sent' with the provider's id ('dry_run' when the back office's mail is in dry run).
CREATE OR REPLACE FUNCTION public.phone_billing_email_sent(
  p_id uuid,
  p_provider text DEFAULT NULL,
  p_provider_message_id text DEFAULT NULL
)
RETURNS boolean
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = public
AS $$
BEGIN
  UPDATE public.phone_billing_emails
     SET status = 'sent', sent_at = now(), attempts = attempts + 1, last_error = NULL, next_attempt_at = NULL,
         provider = left(p_provider, 40), provider_message_id = left(p_provider_message_id, 200)
   WHERE id = p_id AND status = 'queued';
  RETURN FOUND;
END;
$$;

-- A queued email did not go: the attempt and the error are kept and it is tried again after attempts minutes; at
-- p_max_attempts, or at once with p_final (an address that must not be mailed), it stops as 'failed'.
CREATE OR REPLACE FUNCTION public.phone_billing_email_failed(
  p_id uuid,
  p_error text,
  p_final boolean DEFAULT false,
  p_max_attempts integer DEFAULT 5
)
RETURNS jsonb
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = public
AS $$
DECLARE
  v_status text;
  v_attempts integer;
BEGIN
  UPDATE public.phone_billing_emails
     SET attempts = attempts + CASE WHEN coalesce(p_final, false) THEN 0 ELSE 1 END,
         last_error = left(coalesce(p_error, 'unknown'), 500),
         status = CASE WHEN coalesce(p_final, false)
                         OR attempts + 1 >= greatest(coalesce(p_max_attempts, 5), 1) THEN 'failed' ELSE 'queued' END,
         next_attempt_at = CASE WHEN coalesce(p_final, false)
                                  OR attempts + 1 >= greatest(coalesce(p_max_attempts, 5), 1) THEN NULL
                                ELSE now() + make_interval(mins => attempts + 1) END
   WHERE id = p_id AND status = 'queued' AND sent_by <> 'baseline'
  RETURNING status, attempts INTO v_status, v_attempts;
  IF NOT FOUND THEN
    RETURN jsonb_build_object('recorded', false);
  END IF;
  RETURN jsonb_build_object('recorded', true, 'status', v_status, 'attempts', v_attempts);
END;
$$;

-- What the back office's cron sends (D6, every minute): the welcome once, for a start grant of the last 7 days; the paused email once per
-- pause and the payment failed email once per failure, for phone workspaces. A no_card pause of a workspace made in
-- the last 15 minutes waits: the sign-up webhook may still be giving its grant.
CREATE OR REPLACE FUNCTION public.phone_billing_emails_due(p_limit integer DEFAULT 200)
RETURNS TABLE (organization_id text, kind text, pause_key timestamptz, email text, amount_usd numeric,
               expires_at timestamptz, seat_price_usd numeric)
LANGUAGE sql
STABLE
SECURITY DEFINER
SET search_path = public
AS $$
  WITH welcome AS (
    SELECT g.organization_id, 'welcome'::text AS kind, NULL::timestamptz AS pause_key,
           public.phone_billing_address(g.organization_id) AS email, a.amount_usd, a.expires_at, g.granted_at AS since
      FROM public.phone_start_grants g
      JOIN public.organization o ON o.id = g.organization_id
      LEFT JOIN public.workspace_allowances a ON a.id = g.allowance_id
     WHERE g.granted_at > now() - interval '7 days'
       AND NOT EXISTS (SELECT 1 FROM public.phone_billing_emails e
                        WHERE e.organization_id = g.organization_id AND e.kind = 'welcome' AND e.sent_by <> 'resend')
  ),
  candidates AS (
    SELECT o.id, o.created_at, public.phone_billing_state(o.id) AS s
      FROM public.organization o
     WHERE o.signup_source = 'mobile' AND NOT coalesce(o.deleted, false)
       AND (o.payment_lock IS NOT NULL OR coalesce(o.dispatch_suspended, false)
            OR EXISTS (SELECT 1 FROM public.billing_customers c WHERE c.organization_id = o.id AND c.status = 'suspended'))
  ),
  paused AS (
    SELECT c.id AS organization_id,
           CASE WHEN c.s->>'reason' = 'payment_failed' THEN 'payment_failed' ELSE 'paused' END AS kind,
           (c.s->>'paused_at')::timestamptz AS pause_key, c.s->>'email' AS email,
           NULL::numeric AS amount_usd, NULL::timestamptz AS expires_at, (c.s->>'paused_at')::timestamptz AS since
      FROM candidates c
     WHERE c.s->>'state' = 'paused' AND c.s->>'reason' IN ('grant_used', 'no_card', 'payment_failed')
       AND NOT (c.s->>'reason' = 'no_card' AND c.created_at > now() - interval '15 minutes')
  ),
  due AS (
    SELECT * FROM welcome
    UNION ALL
    SELECT p.* FROM paused p
     WHERE NOT EXISTS (SELECT 1 FROM public.phone_billing_emails e
                        WHERE e.organization_id = p.organization_id AND e.kind = p.kind AND e.sent_by <> 'resend'
                          AND coalesce(e.pause_key, '-infinity'::timestamptz) = coalesce(p.pause_key, '-infinity'::timestamptz))
  )
  SELECT d.organization_id, d.kind, d.pause_key, d.email, d.amount_usd, d.expires_at,
         (SELECT b.value FROM public.billing_settings b WHERE b.key = 'seat_mobile_4w_usd')
    FROM due d
   ORDER BY d.since NULLS FIRST
   LIMIT greatest(coalesce(p_limit, 200), 1);
$$;

-- 5. Workspaces paused before this migration were not told by it: a baseline row each, so the cron's first run does
-- not mail them about an old pause. A later pause (a new paused_at) is told as usual.
INSERT INTO public.phone_billing_emails (organization_id, kind, pause_key, sent_by, status, sent_at)
SELECT o.id,
       CASE WHEN s->>'reason' = 'payment_failed' THEN 'payment_failed' ELSE 'paused' END,
       (s->>'paused_at')::timestamptz, 'baseline', 'sent', now()
  FROM public.organization o
 CROSS JOIN LATERAL public.phone_billing_state(o.id) s
 WHERE o.signup_source = 'mobile'
   AND s->>'state' = 'paused' AND s->>'reason' IN ('grant_used', 'no_card', 'payment_failed')
   AND NOT EXISTS (SELECT 1 FROM public.phone_billing_emails e
                    WHERE e.organization_id = o.id AND e.sent_by <> 'resend'
                      AND e.kind = CASE WHEN s->>'reason' = 'payment_failed' THEN 'payment_failed' ELSE 'paused' END
                      AND coalesce(e.pause_key, '-infinity'::timestamptz) = coalesce((s->>'paused_at')::timestamptz, '-infinity'::timestamptz));

-- 6. Grants ---------------------------------------------------------------------------------------------

DO $$
DECLARE f text;
BEGIN
  FOREACH f IN ARRAY ARRAY[
    'public.phone_billing_address(text)',
    'public.phone_billing_state(text)',
    'public.start_phone_grant(text, text, text)',
    'public.phone_billing_email_claim(text, text, timestamptz, text, text, integer)',
    'public.phone_billing_email_release(uuid)',
    'public.phone_billing_emails_queued(integer, integer, boolean)',
    'public.phone_billing_email_sent(uuid, text, text)',
    'public.phone_billing_email_failed(uuid, text, boolean, integer)',
    'public.phone_billing_emails_due(integer)'
  ] LOOP
    EXECUTE 'REVOKE ALL ON FUNCTION ' || f || ' FROM PUBLIC, anon, authenticated';
    EXECUTE 'GRANT EXECUTE ON FUNCTION ' || f || ' TO service_role';
  END LOOP;
END $$;

COMMENT ON FUNCTION public.start_phone_grant(text, text, text) IS
  '569: the phone start grant (Z2): once per person, only for signup_source mobile, billing_settings.phone_start_grant_usd for 30 days through start_workspace_grant (a Grant: ''Grant: Phone start grant'').';
COMMENT ON FUNCTION public.phone_billing_state(text) IS
  '569: the answer of GET /billing/mobile/state (Z1, plan D4): state, reason, has_card, email, paused_at; unknown workspace = {state: active}.';
