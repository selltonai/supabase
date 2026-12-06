-- Reverses 475: the two functions are dropped. next_nurture_at values written through them stay. Lane M's M-7 calls
-- (selltonai-modal) must be rolled back first or they fail with "function does not exist".
SET LOCAL lock_timeout = '10s';

DROP FUNCTION IF EXISTS public.seed_crm_next_nurture(TEXT, TIMESTAMPTZ, INTEGER);
DROP FUNCTION IF EXISTS public.set_crm_deal_next_nurture(TEXT, JSONB);
