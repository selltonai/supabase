-- ============================================================
-- Migration: 547_outreach-email-unsubscribes
-- Date:      2026-12-13
-- Purpose:   Unsubscribe link under the signature (PLAN_EMAIL_FOOTER_LINE_AND_SEND_RETRY_2026_12_13.md, decision A8,
--            Borce 2026-12-13 "Email only, build"): the addresses that asked one workspace for no more email.
--              outreach_email_unsubscribes: one row per workspace and lower-case address. Written by the app's public
--              page /u and its one-click route /api/email/unsubscribe when a prospect clicks the link of a sequence
--              email. It stops EMAIL from that workspace only: LinkedIn, calls, nurture, signals, CRM sync and reply
--              handling go on as before (contacts.unsubscribed_at and do_not_contact are not set).
--              Read by the gmail-api send guard (refuses an email to that address from that workspace), the app's
--              review-email route (cancels the person's pending email tasks in that workspace) and Modal's email
--              drafting (skips the person for email in that workspace).
--            Not the bad-email list: outreach_email_suppressions (545) is one list across all workspaces for bounces and
--            is not changed here; its writers and readers are untouched.
-- Projects:  selltonai-database/supabase (owner); selltonai (writes from the page and the one-click route, reads in
--            review-email); gmail-api (reads at send time); selltonai-modal (reads before an email draft). All through
--            the service role.
-- Depends:   organization. Additive: a new table only; no existing table, function or row is changed.
-- Rollback:  rollback/547_outreach-email-unsubscribes.rollback.sql (drops the table and its rows).
-- ============================================================

SET LOCAL lock_timeout = '10s';

CREATE TABLE IF NOT EXISTS public.outreach_email_unsubscribes (
  id UUID PRIMARY KEY DEFAULT gen_random_uuid(),
  organization_id TEXT NOT NULL REFERENCES public.organization(id) ON DELETE CASCADE,
  email TEXT NOT NULL,
  contact_id UUID,
  task_id UUID,
  created_at TIMESTAMPTZ NOT NULL DEFAULT NOW(),
  CONSTRAINT outreach_email_unsubscribes_email_check
    CHECK (email = lower(btrim(email)) AND email LIKE '%_@_%' AND char_length(email) <= 320)
);

-- One row per workspace and address. A repeat click is ignored by the writers (on_conflict=organization_id,email,
-- ignore-duplicates), so the first click stays on the row.
CREATE UNIQUE INDEX IF NOT EXISTS uq_outreach_email_unsubscribes_org_email
  ON public.outreach_email_unsubscribes (organization_id, email);

COMMENT ON TABLE public.outreach_email_unsubscribes IS
  'A8 (PLAN_EMAIL_FOOTER_LINE_AND_SEND_RETRY_2026_12_13): addresses that clicked the unsubscribe link of a workspace''s '
  'email. Stops email from that workspace only; no other channel and no other workspace. One row per workspace and '
  'lower-case address. Rows go with the workspace. Service role only.';
COMMENT ON COLUMN public.outreach_email_unsubscribes.contact_id IS
  'The contact the link was minted for, when known. No foreign key: the row stays when the contact is deleted.';
COMMENT ON COLUMN public.outreach_email_unsubscribes.task_id IS
  'The email task whose email carried the link, when known. No foreign key, as contact_id.';

-- Service role only, as 545. Supabase's default privileges open new tables to anon and authenticated: closed here;
-- RLS on with no policy.
ALTER TABLE public.outreach_email_unsubscribes ENABLE ROW LEVEL SECURITY;
REVOKE ALL ON TABLE public.outreach_email_unsubscribes FROM PUBLIC, anon, authenticated;
GRANT ALL ON TABLE public.outreach_email_unsubscribes TO service_role;
