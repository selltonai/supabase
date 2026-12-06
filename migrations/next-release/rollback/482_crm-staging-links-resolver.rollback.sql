-- Reverses 482. Roll back 483 first. Companies, contacts and company_contacts rows the resolver wrote stay; only the
-- staging, the links (so a later import cannot undo what an earlier one created) and the issues are lost.
SET LOCAL lock_timeout = '10s';

DROP FUNCTION IF EXISTS public.crm_link_company_contacts(text, jsonb);
DROP FUNCTION IF EXISTS public.crm_update_contacts(text, jsonb);
DROP FUNCTION IF EXISTS public.crm_update_companies(text, jsonb);
DROP FUNCTION IF EXISTS public.crm_insert_contacts(text, jsonb);
DROP FUNCTION IF EXISTS public.crm_insert_companies(text, jsonb);
DROP FUNCTION IF EXISTS public.crm_match_contacts(text, text[], text[], jsonb);
DROP FUNCTION IF EXISTS public.crm_match_companies(text, text[], text[], text[]);
DROP FUNCTION IF EXISTS public.crm_stage_page(text, uuid, uuid, text, jsonb, text, text, boolean);
DROP TABLE IF EXISTS public.crm_sync_issues;
DROP TABLE IF EXISTS public.crm_external_ids;
DROP TABLE IF EXISTS public.crm_sync_records;
