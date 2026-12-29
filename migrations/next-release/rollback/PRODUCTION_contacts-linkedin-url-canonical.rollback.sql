-- Rollback of PRODUCTION_contacts-linkedin-url-canonical. Only on a database where 482, 507 and 556 are not applied
-- (or are rolled back first): their functions read the column.
DROP INDEX IF EXISTS public.idx_contacts_org_linkedin_canonical;
ALTER TABLE public.contacts DROP COLUMN IF EXISTS linkedin_url_canonical;
