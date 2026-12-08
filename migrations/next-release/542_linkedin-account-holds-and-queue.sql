-- ============================================================
-- Migration: 542_linkedin-account-holds-and-queue
-- Date:      2026-12-08
-- Purpose:   LinkedIn invitation backlog (PLAN_LINKEDIN_INVITATION_BACKLOG_2026_12_08.md, lane A: decisions 4, 5, 6,
--            15, 16, 18, 20, 22):
--              1. linkedin_accounts: the hold of a profile that LinkedIn refuses (held until, refusals in a row, stopped
--                 at, the people already tried), the seat lapse (free readings in a row, seat ended at) and the intake
--                 pause of a full queue (intake paused at).
--              2. task_type 'linkedin_notice': the one task per profile that tells the owner (held, stopped, seat ended,
--                 seat back). Not used by anything in this file.
--              3. Functions, service role only:
--                 linkedin_profile_account_ids   the rows of one profile (a reconnect makes a new row; the timeout
--                                                sweep's rule: the user's disconnected rows when he has one active row)
--                 linkedin_profile_weekly_pace   invitations a week: 100, a free reading 10, warm-up and a set daily cap
--                                                lower it (5 sending days a week)
--                 linkedin_profile_invite_queue  the waiting invitations of a profile: queued, waiting for review, steps
--                                                not yet written; active and paused plays apart; renewal waits apart
--                 linkedin_profile_intake_check  decision 20: intake stops over 2 weeks of pace, starts under 1 week
--                 linkedin_defer_profile_invitations / linkedin_release_profile_invitations   move a profile's queued
--                                                invitations to the end of a hold in one update, and back
--                 linkedin_defer_campaign_tasks / linkedin_release_campaign_tasks   the same for a paused play
--                 linkedin_cancel_waiting_invitations   decision 10: a play's invitations not yet sent are cancelled
-- Projects:  selltonai-database/supabase (owner); selltonai (the sender, the line); selltonai-modal (intake).
-- Depends:   254 (linkedin_accounts), 255 (linkedin_action_log), 260 (campaign_contacts), 261 (sequence actions),
--            275 (campaigns.linkedin_account_id). Additive.
-- Rollback:  rollback/542_linkedin-account-holds-and-queue.rollback.sql (the enum value stays: it cannot be dropped).
-- ============================================================

SET LOCAL lock_timeout = '10s';

-- 2. The notice task type. Nothing in this transaction uses it. --------------------------------------------------------
ALTER TYPE public.task_type ADD VALUE IF NOT EXISTS 'linkedin_notice';

-- 1. The columns. All nullable or with a constant default: no table rewrite. ------------------------------------------
ALTER TABLE public.linkedin_accounts
  ADD COLUMN IF NOT EXISTS invite_hold_until TIMESTAMPTZ,
  ADD COLUMN IF NOT EXISTS invite_refusals_in_row INTEGER NOT NULL DEFAULT 0,
  ADD COLUMN IF NOT EXISTS invite_stopped_at TIMESTAMPTZ,
  ADD COLUMN IF NOT EXISTS invite_hold_tried TEXT[] NOT NULL DEFAULT '{}'::TEXT[],
  ADD COLUMN IF NOT EXISTS seat_free_readings INTEGER NOT NULL DEFAULT 0,
  ADD COLUMN IF NOT EXISTS seat_ended_at TIMESTAMPTZ,
  ADD COLUMN IF NOT EXISTS intake_paused_at TIMESTAMPTZ;

COMMENT ON COLUMN public.linkedin_accounts.invite_hold_until IS
  'Decision 4: no invitation from this profile before this time (LinkedIn refused one). Messages are not held.';
COMMENT ON COLUMN public.linkedin_accounts.invite_refusals_in_row IS
  'Decision 4: LinkedIn refusals in a row that count toward the profile (people never invited before). A success sets 0.';
COMMENT ON COLUMN public.linkedin_accounts.invite_stopped_at IS
  'Decision 4: set at the third refusal in a row; the owner got a task. Cleared by Try again, a success, or the 7-day try.';
COMMENT ON COLUMN public.linkedin_accounts.invite_hold_tried IS
  'Decision 4: provider ids of the people tried during this hold, so the one try never goes to the same person twice.';
