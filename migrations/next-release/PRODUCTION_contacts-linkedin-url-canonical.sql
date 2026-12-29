-- ============================================================
-- Migration: PRODUCTION_contacts-linkedin-url-canonical (NOT in the stage manifest; production only, before 482)
-- Date:      2026-12-29
-- Purpose:   Production never received release_1.2.0/273_contact_dedup_indexes.sql, and the catch-up
--            release_1.3.0/375 left contacts.linkedin_url_canonical out on purpose (nothing read it then).
--            next-release/482, 507 and 556 read it, so the production run of 2026-12-29 stopped at 482 with
--            "column ct.linkedin_url_canonical does not exist". This file adds the column exactly as 273 does
--            (stage has had it since 273) and one plain index for the lookups of 482.
--            Not included, on purpose: 273's two partial UNIQUE indexes. Production had 39 duplicate
--            (org, LinkedIn URL) groups and 214 duplicate (org, lower(email)) groups on 2026-10-27, so they
--            would fail. They need a dedup pass first.
-- Projects:  selltonai-database/supabase (owner). Readers: next-release/482, 507, 556 (CRM matching functions).
-- Contract:  Additive. One STORED generated column and one partial index. No stored value is changed. Adding a
--            STORED generated column rewrites public.contacts once, under a lock, inside this file's transaction.
--            Safe to run twice. On a database that already has the column (stage) it only adds the index.
-- Depends:   sellton.normalize_linkedin_url(text) (273 phase 1, present on production), 375 (canonical_contact_id).
-- Rollback:  rollback/PRODUCTION_contacts-linkedin-url-canonical.rollback.sql
-- ============================================================

SET LOCAL lock_timeout = '10s';

DO $$
BEGIN
  IF to_regprocedure('sellton.normalize_linkedin_url(text)') IS NULL THEN
    RAISE EXCEPTION 'sellton.normalize_linkedin_url(text) is missing: apply 273 phase 1 (the function) first';
  END IF;
END;
$$;

ALTER TABLE public.contacts
  ADD COLUMN IF NOT EXISTS linkedin_url_canonical text
  GENERATED ALWAYS AS (sellton.normalize_linkedin_url(linkedin_url)) STORED;

COMMENT ON COLUMN public.contacts.linkedin_url_canonical IS
  'V3 P2 WS2: auto-computed canonical form of linkedin_url for dedup. NULL when linkedin_url is empty or not recognizably a LinkedIn profile/company URL.';

CREATE INDEX IF NOT EXISTS idx_contacts_org_linkedin_canonical
  ON public.contacts (organization_id, linkedin_url_canonical)
  WHERE linkedin_url_canonical IS NOT NULL;

COMMENT ON INDEX public.idx_contacts_org_linkedin_canonical IS
  'Lookup of contacts by (org, canonical LinkedIn URL) for the CRM matching of 482. Not unique: production still has duplicate groups (see 375).';
