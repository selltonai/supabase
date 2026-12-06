-- Reverses 503: drops the pull functions. What they wrote (pipelines, stages, offers, labels, deals, links) stays.
SET LOCAL lock_timeout = '10s';

DROP FUNCTION IF EXISTS public.crm_sync_company_customers(text, uuid[]);
DROP FUNCTION IF EXISTS public.crm_sync_deal_lines(text, jsonb);
DROP FUNCTION IF EXISTS public.crm_sync_deals(text, uuid, uuid, jsonb);
DROP FUNCTION IF EXISTS public.crm_sync_deal_labels(text, jsonb);
DROP FUNCTION IF EXISTS public.crm_sync_offers(text, jsonb);
DROP FUNCTION IF EXISTS public.crm_sync_pipeline_stages(text, jsonb);
DROP FUNCTION IF EXISTS public.crm_sync_pipelines(text, jsonb, uuid);
DROP FUNCTION IF EXISTS public.crm_provider_display_name(text);
DROP FUNCTION IF EXISTS public.crm_sync_rows(text, jsonb);