COMMENT ON COLUMN public.linkedin_accounts.seat_free_readings IS
  'Decision 16: owner-profile readings in a row that say no paid seat. A paid reading sets 0.';
COMMENT ON COLUMN public.linkedin_accounts.seat_ended_at IS
  'Decision 16: the paid seat ended (two owner-profile readings in a row). Cleared when a paid reading comes back.';
COMMENT ON COLUMN public.linkedin_accounts.intake_paused_at IS
  'Decision 20: the plays of this profile take in no new companies while set (queue over 2 weeks, cleared under 1).';

-- The rows of one profile ---------------------------------------------------------------------------------------------
CREATE OR REPLACE FUNCTION public.linkedin_profile_account_ids(p_linkedin_account_id UUID)
RETURNS UUID[]
LANGUAGE plpgsql
STABLE
SET search_path = public, pg_temp
AS $$
DECLARE
  v_org TEXT;
  v_user TEXT;
  v_status TEXT;
  v_active INTEGER;
BEGIN
  SELECT organization_id, user_id, status INTO v_org, v_user, v_status
    FROM public.linkedin_accounts WHERE id = p_linkedin_account_id;
  IF NOT FOUND THEN
    RETURN ARRAY[]::UUID[];
  END IF;
  IF v_status NOT IN ('active', 'disconnected') THEN
    RETURN ARRAY[p_linkedin_account_id];
  END IF;
  SELECT count(*) INTO v_active FROM public.linkedin_accounts
   WHERE organization_id = v_org AND user_id = v_user AND status = 'active';
  -- Two active rows: an old row could belong to either profile, so each row stands alone (as the timeout sweep).
  IF v_active <> 1 THEN
    RETURN ARRAY[p_linkedin_account_id];
  END IF;
  RETURN ARRAY(
    SELECT id FROM public.linkedin_accounts
     WHERE organization_id = v_org AND user_id = v_user AND status IN ('active', 'disconnected')
     ORDER BY (status = 'active') DESC, created_at DESC
  );
END;
$$;

-- Invitations a week ----------------------------------------------------------------------------------------------------
CREATE OR REPLACE FUNCTION public.linkedin_profile_weekly_pace(p_linkedin_account_id UUID)
RETURNS INTEGER
LANGUAGE plpgsql
STABLE
SET search_path = public, pg_temp
AS $$
DECLARE
  v_ids UUID[] := public.linkedin_profile_account_ids(p_linkedin_account_id);
  v_caps JSONB;
  v_cap INTEGER;
  v_connected TIMESTAMPTZ;
  v_weekly INTEGER := 100;
  v_per_day INTEGER := 25;
  v_age_days NUMERIC;
BEGIN
  SELECT capabilities, daily_invite_cap INTO v_caps, v_cap
    FROM public.linkedin_accounts WHERE id = p_linkedin_account_id;
  IF NOT FOUND THEN
    RETURN 0;
  END IF;
  SELECT min(connected_at) INTO v_connected FROM public.linkedin_accounts WHERE id = ANY(v_ids);
  -- Decision 18: a free reading from the owner profile is 10 a week. An unknown seat stays at 100.
  IF COALESCE(v_caps->>'source', '') = 'unipile_owner_profile'
     AND COALESCE(v_caps->>'salesNavigator', '') = 'false'
     AND COALESCE(v_caps->>'recruiter', '') = 'false'
     AND COALESCE(v_caps->>'premium', '') = 'false' THEN
    v_weekly := 10;
  END IF;
  IF v_cap IS NOT NULL THEN
    v_per_day := GREATEST(v_cap, 0);
  ELSIF v_connected IS NOT NULL THEN
    v_age_days := EXTRACT(EPOCH FROM (now() - v_connected)) / 86400.0;
    IF v_age_days >= 0 AND v_age_days < 7 THEN v_per_day := 5;
    ELSIF v_age_days >= 7 AND v_age_days < 14 THEN v_per_day := 10;
    ELSIF v_age_days >= 14 AND v_age_days < 21 THEN v_per_day := 15;
    END IF;
  END IF;
  RETURN LEAST(v_weekly, v_per_day * 5);
