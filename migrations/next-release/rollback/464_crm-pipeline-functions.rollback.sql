-- Reverses 464: the two guard triggers, their functions and the eight pipeline functions are dropped, and the
-- activity type check goes back to its 457 list. The check is added NOT VALID, so 'pipeline_move' rows written while
-- 464 was live stay as they are (no data is deleted); new ones are refused. Pipelines keep the states, stages and
-- defaults set through 464, and deals moved or closed by an archive stay moved or closed. The app's Settings >
-- Pipelines writes (W-4, selltonai /api/pipelines/*) must be rolled back first or they fail with "function does not
-- exist".
SET LOCAL lock_timeout = '10s';

DROP TRIGGER IF EXISTS trg_crm_campaign_deal_pipeline ON public.campaigns;
DROP TRIGGER IF EXISTS trg_crm_deal_pipeline_open ON public.deals;
DROP FUNCTION IF EXISTS public.check_crm_campaign_deal_pipeline();
DROP FUNCTION IF EXISTS public.check_crm_deal_pipeline_open();

DROP FUNCTION IF EXISTS public.set_crm_pipeline_state(TEXT, UUID, TEXT, TEXT, UUID, TEXT, UUID);
DROP FUNCTION IF EXISTS public.set_crm_default_pipeline(TEXT, UUID, TEXT);
DROP FUNCTION IF EXISTS public.set_crm_pipeline_stages(TEXT, UUID, TEXT, JSONB);
DROP FUNCTION IF EXISTS public.update_crm_pipeline(TEXT, UUID, TEXT, JSONB);
DROP FUNCTION IF EXISTS public.create_crm_pipeline(TEXT, TEXT, TEXT, TEXT, JSONB, UUID[], TEXT);
DROP FUNCTION IF EXISTS public.crm_pipeline_stages_json(TEXT, UUID);
DROP FUNCTION IF EXISTS public.crm_set_pipeline_actor(TEXT);
DROP FUNCTION IF EXISTS public.crm_check_pipeline_stages(JSONB);

ALTER TABLE public.deal_activities
  DROP CONSTRAINT IF EXISTS deal_activities_type_check_v7_prev;

ALTER TABLE public.deal_activities
  ADD CONSTRAINT deal_activities_type_check_v7_prev CHECK (
    activity_type IN (
      'deal_created', 'stage_change', 'amount_change', 'owner_change',
      'nurture_change', 'snooze_change', 'note', 'email_in', 'email_out',
      'linkedin_in', 'linkedin_out', 'task_created', 'task_completed',
      'sequence_stopped', 'linkedin_connected', 'decision', 'signal',
      'aged_close', 'call_connected', 'reply_no'
    )
  ) NOT VALID;

ALTER TABLE public.deal_activities
  DROP CONSTRAINT IF EXISTS deal_activities_type_check;

ALTER TABLE public.deal_activities
  RENAME CONSTRAINT deal_activities_type_check_v7_prev TO deal_activities_type_check;
