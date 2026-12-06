-- Reverses 470: drops the three report functions (no data). The app (W-9) stops calling them first.
SET LOCAL lock_timeout = '10s';

DROP FUNCTION IF EXISTS public.crm_workspace_cards(TEXT);
DROP FUNCTION IF EXISTS public.crm_pipeline_report(TEXT, UUID, DATE, DATE);
DROP FUNCTION IF EXISTS public.crm_deal_report(TEXT, UUID);