END;
$$;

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
                           WHERE linkedin_account_id = ANY(v_ids) AND status::TEXT IN ('active', 'discovery_completed'));
  v_paused_plays := ARRAY(SELECT id FROM public.campaigns
                           WHERE linkedin_account_id = ANY(v_ids) AND status::TEXT = 'paused');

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

-- Decision 20: intake stops over 2 weeks of pace and starts again under 1 week ---------------------------------------------
CREATE OR REPLACE FUNCTION public.linkedin_profile_intake_check(p_linkedin_account_id UUID)
RETURNS JSONB
LANGUAGE plpgsql
VOLATILE
SET search_path = public, pg_temp
AS $$
DECLARE
  v_queue JSONB := public.linkedin_profile_invite_queue(p_linkedin_account_id);
  v_ids UUID[];
  v_pace INTEGER;
  v_waiting INTEGER;
  v_was BOOLEAN;
  v_now BOOLEAN;
BEGIN
  IF v_queue IS NULL THEN
    RETURN NULL;
  END IF;
  v_ids := ARRAY(SELECT jsonb_array_elements_text(v_queue->'account_ids')::UUID);
  v_pace := (v_queue->>'weekly_pace')::INTEGER;
  v_waiting := (v_queue->>'waiting')::INTEGER;
  v_was := (v_queue->>'intake_paused_at') IS NOT NULL;
  IF v_pace <= 0 THEN
    v_now := v_waiting > 0;
  ELSIF v_was THEN
    v_now := v_waiting >= v_pace;          -- starts again only under 1 week
  ELSE
    v_now := v_waiting > 2 * v_pace;       -- stops over 2 weeks
  END IF;
  IF v_now AND NOT v_was THEN
    UPDATE public.linkedin_accounts SET intake_paused_at = now() WHERE id = ANY(v_ids);
  ELSIF v_was AND NOT v_now THEN
    UPDATE public.linkedin_accounts SET intake_paused_at = NULL WHERE id = ANY(v_ids);
  END IF;
  RETURN v_queue || jsonb_build_object('intake_paused', v_now, 'intake_changed', v_now IS DISTINCT FROM v_was);
END;
$$;

-- A time as the app writes li_dispatch_at (JavaScript toISOString), so text comparison orders it ------------------------
CREATE OR REPLACE FUNCTION public.linkedin_iso_time(p_at TIMESTAMPTZ)
RETURNS TEXT
LANGUAGE plpgsql
IMMUTABLE
SET search_path = public, pg_temp
AS $$
BEGIN
  RETURN to_char(p_at AT TIME ZONE 'UTC', 'YYYY-MM-DD"T"HH24:MI:SS.MS"Z"');
END;
$$;

-- Decision 5: a profile's queued invitations move to the end of a hold in one update -------------------------------------
CREATE OR REPLACE FUNCTION public.linkedin_defer_profile_invitations(
  p_unipile_account_ids TEXT[],
  p_until TIMESTAMPTZ,
  p_reason TEXT
)
RETURNS INTEGER
LANGUAGE plpgsql
VOLATILE
SET search_path = public, pg_temp
AS $$
DECLARE
  v_until TEXT := public.linkedin_iso_time(p_until);
  v_count INTEGER;
BEGIN
  UPDATE public.tasks t
     SET metadata = t.metadata || jsonb_build_object('li_dispatch_at', v_until, 'li_wait_reason', p_reason),
         updated_at = now()
   WHERE t.status::TEXT = 'scheduled'
     AND t.metadata->>'channel' = 'linkedin'
     AND t.metadata->>'linkedin_action_type' = 'invitation'
     AND t.metadata->>'unipile_account_id' = ANY(p_unipile_account_ids)
     AND COALESCE(t.metadata->>'li_dispatch_at', '') < v_until;
  GET DIAGNOSTICS v_count = ROW_COUNT;
  RETURN v_count;
END;
$$;

-- The hold ended early (a success, Try again, a renewal): the waiting ones are due again, spread over p_spread_minutes -----
CREATE OR REPLACE FUNCTION public.linkedin_release_profile_invitations(
  p_unipile_account_ids TEXT[],
  p_reason TEXT,
  p_spread_minutes INTEGER DEFAULT 30
)
RETURNS INTEGER
LANGUAGE plpgsql
VOLATILE
SET search_path = public, pg_temp
AS $$
DECLARE
  v_count INTEGER;
