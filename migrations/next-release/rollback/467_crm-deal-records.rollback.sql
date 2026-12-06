-- Reverses 467: drops the two triggers on deals, the functions and deal_records (the records and their summaries
-- are lost; a later re-apply writes the records of every closed deal again, without summaries). 468 is rolled back
-- first (pipeline_stage_stats reads deal_records). Modal (M-10, M-11) and the app stop reading first. Queued
-- deal_record_summary jobs stay in crm_jobs; M-10 finishes them as not found.
SET LOCAL lock_timeout = '10s';

DROP TRIGGER IF EXISTS trg_crm_deal_record_on_update ON public.deals;
DROP TRIGGER IF EXISTS trg_crm_deal_record_on_insert ON public.deals;
DROP FUNCTION IF EXISTS public.crm_deal_record_on_close();
DROP FUNCTION IF EXISTS public.set_crm_deal_record_summary(TEXT, UUID, TEXT, TEXT);
DROP FUNCTION IF EXISTS public.write_crm_deal_record(TEXT, UUID);
DROP FUNCTION IF EXISTS public.crm_deal_stage_path(UUID);
DROP TABLE IF EXISTS public.deal_records;
