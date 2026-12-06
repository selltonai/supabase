-- Reverses 468: drops the health function, the refresh and pipeline_stage_stats (the medians are rebuilt by the next
-- refresh after a re-apply). Modal (M-10) and the app (W-11) stop calling them first.
SET LOCAL lock_timeout = '10s';

DROP FUNCTION IF EXISTS public.crm_deal_health(TEXT, UUID[], TIMESTAMPTZ);
DROP FUNCTION IF EXISTS public.refresh_crm_stage_stats(TEXT, UUID, TIMESTAMPTZ, INTEGER);
DROP TABLE IF EXISTS public.pipeline_stage_stats;
