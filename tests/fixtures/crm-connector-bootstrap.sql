-- The stage keys the connector resolver (482, 501) relies on, on top of crm-core-bootstrap.sql and
-- crm-import-bootstrap.sql: the unique company name per workspace, 421's generated domain, 273's generated canonical
-- LinkedIn URL and its two unique contact indexes. A disposable database only; never run against a deployed database.
ALTER TABLE public.companies DROP COLUMN IF EXISTS domain;
ALTER TABLE public.companies ADD COLUMN domain text GENERATED ALWAYS AS (
  NULLIF(
    rtrim(substring(lower(btrim(website)) FROM '^(?:[a-z][a-z0-9+.-]*://)?(?:www\.)?([^/?#:@[:space:]]+\.[^/?#:@[:space:]]+)'), '.'),
    ''
  )
) STORED;
CREATE INDEX IF NOT EXISTS idx_companies_domain_organization
  ON public.companies (domain, organization_id) WHERE domain IS NOT NULL;
ALTER TABLE public.companies ADD CONSTRAINT companies_organization_id_name_key UNIQUE (organization_id, name);

ALTER TABLE public.contacts DROP COLUMN IF EXISTS linkedin_url_canonical;
-- 273's own normaliser (the import bootstrap's stand-in only lower-cases)
DROP FUNCTION IF EXISTS sellton.normalize_linkedin_url(text);
CREATE OR REPLACE FUNCTION sellton.normalize_linkedin_url(raw text)
RETURNS text
LANGUAGE plpgsql
IMMUTABLE
AS $$
DECLARE
  s text;
BEGIN
  IF raw IS NULL OR btrim(raw) = '' THEN
    RETURN NULL;
  END IF;

  s := lower(btrim(raw));

  -- Strip protocol (http://, https://, //)
  s := regexp_replace(s, '^https?://', '');
  s := regexp_replace(s, '^//', '');

  -- Strip subdomain prefix (www., uk., de., etc.) before linkedin.com
  s := regexp_replace(s, '^([a-z0-9-]+\.)?linkedin\.com', 'linkedin.com');

  -- Strip query string + fragment
  s := regexp_replace(s, '[?#].*$', '');

  -- Strip trailing slashes
  s := regexp_replace(s, '/+$', '');

  -- Reject anything that doesn't look like a profile or company path
  IF s !~ '^linkedin\.com/(in|company)/[a-z0-9_\-%.]+' THEN
    RETURN NULL;
  END IF;

  RETURN s;
END;
$$;
ALTER TABLE public.contacts ADD COLUMN linkedin_url_canonical text
  GENERATED ALWAYS AS (sellton.normalize_linkedin_url(linkedin_url)) STORED;
CREATE UNIQUE INDEX IF NOT EXISTS idx_contacts_unique_org_linkedin
  ON public.contacts (organization_id, linkedin_url_canonical)
  WHERE linkedin_url_canonical IS NOT NULL AND canonical_contact_id IS NULL;
CREATE UNIQUE INDEX IF NOT EXISTS idx_contacts_unique_org_email_lower
  ON public.contacts (organization_id, lower(email))
  WHERE email IS NOT NULL AND email <> '' AND canonical_contact_id IS NULL;
CREATE UNIQUE INDEX IF NOT EXISTS uq_company_contacts_company_contact
  ON public.company_contacts (company_id, contact_id);
