-- ============================================================
-- Migration: production-catch-up-contact-linkedin-canonical (main only)
-- Date:      2026-12-27
-- Purpose:   Production never received release_1.2.0/273_contact_dedup_indexes.sql. 375 added its canonical_contact_id
--            and left linkedin_url_canonical out, because no code read it then. next-release/482, 507 and 556 read it
--            now, so 482 fails on production without it. This file adds the column exactly as 273 does, and the two
--            lookups that 482's crm_match_contacts makes, one per page of an import, as plain indexes.
--            Not included, on purpose: 273's two UNIQUE indexes (idx_contacts_unique_org_linkedin,
--            idx_contacts_unique_org_email_lower). Production had 39 duplicate (org, LinkedIn URL) groups and 214
--            duplicate (org, lower(email)) groups on 2026-10-27, so they would fail. They need a dedup pass first.
--            Until then the database does not refuse a second contact with the same email or LinkedIn URL on
--            production; crm_insert_contacts and crm_update_contacts rely on the resolver's own match.
-- Projects:  selltonai-database/supabase (owner). Readers: next-release/482, 507, 556.
-- Contract:  Additive: one generated column, two indexes. No row's own data changes.
-- Locks:     A STORED generated column rewrites public.contacts and rebuilds its indexes under ACCESS EXCLUSIVE:
--            nothing reads or writes contacts until this file commits. Rehearse it for the time (runbook B1).
-- Order:     Directly before 482. The release's first run (2026-12-29) applied 456, 457, 458, 472, 480 and 481 and
--            stopped at 482 for this column; the next run goes on from here.
-- Rollback:  DROP INDEX IF EXISTS public.idx_contacts_org_linkedin_canonical_lookup;
--            DROP INDEX IF EXISTS public.idx_contacts_org_email_lower_lookup;
--            ALTER TABLE public.contacts DROP COLUMN IF EXISTS linkedin_url_canonical;
--            (the column only after 482, 507 and 556 are rolled back: their functions read it)
-- ============================================================

SET LOCAL lock_timeout = '10s';

ALTER TABLE public.contacts
  ADD COLUMN IF NOT EXISTS linkedin_url_canonical text
  GENERATED ALWAYS AS (sellton.normalize_linkedin_url(linkedin_url)) STORED;

COMMENT ON COLUMN public.contacts.linkedin_url_canonical IS
  'V3 P2 WS2 — auto-computed canonical form of linkedin_url for dedup. NULL when linkedin_url is empty or not recognizably a LinkedIn profile/company URL.';

CREATE INDEX IF NOT EXISTS idx_contacts_org_linkedin_canonical_lookup
  ON public.contacts (organization_id, linkedin_url_canonical)
  WHERE linkedin_url_canonical IS NOT NULL
    AND canonical_contact_id IS NULL;

CREATE INDEX IF NOT EXISTS idx_contacts_org_email_lower_lookup
  ON public.contacts (organization_id, lower(email))
  WHERE email IS NOT NULL
    AND email <> ''
    AND canonical_contact_id IS NULL;
