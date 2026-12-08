-- ============================================================
-- 544: linkedin_profile_invite_queue counts LinkedIn and mixed plays only (QA fix of 542).
-- 542 counted every active or paused play bound to the profile, so an email-only play made "{n} active plays" one high.
-- Same signature and result shape; only the two play lists change. The Modal intake check uses the same four strategies.
-- Rollback restores the 542 body.
-- ============================================================
SET LOCAL lock_timeout = '10s';

-- The waiting invitations of a profile -----------------------------------------------------------------------------------
CREATE OR REPLACE FUNCTION public.linkedin_profile_invite_queue(p_linkedin_account_id UUID)
RETURNS JSONB
LANGUAGE plpgsql
STABLE
SET search_path = public, pg_temp
AS $$
DECLARE
  v_ids UUID[] := public.linkedin_profile_account_ids(p_linkedin_account_id);
  v_unipile TEXT[];
  v_active_plays UUID[];
  v_paused_plays UUID[];
  v_queued INTEGER := 0;
  v_review INTEGER := 0;
  v_undrafted INTEGER := 0;
  v_paused INTEGER := 0;
  v_renewal INTEGER := 0;
  v_sent INTEGER := 0;
  v_pace INTEGER;
  v_waiting INTEGER;
  v_hold TIMESTAMPTZ;
  v_stopped TIMESTAMPTZ;
  v_seat_ended TIMESTAMPTZ;
  v_intake TIMESTAMPTZ;
BEGIN
  IF COALESCE(array_length(v_ids, 1), 0) = 0 THEN
    RETURN NULL;
  END IF;
  SELECT array_agg(unipile_account_id), max(invite_hold_until), max(invite_stopped_at), max(seat_ended_at),
         max(intake_paused_at)
    INTO v_unipile, v_hold, v_stopped, v_seat_ended, v_intake
    FROM public.linkedin_accounts WHERE id = ANY(v_ids);

  v_active_plays := ARRAY(SELECT id FROM public.campaigns
                           WHERE linkedin_account_id = ANY(v_ids) AND status::TEXT IN ('active', 'discovery_completed')
                             AND channel_strategy IN ('linkedin', 'mixed', 'multi-channel', 'linkedin_first_email_fallback'));
  v_paused_plays := ARRAY(SELECT id FROM public.campaigns
                           WHERE linkedin_account_id = ANY(v_ids) AND status::TEXT = 'paused'
                             AND channel_strategy IN ('linkedin', 'mixed', 'multi-channel', 'linkedin_first_email_fallback'));

  -- Queued: approved and waiting to send. A wait for the seat renewal is counted apart (decision 6).
  SELECT count(*) FILTER (WHERE COALESCE(t.metadata->>'li_wait_reason', '') <> 'seat_renewal'),
         count(*) FILTER (WHERE t.metadata->>'li_wait_reason' = 'seat_renewal')
    INTO v_queued, v_renewal
    FROM public.tasks t
   WHERE t.status::TEXT = 'scheduled'
     AND t.metadata->>'channel' = 'linkedin'
     AND t.metadata->>'linkedin_action_type' = 'invitation'
     AND t.campaign_id = ANY(v_active_plays);

  SELECT count(*) INTO v_review
    FROM public.tasks t
   WHERE t.status::TEXT = 'pending'
     AND t.task_type::TEXT = 'review_draft'
     AND t.metadata->>'channel' = 'linkedin'
     AND t.metadata->>'linkedin_action_type' = 'invitation'
     AND t.campaign_id = ANY(v_active_plays);

  SELECT count(*) INTO v_undrafted
    FROM public.campaign_sequence_actions a
    JOIN public.campaign_contacts cc ON cc.id = a.campaign_contact_id
   WHERE a.action_type = 'linkedin_invitation'
     AND a.status = 'pending'
     AND cc.campaign_id = ANY(v_active_plays);

  -- Paused plays: the three together (they do not drain until resume).
  SELECT
    (SELECT count(*) FROM public.tasks t
      WHERE t.status::TEXT IN ('scheduled', 'pending')
        AND t.metadata->>'channel' = 'linkedin'
        AND t.metadata->>'linkedin_action_type' = 'invitation'
        AND t.campaign_id = ANY(v_paused_plays))
  + (SELECT count(*) FROM public.campaign_sequence_actions a
       JOIN public.campaign_contacts cc ON cc.id = a.campaign_contact_id
      WHERE a.action_type = 'linkedin_invitation' AND a.status = 'pending' AND cc.campaign_id = ANY(v_paused_plays))
    INTO v_paused;

  SELECT count(*) INTO v_sent
    FROM public.linkedin_action_log
   WHERE unipile_account_id = ANY(v_unipile)
     AND action_type = 'invitation'
     AND success = TRUE
     AND created_at >= now() - INTERVAL '7 days';

  v_pace := public.linkedin_profile_weekly_pace(v_ids[1]);
  v_waiting := v_queued + v_review + v_undrafted + v_renewal;

  RETURN jsonb_build_object(
    'linkedin_account_id', v_ids[1],
    'account_ids', to_jsonb(v_ids),
    'queued', v_queued,
    'review', v_review,
    'undrafted', v_undrafted,
    'renewal_waiting', v_renewal,
    'waiting', v_waiting,
    'paused_waiting', v_paused,
    'active_plays', COALESCE(array_length(v_active_plays, 1), 0),
    'paused_plays', COALESCE(array_length(v_paused_plays, 1), 0),
    'sent_7d', v_sent,
    'weekly_pace', v_pace,
    'weeks', CASE WHEN v_pace > 0 THEN round(v_waiting::NUMERIC / v_pace, 1) ELSE NULL END,
    'hold_until', CASE WHEN v_hold > now() THEN v_hold ELSE NULL END,
    'stopped_at', v_stopped,
    'seat_ended_at', v_seat_ended,
    'intake_paused_at', v_intake
  );
END;
$$;
