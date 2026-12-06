-- Reverses 471: drops the trigger, the functions and the three tables. The saved preferences, quiet periods and
-- account care values are lost (a pipeline then behaves as the defaults in Modal's code). Modal (M-8, M-9, M-12) and
-- the app (W-10) must stop calling the functions first. Cancelled check-in tasks stay cancelled.
SET LOCAL lock_timeout = '10s';

DROP TRIGGER IF EXISTS trg_crm_pipeline_settings_rows ON public.pipelines;
DROP FUNCTION IF EXISTS public.delete_crm_pipeline_quiet_period(TEXT, UUID);
DROP FUNCTION IF EXISTS public.add_crm_pipeline_quiet_period(TEXT, UUID, TEXT, DATE, DATE, TEXT);
DROP FUNCTION IF EXISTS public.set_crm_pipeline_account_care(TEXT, UUID, TEXT, JSONB);
DROP FUNCTION IF EXISTS public.set_crm_pipeline_nurture_prefs(TEXT, UUID, TEXT, JSONB);
DROP FUNCTION IF EXISTS public.crm_pipeline_for_settings_edit(TEXT, UUID);
DROP FUNCTION IF EXISTS public.crm_pipeline_settings(TEXT, UUID[]);
DROP FUNCTION IF EXISTS public.crm_pipeline_settings_rows();
DROP TABLE IF EXISTS public.pipeline_account_care;
DROP TABLE IF EXISTS public.pipeline_quiet_periods;
DROP TABLE IF EXISTS public.pipeline_nurture_prefs;
DROP FUNCTION IF EXISTS public.crm_clean_text_list(TEXT[]);
DROP FUNCTION IF EXISTS public.crm_text_list_ok(TEXT[], INTEGER, INTEGER);
