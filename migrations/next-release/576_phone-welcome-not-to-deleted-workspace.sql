-- ============================================================
-- Migration: 576_phone-welcome-not-to-deleted-workspace
-- Date:      2026-12-19
-- Purpose:   Phone billing, found by the stage test of 2026-12-18 (F1): the welcome part of phone_billing_emails_due
--            (569) had no "not deleted" filter, so a workspace deleted within a minute of its phone sign-up still got
--            the Welcome email. The welcome part now skips a deleted workspace, as the paused part already did.
--            Same signature, same grants; nothing else changes.
-- Rollback:  rollback/576_phone-welcome-not-to-deleted-workspace.rollback.sql (569's body).
-- ============================================================
SET LOCAL lock_timeout = '10s';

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
       AND NOT coalesce(o.deleted, false)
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