BEGIN
  UPDATE public.tasks t
     SET metadata = (t.metadata - 'li_wait_reason')
                    || jsonb_build_object('li_dispatch_at', public.linkedin_iso_time(
                         now() + make_interval(secs => floor(random() * GREATEST(p_spread_minutes, 0) * 60)::INTEGER))),
         updated_at = now()
   WHERE t.status::TEXT = 'scheduled'
     AND t.metadata->>'channel' = 'linkedin'
     AND t.metadata->>'unipile_account_id' = ANY(p_unipile_account_ids)
     AND t.metadata->>'li_wait_reason' = p_reason;
  GET DIAGNOSTICS v_count = ROW_COUNT;
  RETURN v_count;
END;
$$;

-- Decision 5: a paused play's queued LinkedIn sends wait until its resume, not an hourly check ---------------------------
CREATE OR REPLACE FUNCTION public.linkedin_defer_campaign_tasks(
  p_campaign_id UUID,
  p_until TIMESTAMPTZ,
  p_reason TEXT
)
RETURNS INTEGER
LANGUAGE plpgsql
VOLATILE
SET search_path = public, pg_temp
AS $$
DECLARE
  v_until TEXT := public.linkedin_iso_time(p_until);
  v_count INTEGER;
BEGIN
  UPDATE public.tasks t
     SET metadata = t.metadata || jsonb_build_object('li_dispatch_at', v_until, 'li_wait_reason', p_reason),
         updated_at = now()
   WHERE t.status::TEXT = 'scheduled'
     AND t.task_type::TEXT <> 'review_reply'
     AND t.metadata->>'channel' = 'linkedin'
     AND (t.campaign_id = p_campaign_id OR t.metadata->>'campaign_id' = p_campaign_id::TEXT)
     AND COALESCE(t.metadata->>'li_dispatch_at', '') < v_until;
  GET DIAGNOSTICS v_count = ROW_COUNT;
  RETURN v_count;
END;
$$;

CREATE OR REPLACE FUNCTION public.linkedin_release_campaign_tasks(
  p_campaign_id UUID,
  p_reason TEXT,
  p_spread_minutes INTEGER DEFAULT 30
)
RETURNS INTEGER
LANGUAGE plpgsql
VOLATILE
SET search_path = public, pg_temp
AS $$
DECLARE
  v_count INTEGER;
BEGIN
  UPDATE public.tasks t
     SET metadata = (t.metadata - 'li_wait_reason')
                    || jsonb_build_object('li_dispatch_at', public.linkedin_iso_time(
                         now() + make_interval(secs => floor(random() * GREATEST(p_spread_minutes, 0) * 60)::INTEGER))),
         updated_at = now()
   WHERE t.status::TEXT = 'scheduled'
     AND t.metadata->>'channel' = 'linkedin'
     AND (t.campaign_id = p_campaign_id OR t.metadata->>'campaign_id' = p_campaign_id::TEXT)
     AND t.metadata->>'li_wait_reason' = p_reason;
  GET DIAGNOSTICS v_count = ROW_COUNT;
  RETURN v_count;
END;
$$;

-- Decision 10: cancel a play's invitations not yet sent ---------------------------------------------------------------------
-- Only invitations: queued and parked invitation tasks are cancelled, invitation steps not yet sent are cancelled, and a
-- journey still waiting for its invitation ends as 'cancelled' with reason waiting_invitation_cancelled, so its person can
-- be enrolled again later. Sent invitations, accepted people, messages and reply drafts are not touched.
CREATE OR REPLACE FUNCTION public.linkedin_cancel_waiting_invitations(p_campaign_id UUID, p_organization_id TEXT)
RETURNS JSONB
LANGUAGE plpgsql
VOLATILE
SET search_path = public, pg_temp
AS $$
DECLARE
  v_tasks INTEGER;
  v_steps INTEGER;
  v_journeys INTEGER;
  v_journey_ids UUID[];
