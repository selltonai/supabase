-- Extra columns for the CSV import contract (485) on top of crm-core-bootstrap.sql: what 480 to 483 read from
-- companies and contacts on stage (421's domain, 273's canonical LinkedIn URL and its function), as plain columns.
-- A disposable database only; never run against a deployed database.
CREATE SCHEMA IF NOT EXISTS sellton;
CREATE OR REPLACE FUNCTION sellton.normalize_linkedin_url(p TEXT) RETURNS TEXT
LANGUAGE sql IMMUTABLE AS $$ SELECT NULLIF(LOWER(BTRIM(COALESCE(p, ''))), '') $$;

ALTER TABLE public.companies
  ADD COLUMN IF NOT EXISTS website text,
  ADD COLUMN IF NOT EXISTS linkedin_url text,
  ADD COLUMN IF NOT EXISTS location text,
  ADD COLUMN IF NOT EXISTS domain text,
  ADD COLUMN IF NOT EXISTS processing_status text,
  ADD COLUMN IF NOT EXISTS blocked_by_icp boolean DEFAULT false,
  ADD COLUMN IF NOT EXISTS icp_score jsonb;
ALTER TABLE public.contacts
  ADD COLUMN IF NOT EXISTS linkedin_url text,
  ADD COLUMN IF NOT EXISTS phone text,
  ADD COLUMN IF NOT EXISTS headline text,
  ADD COLUMN IF NOT EXISTS processing_status text,
  ADD COLUMN IF NOT EXISTS email_search_status text,
  ADD COLUMN IF NOT EXISTS unsubscribed_at timestamptz,
  ADD COLUMN IF NOT EXISTS canonical_contact_id uuid,
  ADD COLUMN IF NOT EXISTS linkedin_url_canonical text;
