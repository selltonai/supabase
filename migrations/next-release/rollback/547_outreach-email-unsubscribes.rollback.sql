-- ============================================================
-- Rollback: 547_outreach-email-unsubscribes
-- Reverses 547: the unsubscribe list is dropped with its rows. Roll back first the readers and writers that need it:
-- the app's page /u, its one-click route and the review-email read (selltonai), the gmail-api send guard and Modal's
-- email drafting skip. Each reader lets the send or draft go on when the read fails, so a missing table there only
-- logs a warning. outreach_email_suppressions (545) is not touched.
-- ============================================================
SET LOCAL lock_timeout = '10s';

DROP TABLE IF EXISTS public.outreach_email_unsubscribes;
