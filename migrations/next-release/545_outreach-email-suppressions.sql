-- ============================================================
-- Migration: 545_outreach-email-suppressions
-- Date:      2026-12-09
-- Purpose:   Mail connector for cold outreach (PLAN_MAIL_CONNECTOR_COLD_OUTREACH_2026_12_06.md, decisions D21 and D22,
--            lane E): the list of bad prospect addresses.
--              outreach_email_suppressions: ONE list across all workspaces (Borce 2026-12-08: a dead address is dead
--              for everyone). One row per address, lower case, unique. The row keeps the workspace that found it
--              (organization_id), why (reason), the bounce's status code and the message the report was about.
--                hard_bounce                 written by Modal's record_hard_bounce on every confirmed hard bounce,
--                                            Gmail and SMTP alike
--                unknown_recipient_at_send   written by gmail-api when an SMTP server refuses the recipient as
--                                            unknown at send time (status 5.1.x only)
--                manual                      added by hand (app, admin only)
--              Read before a draft is written, a follow-up is drafted, a draft is approved or claimed and an email is
--              sent (D22, D23). A person removes an address by deleting its row (app, admin only, lane C).
--            Named outreach_email_suppressions, not email_suppressions: public.email_suppressions exists since
--            release_1.3.0/340 and is the backoffice's list for Sellton's own customer mail (scopes
--            onboarding_lifecycle, product_updates, bounce, all; one row per address and scope and workspace, rows
--            deleted with the workspace). Prospect addresses stay out of it, and it is not changed here.
-- Projects:  selltonai-database/supabase (owner); selltonai-modal (writes hard bounces, reads in the draft writer and
--            the follow-up cron); gmail-api (reads at send time, writes unknown recipients); selltonai (the "Bad email"
--            mark, the claim and approve routes, removal by an admin). All through the service role.
-- Depends:   organization. Additive: a new table only; no existing table, function or row is changed.
-- Rollback:  rollback/545_outreach-email-suppressions.rollback.sql (drops the table and its rows).
-- ============================================================

SET LOCAL lock_timeout = '10s';

CREATE TABLE IF NOT EXISTS public.outreach_email_suppressions (
  id UUID PRIMARY KEY DEFAULT gen_random_uuid(),
  email TEXT NOT NULL,
  organization_id TEXT REFERENCES public.organization(id) ON DELETE SET NULL,
  reason TEXT NOT NULL,
  status_code TEXT,
  source_message_id TEXT,
  created_at TIMESTAMPTZ NOT NULL DEFAULT NOW(),
  CONSTRAINT outreach_email_suppressions_email_check
    CHECK (email = lower(btrim(email)) AND email LIKE '%_@_%' AND char_length(email) <= 320),
  CONSTRAINT outreach_email_suppressions_reason_check
    CHECK (reason IN ('hard_bounce', 'unknown_recipient_at_send', 'manual'))
);

-- One list across all workspaces: one row per address. A repeat insert is ignored by the writers
-- (on_conflict=email, ignore-duplicates), so the first workspace that found it stays on the row.
CREATE UNIQUE INDEX IF NOT EXISTS uq_outreach_email_suppressions_email
  ON public.outreach_email_suppressions (email);

-- The app's list of a workspace's bad addresses, newest first.
CREATE INDEX IF NOT EXISTS idx_outreach_email_suppressions_org_created
  ON public.outreach_email_suppressions (organization_id, created_at DESC);

COMMENT ON TABLE public.outreach_email_suppressions IS
  'D21 (PLAN_MAIL_CONNECTOR_COLD_OUTREACH_2026_12_06): prospect addresses that are never written to or sent to again, '
  'one list across all workspaces, one row per lower-case address. organization_id = the workspace that found it '
  '(kept as NULL when that workspace is deleted; the address stays bad). Service role only.';
COMMENT ON COLUMN public.outreach_email_suppressions.reason IS
  'hard_bounce (Modal record_hard_bounce), unknown_recipient_at_send (gmail-api SMTP 5.1.x), manual (app, admin).';
COMMENT ON COLUMN public.outreach_email_suppressions.status_code IS
  'The delivery status of the report or the SMTP answer, for example 5.1.1. NULL for manual rows.';
COMMENT ON COLUMN public.outreach_email_suppressions.source_message_id IS
  'The evidence, when known: the bounce report''s message id (hard_bounce, as gmail-api hands it to Modal) or the '
  'refused message''s Message-ID (unknown_recipient_at_send).';

-- Service role only, as the repo's other service tables (532, 541, 543). Supabase's default privileges open new tables
-- to anon and authenticated: closed here; RLS on with no policy.
ALTER TABLE public.outreach_email_suppressions ENABLE ROW LEVEL SECURITY;
REVOKE ALL ON TABLE public.outreach_email_suppressions FROM PUBLIC, anon, authenticated;
GRANT ALL ON TABLE public.outreach_email_suppressions TO service_role;
