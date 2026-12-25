-- Reverses 575. Web emails still in the queue go with their kinds. The acceptances of the payment terms are a legal
-- record: this refuses to run while there is one. Export them and empty the table first.
SET LOCAL lock_timeout = '10s';

DO $$
BEGIN
  IF to_regclass('public.billing_terms_acceptances') IS NOT NULL
     AND EXISTS (SELECT 1 FROM public.billing_terms_acceptances) THEN
    RAISE EXCEPTION 'billing_terms_acceptances has rows: export them before this rollback';
  END IF;
END $$;
DROP TABLE IF EXISTS public.billing_terms_acceptances;

DROP FUNCTION IF EXISTS public.web_billing_email_queue(text, text, text, jsonb);
DROP FUNCTION IF EXISTS public.phone_billing_emails_queued(integer, integer, boolean);

DELETE FROM public.phone_billing_emails WHERE sent_by = 'event';
DROP INDEX IF EXISTS public.uq_phone_billing_emails_event;
DROP INDEX IF EXISTS public.uq_phone_billing_emails_once;
CREATE UNIQUE INDEX uq_phone_billing_emails_once
  ON public.phone_billing_emails (organization_id, kind, coalesce(pause_key, '-infinity'::timestamptz))
  WHERE sent_by <> 'resend';
ALTER TABLE public.phone_billing_emails DROP CONSTRAINT IF EXISTS phone_billing_emails_kind_check;
ALTER TABLE public.phone_billing_emails ADD CONSTRAINT phone_billing_emails_kind_check
  CHECK (kind IN ('welcome', 'paused', 'payment_failed'));
ALTER TABLE public.phone_billing_emails DROP CONSTRAINT IF EXISTS phone_billing_emails_sent_by_check;
ALTER TABLE public.phone_billing_emails ADD CONSTRAINT phone_billing_emails_sent_by_check
  CHECK (sent_by IN ('cron', 'resend', 'baseline'));
ALTER TABLE public.phone_billing_emails DROP COLUMN IF EXISTS event_key, DROP COLUMN IF EXISTS facts;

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
REVOKE ALL ON FUNCTION public.phone_billing_emails_queued(integer, integer, boolean) FROM PUBLIC, anon, authenticated;
GRANT EXECUTE ON FUNCTION public.phone_billing_emails_queued(integer, integer, boolean) TO service_role;
