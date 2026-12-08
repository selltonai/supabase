-- ============================================================
-- Rollback: 542_linkedin-account-holds-and-queue
-- Reverses 542: the functions and the seven linkedin_accounts columns are dropped. The task_type value
-- 'linkedin_notice' stays (an enum value cannot be dropped); its tasks are cancelled so nothing shows them as open.
-- The app's sender and line (selltonai) and the Modal intake check (selltonai-modal) must be rolled back first.
-- ============================================================
SET LOCAL lock_timeout = '10s';

UPDATE public.tasks SET status = 'cancelled', updated_at = now()
 WHERE task_type::TEXT = 'linkedin_notice' AND status::TEXT IN ('pending', 'in_progress', 'scheduled');

-- Queued invitations moved by a hold, a renewal wait or a pause are due again.
UPDATE public.tasks t
   SET metadata = (t.metadata - 'li_wait_reason')
                  || jsonb_build_object('li_dispatch_at', to_char(now() AT TIME ZONE 'UTC', 'YYYY-MM-DD"T"HH24:MI:SS.MS"Z"')),
       updated_at = now()
 WHERE t.status::TEXT = 'scheduled' AND t.metadata ? 'li_wait_reason';

DROP FUNCTION IF EXISTS public.linkedin_cancel_waiting_invitations(UUID, TEXT);
DROP FUNCTION IF EXISTS public.linkedin_release_campaign_tasks(UUID, TEXT, INTEGER);
DROP FUNCTION IF EXISTS public.linkedin_defer_campaign_tasks(UUID, TIMESTAMPTZ, TEXT);
DROP FUNCTION IF EXISTS public.linkedin_release_profile_invitations(TEXT[], TEXT, INTEGER);
DROP FUNCTION IF EXISTS public.linkedin_defer_profile_invitations(TEXT[], TIMESTAMPTZ, TEXT);
DROP FUNCTION IF EXISTS public.linkedin_iso_time(TIMESTAMPTZ);
DROP FUNCTION IF EXISTS public.linkedin_profile_intake_check(UUID);
DROP FUNCTION IF EXISTS public.linkedin_profile_invite_queue(UUID);
DROP FUNCTION IF EXISTS public.linkedin_profile_weekly_pace(UUID);
DROP FUNCTION IF EXISTS public.linkedin_profile_account_ids(UUID);

ALTER TABLE public.linkedin_accounts
  DROP COLUMN IF EXISTS intake_paused_at,
  DROP COLUMN IF EXISTS seat_ended_at,
  DROP COLUMN IF EXISTS seat_free_readings,
  DROP COLUMN IF EXISTS invite_hold_tried,
  DROP COLUMN IF EXISTS invite_stopped_at,
  DROP COLUMN IF EXISTS invite_refusals_in_row,
  DROP COLUMN IF EXISTS invite_hold_until;
