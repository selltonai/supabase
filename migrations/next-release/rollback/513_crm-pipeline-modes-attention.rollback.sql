-- Rollback of 513_crm-pipeline-modes-attention. followups_enabled keeps its value, so follow-ups go on as the mode left
-- them; the modes and the set-aside marks are lost.
SET LOCAL lock_timeout = '10s';

DROP FUNCTION IF EXISTS public.dismiss_crm_attention(TEXT, UUID, TEXT, BOOLEAN, BOOLEAN);
DROP FUNCTION IF EXISTS public.crm_attention_counts(TEXT, TEXT, TEXT, UUID);
DROP FUNCTION IF EXISTS public.crm_pipeline_attention(TEXT, UUID, TEXT, TEXT, TEXT, TIMESTAMPTZ, UUID, INTEGER);
DROP VIEW IF EXISTS public.crm_attention_deals;
DROP TABLE IF EXISTS public.crm_attention_dismissals;
DROP INDEX IF EXISTS public.idx_deals_open_quiet;
DROP FUNCTION IF EXISTS public.set_crm_pipeline_mode(TEXT, UUID, TEXT, TEXT);
DROP TRIGGER IF EXISTS trg_crm_pipeline_followups_start ON public.pipelines;
DROP TRIGGER IF EXISTS trg_crm_pipeline_mode ON public.pipelines;
DROP FUNCTION IF EXISTS public.crm_pipeline_followups_start();
DROP FUNCTION IF EXISTS public.crm_pipeline_mode_sync();
ALTER TABLE public.pipelines DROP CONSTRAINT IF EXISTS pipelines_mode_followups_check;
ALTER TABLE public.pipelines DROP CONSTRAINT IF EXISTS pipelines_mode_check;
ALTER TABLE public.pipelines
  DROP COLUMN IF EXISTS mode_set_by_user_id,
  DROP COLUMN IF EXISTS mode_set_at,
  DROP COLUMN IF EXISTS mode;
