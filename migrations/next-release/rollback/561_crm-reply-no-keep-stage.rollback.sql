-- Reverses 561: the function goes. Roll back Modal first (its call never raises: a missing function means no decide
-- task for a no from booked on), then this. Rows it wrote stay on the deal timelines.
DROP FUNCTION IF EXISTS public.crm_deal_reply_no_keep_stage(TEXT, UUID, TEXT, UUID);
