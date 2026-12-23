-- ============================================================
-- Migration: 575_web-billing-emails-and-terms (stage: next-release/575; renumber at promotion if 575 is taken)
-- Date:      2026-12-23
-- Ticket:    Failed payment gaps (Borce 23 Dec: "build this on stage")
-- Purpose:   1. The queue of 569 (phone_billing_emails) also carries the three web billing emails: web_suspension,
--               web_spend_warning, web_spend_limit. Modal queues them with web_billing_email_queue; the back office's
--               phone:billing-emails sends them through SendGrid. Modal's own sender never delivered one (a 404).
--               event_key = what the email is about (an unpaid invoice; a month and a limit), so once per event.
--               facts = the amounts the text needs.
--            2. billing_terms_acceptances: who accepted which version of the payment terms, for which workspace, when.
--               No key to organization on purpose: the record outlives the workspace, as the invoices do (554).
-- Projects:  selltonai-database/supabase (owner). selltonai-modal calls web_billing_email_queue; backoffice reads
--            phone_billing_emails_queued (one more column, facts); selltonai writes and reads the acceptances.
-- Contract:  Additive: two columns, one index, one table, one function. phone_billing_emails_queued is recreated with
--            the extra column. The phone's kinds, claims and limits do not change. Service role only.
-- Deploy:    The back office before Modal: the back office of 569 drops a kind it does not know.
-- Depends:   569.
-- Rollback:  rollback/575_web-billing-emails-and-terms.rollback.sql
-- ============================================================

SET LOCAL lock_timeout = '10s';

-- 1. The queue takes the web kinds ------------------------------------------------------------------------

ALTER TABLE public.phone_billing_emails
  ADD COLUMN IF NOT EXISTS event_key text,
  ADD COLUMN IF NOT EXISTS facts jsonb;

ALTER TABLE public.phone_billing_emails DROP CONSTRAINT IF EXISTS phone_billing_emails_kind_check;
ALTER TABLE public.phone_billing_emails ADD CONSTRAINT phone_billing_emails_kind_check
  CHECK (kind IN ('welcome', 'paused', 'payment_failed', 'web_suspension', 'web_spend_warning', 'web_spend_limit'));
ALTER TABLE public.phone_billing_emails DROP CONSTRAINT IF EXISTS phone_billing_emails_sent_by_check;
ALTER TABLE public.phone_billing_emails ADD CONSTRAINT phone_billing_emails_sent_by_check
  CHECK (sent_by IN ('cron', 'resend', 'baseline', 'event'));

-- The phone's "once" index has no event key, so a web row stays out of it: it has its own.
DROP INDEX IF EXISTS public.uq_phone_billing_emails_once;
CREATE UNIQUE INDEX uq_phone_billing_emails_once
  ON public.phone_billing_emails (organization_id, kind, coalesce(pause_key, '-infinity'::timestamptz))
  WHERE sent_by NOT IN ('resend', 'event');
CREATE UNIQUE INDEX IF NOT EXISTS uq_phone_billing_emails_event
  ON public.phone_billing_emails (organization_id, kind, event_key) WHERE sent_by = 'event';

COMMENT ON COLUMN public.phone_billing_emails.event_key IS
  '575: what a web billing email is about (the unpaid Stripe invoice, or the month and the limit): one email per event.';
COMMENT ON COLUMN public.phone_billing_emails.facts IS
  '575: the amounts a web billing email needs (outstanding_usd, current_usd, limit_usd, percent).';

-- Queue one web billing email. The address: the billing email, else the workspace's first admin.
-- Answers {status: queued | already_queued, id} or {status: no_address | unknown_organization | invalid_request}.
CREATE OR REPLACE FUNCTION public.web_billing_email_queue(
  p_org_id text,
  p_kind text,
  p_event_key text,
  p_facts jsonb DEFAULT '{}'::jsonb
)
RETURNS jsonb
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = public
AS $$
DECLARE
  v_key text := nullif(btrim(coalesce(p_event_key, '')), '');
  v_email text;
  v_id uuid;