BEGIN
  IF NOT EXISTS (SELECT 1 FROM public.campaigns WHERE id = p_campaign_id AND organization_id = p_organization_id) THEN
    RETURN jsonb_build_object('ok', FALSE, 'reason', 'not_found');
  END IF;

  WITH cancelled_tasks AS (
    UPDATE public.tasks t
       SET status = 'cancelled',
           metadata = t.metadata || jsonb_build_object('li_dispatch_skipped_reason', 'waiting_invitation_cancelled'),
           updated_at = now()
     WHERE t.campaign_id = p_campaign_id
       AND t.organization_id = p_organization_id
       AND t.status::TEXT IN ('scheduled', 'pending')
       AND t.task_type::TEXT = 'review_draft'
       AND t.metadata->>'channel' = 'linkedin'
       AND t.metadata->>'linkedin_action_type' = 'invitation'
    RETURNING t.id
  )
  SELECT count(*) INTO v_tasks FROM cancelled_tasks;

  WITH cancelled_steps AS (
    UPDATE public.campaign_sequence_actions a
       SET status = 'cancelled',
           last_error = 'waiting_invitation_cancelled',
           updated_at = now()
      FROM public.campaign_contacts cc
     WHERE cc.id = a.campaign_contact_id
       AND cc.campaign_id = p_campaign_id
       AND cc.organization_id = p_organization_id
       AND a.action_type = 'linkedin_invitation'
       AND a.status IN ('pending', 'ready_for_review', 'approved', 'failed')
    RETURNING a.campaign_contact_id
  )
  SELECT count(*), array_agg(DISTINCT campaign_contact_id) INTO v_steps, v_journey_ids FROM cancelled_steps;

  WITH ended AS (
    UPDATE public.campaign_contacts cc
       SET journey_state = 'cancelled',
           state_metadata = cc.state_metadata || jsonb_build_object(
             'cancel_reason', 'waiting_invitation_cancelled', 'cancelled_at', now()),
           next_action_at = NULL,
           updated_at = now()
     WHERE cc.id = ANY(COALESCE(v_journey_ids, ARRAY[]::UUID[]))
       AND cc.journey_state IN ('pending', 'queued_invite')
    RETURNING cc.id
  )
  SELECT count(*) INTO v_journeys FROM ended;

  RETURN jsonb_build_object('ok', TRUE, 'tasks', v_tasks, 'steps', v_steps, 'journeys', v_journeys);
END;
$$;

-- Service role only ------------------------------------------------------------------------------------------------------
DO $$
DECLARE
  v_sig TEXT;
BEGIN
  FOREACH v_sig IN ARRAY ARRAY[
    'public.linkedin_profile_account_ids(UUID)',
    'public.linkedin_profile_weekly_pace(UUID)',
    'public.linkedin_profile_invite_queue(UUID)',
    'public.linkedin_profile_intake_check(UUID)',
    'public.linkedin_iso_time(TIMESTAMPTZ)',
    'public.linkedin_defer_profile_invitations(TEXT[], TIMESTAMPTZ, TEXT)',
    'public.linkedin_release_profile_invitations(TEXT[], TEXT, INTEGER)',
    'public.linkedin_defer_campaign_tasks(UUID, TIMESTAMPTZ, TEXT)',
    'public.linkedin_release_campaign_tasks(UUID, TEXT, INTEGER)',
    'public.linkedin_cancel_waiting_invitations(UUID, TEXT)'
  ] LOOP
    EXECUTE format('REVOKE ALL ON FUNCTION %s FROM PUBLIC', v_sig);
    IF EXISTS (SELECT 1 FROM pg_roles WHERE rolname = 'anon') THEN
      EXECUTE format('REVOKE ALL ON FUNCTION %s FROM anon', v_sig);
    END IF;
    IF EXISTS (SELECT 1 FROM pg_roles WHERE rolname = 'authenticated') THEN
      EXECUTE format('REVOKE ALL ON FUNCTION %s FROM authenticated', v_sig);
    END IF;
    IF EXISTS (SELECT 1 FROM pg_roles WHERE rolname = 'service_role') THEN
      EXECUTE format('GRANT EXECUTE ON FUNCTION %s TO service_role', v_sig);
    END IF;
  END LOOP;
END;
$$;
