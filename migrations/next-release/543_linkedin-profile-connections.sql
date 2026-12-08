-- ============================================================
-- Migration: 543_linkedin-profile-connections
-- Date:      2026-12-08
-- Purpose:   LinkedIn invitation backlog (PLAN_LINKEDIN_INVITATION_BACKLOG_2026_12_08.md, lane B):
--              1. linkedin_profile_connections (decision 25): one row per person and LinkedIn profile row
--                 (linkedin_accounts.id) that is connected, since when, and the source ('sync' = the profile's daily
--                 connections sync, 'accept' = an accepted invitation). Written by the app's connections sync and the
--                 accept event; read by the People filter only (decision 23). contacts.linkedin_signals.network_distance
--                 is not touched: its readers (sequence engine, enrichment) stay as they are.
--                 Backfill: accepted journeys (accepted_at or relation_state 'connected') and a network_distance 1 that
--                 is tagged with the profile that read it (network_distance_account_id, same fetched_at). Untagged
--                 readings are left to the next daily sync.
--              2. Decision 11 (late accepts): when the late-accept task (tasks.metadata.source = 'late_accept') is done,
--                 the play's own first message to that person is cancelled, so a resume never sends a second one:
--                 trigger tasks_late_accept_done cancels the journey's linkedin_message steps that have not gone out,
--                 cancels their open review task, and records the hand-sent message on the journey (a paused journey
--                 resumes as 'messaged', so nothing of the play is sent to that person after it).
-- Projects:  selltonai-database/supabase (owner); selltonai (People filter, connections sync, accept event, task card);
--            selltonai-modal (late_accept_worker writes the task).
-- Depends:   254 (linkedin_accounts), 260 (campaign_contacts, campaign_sequence_actions), 263 (action status
--            'claimed'), 425 (campaign_contacts.accepted_at). Numbered after 542 (lane A); no dependency on it. Additive.
-- Rollback:  rollback/543_linkedin-profile-connections.rollback.sql
-- ============================================================

SET LOCAL lock_timeout = '10s';

-- 1. linkedin_profile_connections (decision 25) ------------------------------------------------------------------------
CREATE TABLE IF NOT EXISTS public.linkedin_profile_connections (
  id UUID PRIMARY KEY DEFAULT gen_random_uuid(),
  organization_id TEXT NOT NULL,
  contact_id UUID NOT NULL REFERENCES public.contacts(id) ON DELETE CASCADE,
  linkedin_account_id UUID NOT NULL REFERENCES public.linkedin_accounts(id) ON DELETE CASCADE,
  connected_since TIMESTAMPTZ NOT NULL DEFAULT NOW(),
  source TEXT NOT NULL,
  created_at TIMESTAMPTZ NOT NULL DEFAULT NOW(),
  updated_at TIMESTAMPTZ NOT NULL DEFAULT NOW(),
  CONSTRAINT linkedin_profile_connections_source_check CHECK (source IN ('sync', 'accept'))
);
CREATE UNIQUE INDEX IF NOT EXISTS idx_linkedin_profile_connections_person_profile
  ON public.linkedin_profile_connections (contact_id, linkedin_account_id);
CREATE INDEX IF NOT EXISTS idx_linkedin_profile_connections_org_profile
  ON public.linkedin_profile_connections (organization_id, linkedin_account_id);

COMMENT ON TABLE public.linkedin_profile_connections IS
  'Decision 25 (PLAN_LINKEDIN_INVITATION_BACKLOG_2026_12_08): a person connected to one LinkedIn profile row of the '
  'workspace. Written by the connections sync (source sync) and the accept event (source accept), first writer wins; '
  'read by the People filter only. contacts.linkedin_signals.network_distance is unchanged.';

ALTER TABLE public.linkedin_profile_connections ENABLE ROW LEVEL SECURITY;
REVOKE ALL ON TABLE public.linkedin_profile_connections FROM PUBLIC;
GRANT ALL ON TABLE public.linkedin_profile_connections TO service_role;

-- Backfill: accepted invitations of plays (the journey carries its profile).
INSERT INTO public.linkedin_profile_connections (organization_id, contact_id, linkedin_account_id, connected_since, source)
SELECT DISTINCT ON (cc.contact_id, cc.linkedin_account_id)
       cc.organization_id, cc.contact_id, cc.linkedin_account_id,
       COALESCE(cc.accepted_at, cc.updated_at, NOW()), 'accept'
FROM public.campaign_contacts cc
JOIN public.linkedin_accounts la ON la.id = cc.linkedin_account_id
JOIN public.contacts c ON c.id = cc.contact_id
WHERE cc.linkedin_account_id IS NOT NULL
  AND (cc.accepted_at IS NOT NULL OR cc.relation_state = 'connected')
ORDER BY cc.contact_id, cc.linkedin_account_id, COALESCE(cc.accepted_at, cc.updated_at) ASC
ON CONFLICT (contact_id, linkedin_account_id) DO NOTHING;

-- Backfill: a first-degree reading tagged with the profile row that read it (the tag counts only when it was written
-- with the distance, as networkDistanceAppliesToAccount reads it in the app).
INSERT INTO public.linkedin_profile_connections (organization_id, contact_id, linkedin_account_id, connected_since, source)
SELECT c.organization_id, c.id, la.id, NOW(), 'sync'
FROM public.contacts c
JOIN public.linkedin_accounts la
  ON la.organization_id = c.organization_id
 AND la.id::TEXT = c.linkedin_signals->'network_distance_account_id'->>'value'
