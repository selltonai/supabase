-- Reverses 477: the four functions and crm_usage_counters are dropped (the counts are lost; a limit starts again from
-- zero after a re-apply). Lane M's calls (selltonai-modal) must be rolled back first or they fail with "function
-- does not exist".
SET LOCAL lock_timeout = '10s';

DROP FUNCTION IF EXISTS public.purge_crm_usage_counters(TIMESTAMPTZ, INTEGER);
DROP FUNCTION IF EXISTS public.crm_usage_counts(TEXT, TIMESTAMPTZ);
DROP FUNCTION IF EXISTS public.bump_crm_usage(TEXT, TEXT, INTEGER, TIMESTAMPTZ);
DROP FUNCTION IF EXISTS public.crm_usage_window(TEXT, TIMESTAMPTZ);
DROP TABLE IF EXISTS public.crm_usage_counters;
