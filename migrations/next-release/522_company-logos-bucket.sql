-- ============================================================
-- Migration: 522_company-logos-bucket
-- Date:      2026-12-04
-- Purpose:   PLAN_CRM_LOGO_COPY_2026_12_04.md, decisions 1 and 2 (confirmed by Borce 2026-12-04): Sellton keeps its own copy
--            of a company's logo, because AI Ark's links expire. A public bucket: a logo is public anyway and a signed link
--            would expire again. Path <organization_id>/<company_id>.<ext>; companies.logo holds the object's public URL.
--            At most 200 KB; png, jpeg, webp and gif (no svg: it can hold a script).
--            Only the service role writes it (Modal, the lookup of CRM imports and syncs). No policy on storage.objects is
--            added: a public bucket is read through its public URL without one, and no member can write, change or list it.
-- Projects:  selltonai-database/supabase (owner); selltonai-modal (company_details_fetch.py uploads); selltonai (shows it).
-- Contract:  Additive. docs/CONTRACT_CRM.md 9.21.
-- Depends:   the storage schema (as 391).
-- Rollback:  rollback/522_company-logos-bucket.rollback.sql
-- ============================================================

SET LOCAL lock_timeout = '10s';

INSERT INTO storage.buckets (id, name, public, file_size_limit, allowed_mime_types)
VALUES ('company-logos', 'company-logos', true, 204800, ARRAY['image/png', 'image/jpeg', 'image/webp', 'image/gif']::text[])
ON CONFLICT (id) DO UPDATE SET
  public = true,
  file_size_limit = EXCLUDED.file_size_limit,
  allowed_mime_types = EXCLUDED.allowed_mime_types;

-- Verify (read-only):
-- SELECT id, public, file_size_limit, allowed_mime_types FROM storage.buckets WHERE id = 'company-logos';
--   -> company-logos | t | 204800 | {image/png,image/jpeg,image/webp,image/gif}
