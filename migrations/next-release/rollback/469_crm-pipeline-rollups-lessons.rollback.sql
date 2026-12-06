-- Reverses 469: drops the lesson functions and tables and the daily rollup (lessons, hidden marks and the rollup are
-- lost; a re-apply and the next builds and nightly refreshes make them again, but a line a person hid shows again
-- until it is hidden once more). 470 is rolled back first. Modal (M-11) and the app (W-9, W-11) stop calling first.
SET LOCAL lock_timeout = '10s';

DROP FUNCTION IF EXISTS public.crm_lessons_due(TEXT, TIMESTAMPTZ);
DROP FUNCTION IF EXISTS public.crm_pipeline_lessons_isodow(UUID);
DROP FUNCTION IF EXISTS public.crm_pipeline_lessons(TEXT, UUID[], BOOLEAN, BOOLEAN);
DROP FUNCTION IF EXISTS public.set_crm_lesson_line_hidden(TEXT, UUID, TEXT, BOOLEAN);
DROP FUNCTION IF EXISTS public.save_crm_pipeline_lessons(TEXT, UUID, INTEGER, TIMESTAMPTZ, UUID, JSONB);
DROP FUNCTION IF EXISTS public.refresh_crm_pipeline_stats(TEXT, UUID, DATE);
DROP TABLE IF EXISTS public.pipeline_lesson_lines;
DROP TABLE IF EXISTS public.pipeline_lessons;
DROP TABLE IF EXISTS public.pipeline_daily_stats;