WHERE c.linkedin_signals->'network_distance'->>'value' = '1'
  AND (c.linkedin_signals->'network_distance'->>'fetched_at') IS NOT DISTINCT FROM
      (c.linkedin_signals->'network_distance_account_id'->>'fetched_at')
ON CONFLICT (contact_id, linkedin_account_id) DO NOTHING;

-- 2. Decision 11: a late-accept message sent by hand ends the play's own first message --------------------------------
CREATE OR REPLACE FUNCTION public.late_accept_task_done()
RETURNS TRIGGER
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = public, pg_temp
AS $$
DECLARE
  v_journey_id UUID;
  v_now TIMESTAMPTZ := NOW();
BEGIN
  IF COALESCE(NEW.metadata->>'source', '') <> 'late_accept' THEN
    RETURN NEW;
  END IF;
  IF NEW.status IS DISTINCT FROM 'completed'::public.task_status
     OR OLD.status IS NOT DISTINCT FROM 'completed'::public.task_status THEN
    RETURN NEW;
  END IF;
  BEGIN
    v_journey_id := NULLIF(NEW.metadata->>'campaign_contact_id', '')::UUID;
  EXCEPTION WHEN invalid_text_representation THEN
    RETURN NEW;
  END;
  IF v_journey_id IS NULL THEN
    RETURN NEW;
  END IF;

  -- Only a journey of the same workspace.
  IF NOT EXISTS (
    SELECT 1 FROM public.campaign_contacts cc WHERE cc.id = v_journey_id AND cc.organization_id = NEW.organization_id
  ) THEN
    RETURN NEW;
  END IF;

  -- The open review tasks of the play's first message for this person.
  UPDATE public.tasks t
  SET status = 'cancelled'::public.task_status,
      metadata = COALESCE(t.metadata, '{}'::JSONB)
                 || JSONB_BUILD_OBJECT('cancelled_reason', 'late_accept_sent', 'late_accept_task_id', NEW.id::TEXT),
      updated_at = v_now
  FROM public.campaign_sequence_actions a
  WHERE a.campaign_contact_id = v_journey_id
    AND a.action_type = 'linkedin_message'
    AND a.status IN ('pending', 'claimed', 'ready_for_review', 'approved')
    AND a.review_task_id = t.id
    AND t.organization_id = NEW.organization_id
    AND t.id <> NEW.id
    AND t.status IN ('pending'::public.task_status, 'scheduled'::public.task_status);

  -- The play's first-message steps that have not gone out.
  UPDATE public.campaign_sequence_actions a
  SET status = 'cancelled',
      metadata = COALESCE(a.metadata, '{}'::JSONB)
                 || JSONB_BUILD_OBJECT('cancelled_reason', 'late_accept_sent', 'late_accept_task_id', NEW.id::TEXT),
      updated_at = v_now
  WHERE a.campaign_contact_id = v_journey_id
    AND a.action_type = 'linkedin_message'
    AND a.status IN ('pending', 'claimed', 'ready_for_review', 'approved');

  -- The journey records the message; a paused one resumes as 'messaged', a waiting one becomes 'messaged'.
  UPDATE public.campaign_contacts cc
  SET state_metadata = COALESCE(cc.state_metadata, '{}'::JSONB)
        || JSONB_BUILD_OBJECT('late_accept_task_id', NEW.id::TEXT, 'late_accept_sent_at', v_now)
        || CASE WHEN cc.journey_state = 'paused_by_campaign'
                THEN JSONB_BUILD_OBJECT('paused_from_state', 'messaged') ELSE '{}'::JSONB END,
      journey_state = CASE WHEN cc.journey_state IN ('invited', 'accepted', 'queued_message')
                           THEN 'messaged' ELSE cc.journey_state END,
      next_action_at = CASE WHEN cc.journey_state IN ('invited', 'accepted', 'queued_message')
                            THEN NULL ELSE cc.next_action_at END,
      updated_at = v_now
  WHERE cc.id = v_journey_id;

  RETURN NEW;
EXCEPTION WHEN OTHERS THEN
  -- The task is done either way; a failed clean-up never undoes the send.
  RAISE WARNING 'late_accept_task_done failed for task %: %', NEW.id, SQLERRM;
  RETURN NEW;
END;
$$;

REVOKE ALL ON FUNCTION public.late_accept_task_done() FROM PUBLIC;

DROP TRIGGER IF EXISTS tasks_late_accept_done ON public.tasks;
CREATE TRIGGER tasks_late_accept_done
  AFTER UPDATE OF status ON public.tasks
  FOR EACH ROW
  WHEN (NEW.status = 'completed'::public.task_status AND NEW.metadata->>'source' = 'late_accept')
  EXECUTE FUNCTION public.late_accept_task_done();

-- Check --------------------------------------------------------------------------------------------------------------
DO $$
BEGIN
  IF to_regclass('public.linkedin_profile_connections') IS NULL THEN
    RAISE EXCEPTION '543: linkedin_profile_connections is missing';
  END IF;
  IF NOT EXISTS (SELECT 1 FROM pg_trigger WHERE tgname = 'tasks_late_accept_done') THEN
    RAISE EXCEPTION '543: trigger tasks_late_accept_done is missing';
  END IF;
END $$;