BEGIN
  IF p_org_id IS NULL OR v_key IS NULL OR char_length(v_key) > 200
     OR p_kind IS NULL OR p_kind NOT IN ('web_suspension', 'web_spend_warning', 'web_spend_limit') THEN
    RETURN jsonb_build_object('status', 'invalid_request');
  END IF;
  IF NOT EXISTS (SELECT 1 FROM public.organization WHERE id = p_org_id) THEN
    RETURN jsonb_build_object('status', 'unknown_organization');
  END IF;
  SELECT id INTO v_id FROM public.phone_billing_emails
   WHERE organization_id = p_org_id AND kind = p_kind AND event_key = v_key AND sent_by = 'event';
  IF FOUND THEN
    RETURN jsonb_build_object('status', 'already_queued', 'id', v_id);
  END IF;
  v_email := public.phone_billing_address(p_org_id);
  IF v_email IS NULL THEN
    RETURN jsonb_build_object('status', 'no_address');
  END IF;
  INSERT INTO public.phone_billing_emails (organization_id, kind, event_key, sent_by, email, facts, status)
  VALUES (p_org_id, p_kind, v_key, 'event', left(v_email, 320), coalesce(p_facts, '{}'::jsonb), 'queued')
  ON CONFLICT (organization_id, kind, event_key) WHERE sent_by = 'event' DO NOTHING
  RETURNING id INTO v_id;
  IF v_id IS NULL THEN
    RETURN jsonb_build_object('status', 'already_queued');
  END IF;
  RETURN jsonb_build_object('status', 'queued', 'id', v_id);
END;
$$;

-- 569's queue read, with the facts of a web email. The return type changes, so it is dropped first.
DROP FUNCTION IF EXISTS public.phone_billing_emails_queued(integer, integer, boolean);
CREATE FUNCTION public.phone_billing_emails_queued(
  p_limit integer DEFAULT 100,
  p_lease_seconds integer DEFAULT 600,
  p_peek boolean DEFAULT false
)
RETURNS TABLE (id uuid, organization_id text, kind text, pause_key timestamptz, email text, sent_by text,
               attempts integer, amount_usd numeric, expires_at timestamptz, seat_price_usd numeric, facts jsonb)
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
         (SELECT b.value FROM public.billing_settings b WHERE b.key = 'seat_mobile_4w_usd'),
         e.facts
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

-- 2. The payment terms ------------------------------------------------------------------------------------

CREATE TABLE IF NOT EXISTS public.billing_terms_acceptances (
  id              uuid PRIMARY KEY DEFAULT gen_random_uuid(),
  organization_id text NOT NULL,
  user_id         text NOT NULL,
  user_email      text,
  terms_version   text NOT NULL CHECK (char_length(terms_version) BETWEEN 1 AND 40),
  source          text NOT NULL CHECK (source IN ('add_card', 'billing_setup', 'checkout', 'billing_page')),
  accepted_at     timestamptz NOT NULL DEFAULT now(),
  CONSTRAINT uq_billing_terms_acceptances_once UNIQUE (organization_id, user_id, terms_version)
);
ALTER TABLE public.billing_terms_acceptances ENABLE ROW LEVEL SECURITY;
REVOKE ALL ON TABLE public.billing_terms_acceptances FROM PUBLIC, anon, authenticated, service_role;
GRANT SELECT, INSERT ON TABLE public.billing_terms_acceptances TO service_role;
COMMENT ON TABLE public.billing_terms_acceptances IS
  '575: who accepted which version of the payment terms, for which workspace, when and where. Never changed or deleted; no key to organization on purpose.';

-- 3. Grants -----------------------------------------------------------------------------------------------

DO $$
DECLARE f text;
BEGIN
  FOREACH f IN ARRAY ARRAY[
    'public.web_billing_email_queue(text, text, text, jsonb)',
    'public.phone_billing_emails_queued(integer, integer, boolean)'
  ] LOOP
    EXECUTE 'REVOKE ALL ON FUNCTION ' || f || ' FROM PUBLIC, anon, authenticated';
    EXECUTE 'GRANT EXECUTE ON FUNCTION ' || f || ' TO service_role';
  END LOOP;
END $$;
