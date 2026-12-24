-- ============================================================
-- Rollback: 545_outreach-email-suppressions
-- Reverses 545: the bad-address list is dropped with its rows. Roll back first the readers and writers that need it:
-- Modal's record_hard_bounce and the suppression gate (selltonai-modal, lane E), gmail-api's send-time check and the
-- SMTP unknown-recipient write (lanes A and D), the app's "Bad email" mark and routes (lane C). Modal's gate lets a draft
-- go on when the read fails, so a missing table there only logs a warning. public.email_suppressions (backoffice, 340)
-- is not touched.
-- ============================================================
SET LOCAL lock_timeout = '10s';

DROP TABLE IF EXISTS public.outreach_email_suppressions;
