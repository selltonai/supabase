\set ON_ERROR_STOP on

-- 543_linkedin-profile-connections (PLAN_LINKEDIN_INVITATION_BACKLOG_2026_12_08, lane B, decisions 11 and 25).
-- Run against a database with the stage manifest applied:
--   psql -X -v ON_ERROR_STOP=1 -f tests/linkedin-profile-connections-contract.sql
-- The columns the migration reads are added when a thin fixture lacks them; everything rolls back.
BEGIN;

CREATE TABLE IF NOT EXISTS public.linkedin_accounts (id UUID PRIMARY KEY DEFAULT gen_random_uuid());
ALTER TABLE public.linkedin_accounts ADD COLUMN IF NOT EXISTS organization_id TEXT;
ALTER TABLE public.linkedin_accounts ADD COLUMN IF NOT EXISTS user_id TEXT;
ALTER TABLE public.contacts ADD COLUMN IF NOT EXISTS linkedin_signals JSONB;
ALTER TABLE public.campaign_contacts ADD COLUMN IF NOT EXISTS linkedin_account_id UUID;
ALTER TABLE public.campaign_contacts ADD COLUMN IF NOT EXISTS accepted_at TIMESTAMPTZ;
ALTER TABLE public.campaign_contacts ADD COLUMN IF NOT EXISTS relation_state TEXT;
ALTER TABLE public.campaign_contacts ADD COLUMN IF NOT EXISTS journey_state TEXT;
ALTER TABLE public.campaign_contacts ADD COLUMN IF NOT EXISTS state_metadata JSONB NOT NULL DEFAULT '{}'::JSONB;
ALTER TABLE public.campaign_contacts ADD COLUMN IF NOT EXISTS next_action_at TIMESTAMPTZ;
ALTER TABLE public.campaign_contacts ADD COLUMN IF NOT EXISTS updated_at TIMESTAMPTZ DEFAULT NOW();
CREATE TABLE IF NOT EXISTS public.campaign_sequence_actions (
  id UUID PRIMARY KEY DEFAULT gen_random_uuid(),
  campaign_contact_id UUID NOT NULL,
  channel TEXT NOT NULL DEFAULT 'linkedin',
  action_type TEXT NOT NULL,
  status TEXT NOT NULL DEFAULT 'pending',
  review_task_id UUID,
  metadata JSONB NOT NULL DEFAULT '{}'::JSONB,
  updated_at TIMESTAMPTZ DEFAULT NOW()
);
ALTER TABLE public.tasks ADD COLUMN IF NOT EXISTS metadata JSONB DEFAULT '{}'::JSONB;
ALTER TABLE public.tasks ADD COLUMN IF NOT EXISTS updated_at TIMESTAMPTZ DEFAULT NOW();

INSERT INTO public.organization (id, name) VALUES ('org_lpc_543', 'Profile connections 543')
ON CONFLICT (id) DO NOTHING;
INSERT INTO public.linkedin_accounts (id, organization_id, user_id) VALUES
  ('54300000-0000-0000-0000-0000000000a1', 'org_lpc_543', 'user_a'),
  ('54300000-0000-0000-0000-0000000000b1', 'org_lpc_543', 'user_b');
INSERT INTO public.contacts (id, organization_id, name, linkedin_signals) VALUES
  ('54300000-0000-0000-0000-000000000c01', 'org_lpc_543', 'Accepted by A', NULL),
  ('54300000-0000-0000-0000-000000000c02', 'org_lpc_543', 'Tagged first degree of B',
   '{"network_distance": {"value": 1, "fetched_at": "2026-12-01T00:00:00Z"},
     "network_distance_account_id": {"value": "54300000-0000-0000-0000-0000000000b1", "fetched_at": "2026-12-01T00:00:00Z"}}'),
  ('54300000-0000-0000-0000-000000000c03', 'org_lpc_543', 'Stale tag',
   '{"network_distance": {"value": 1, "fetched_at": "2026-12-05T00:00:00Z"},
     "network_distance_account_id": {"value": "54300000-0000-0000-0000-0000000000b1", "fetched_at": "2026-12-01T00:00:00Z"}}'),
  ('54300000-0000-0000-0000-000000000c04', 'org_lpc_543', 'Waiting', NULL);
INSERT INTO public.campaign_contacts (id, campaign_id, contact_id, organization_id, linkedin_account_id, accepted_at,
                                      relation_state, journey_state, state_metadata) VALUES
  ('54300000-0000-0000-0000-000000000d01', '54300000-0000-0000-0000-0000000000f1', '54300000-0000-0000-0000-000000000c01',
   'org_lpc_543', '54300000-0000-0000-0000-0000000000a1', '2026-12-02T10:00:00Z', 'connected', 'paused_by_campaign',
   '{"paused_from_state": "invited", "paused_at": "2026-11-20T00:00:00Z"}'),
  ('54300000-0000-0000-0000-000000000d04', '54300000-0000-0000-0000-0000000000f1', '54300000-0000-0000-0000-000000000c04',
   'org_lpc_543', '54300000-0000-0000-0000-0000000000a1', NULL, 'invited', 'invited', '{}');

\ir ../migrations/next-release/543_linkedin-profile-connections.sql

DO $$
DECLARE n INTEGER;
BEGIN
  -- Backfill: the accepted journey and the tagged reading, not the stale tag nor the waiting person.
  SELECT COUNT(*) INTO n FROM public.linkedin_profile_connections WHERE organization_id = 'org_lpc_543';
  IF n <> 2 THEN RAISE EXCEPTION 'backfill: expected 2 rows, got %', n; END IF;
  PERFORM 1 FROM public.linkedin_profile_connections
   WHERE contact_id = '54300000-0000-0000-0000-000000000c01' AND linkedin_account_id = '54300000-0000-0000-0000-0000000000a1'
     AND source = 'accept' AND connected_since = '2026-12-02T10:00:00Z';
  IF NOT FOUND THEN RAISE EXCEPTION 'backfill: the accepted journey is missing'; END IF;
  PERFORM 1 FROM public.linkedin_profile_connections
   WHERE contact_id = '54300000-0000-0000-0000-000000000c02' AND linkedin_account_id = '54300000-0000-0000-0000-0000000000b1'
     AND source = 'sync';
  IF NOT FOUND THEN RAISE EXCEPTION 'backfill: the tagged first-degree reading is missing'; END IF;
END $$;

-- One person may be connected to two profiles; the same profile twice is refused.
INSERT INTO public.linkedin_profile_connections (organization_id, contact_id, linkedin_account_id, source)
VALUES ('org_lpc_543', '54300000-0000-0000-0000-000000000c01', '54300000-0000-0000-0000-0000000000b1', 'sync');
DO $$
BEGIN
  BEGIN
    INSERT INTO public.linkedin_profile_connections (organization_id, contact_id, linkedin_account_id, source)
    VALUES ('org_lpc_543', '54300000-0000-0000-0000-000000000c01', '54300000-0000-0000-0000-0000000000a1', 'sync');
    RAISE EXCEPTION 'unique: a second row for one person and profile was accepted';
  EXCEPTION WHEN unique_violation THEN NULL;
  END;
  BEGIN
    INSERT INTO public.linkedin_profile_connections (organization_id, contact_id, linkedin_account_id, source)
    VALUES ('org_lpc_543', '54300000-0000-0000-0000-000000000c04', '54300000-0000-0000-0000-0000000000a1', 'guess');
    RAISE EXCEPTION 'source check: an unknown source was accepted';
  EXCEPTION WHEN check_violation THEN NULL;
  END;
END $$;

-- Decision 11: the play's first-message step and its review task, the late-accept task and an unrelated task.
INSERT INTO public.tasks (id, organization_id, title, task_type, status, metadata) VALUES
  ('54300000-0000-0000-0000-0000000000e1', 'org_lpc_543', 'Play first message', 'review_draft', 'pending',
   '{"channel": "linkedin"}'),
  ('54300000-0000-0000-0000-0000000000e2', 'org_lpc_543', 'Late accept', 'nurture_reminder', 'pending',
   '{"source": "late_accept", "channel": "linkedin", "campaign_contact_id": "54300000-0000-0000-0000-000000000d01"}'),
  ('54300000-0000-0000-0000-0000000000e3', 'org_lpc_543', 'Other task', 'nurture_reminder', 'pending',
   '{"source": "brain_signal_outreach", "campaign_contact_id": "54300000-0000-0000-0000-000000000d04"}');
INSERT INTO public.campaign_sequence_actions (id, campaign_contact_id, action_type, status, review_task_id) VALUES
  ('54300000-0000-0000-0000-0000000000a9', '54300000-0000-0000-0000-000000000d01', 'linkedin_invitation', 'executed', NULL),
  ('54300000-0000-0000-0000-0000000000aa', '54300000-0000-0000-0000-000000000d01', 'linkedin_message', 'ready_for_review',
   '54300000-0000-0000-0000-0000000000e1'),
  ('54300000-0000-0000-0000-0000000000ab', '54300000-0000-0000-0000-000000000d04', 'linkedin_message', 'pending', NULL);

-- Another task done changes nothing.
UPDATE public.tasks SET status = 'completed' WHERE id = '54300000-0000-0000-0000-0000000000e3';
DO $$
BEGIN
  PERFORM 1 FROM public.campaign_sequence_actions WHERE id = '54300000-0000-0000-0000-0000000000ab' AND status = 'pending';
  IF NOT FOUND THEN RAISE EXCEPTION 'an unrelated task cancelled a step'; END IF;
END $$;

-- The late-accept task sent.
UPDATE public.tasks SET status = 'completed' WHERE id = '54300000-0000-0000-0000-0000000000e2';
DO $$
DECLARE j RECORD;
BEGIN
  PERFORM 1 FROM public.campaign_sequence_actions
   WHERE id = '54300000-0000-0000-0000-0000000000aa' AND status = 'cancelled'
     AND metadata->>'cancelled_reason' = 'late_accept_sent';
  IF NOT FOUND THEN RAISE EXCEPTION 'the play first message step was not cancelled'; END IF;
  PERFORM 1 FROM public.campaign_sequence_actions WHERE id = '54300000-0000-0000-0000-0000000000a9' AND status = 'executed';
  IF NOT FOUND THEN RAISE EXCEPTION 'the sent invitation was touched'; END IF;
  PERFORM 1 FROM public.tasks WHERE id = '54300000-0000-0000-0000-0000000000e1' AND status = 'cancelled';
  IF NOT FOUND THEN RAISE EXCEPTION 'the play first message review task was not cancelled'; END IF;
  SELECT * INTO j FROM public.campaign_contacts WHERE id = '54300000-0000-0000-0000-000000000d01';
  IF j.journey_state <> 'paused_by_campaign' OR j.state_metadata->>'paused_from_state' <> 'messaged'
     OR j.state_metadata->>'late_accept_task_id' IS NULL THEN
    RAISE EXCEPTION 'the paused journey does not resume as messaged: % %', j.journey_state, j.state_metadata;
  END IF;
  PERFORM 1 FROM public.tasks WHERE id = '54300000-0000-0000-0000-0000000000e2' AND status = 'completed';
  IF NOT FOUND THEN RAISE EXCEPTION 'the late-accept task is not completed'; END IF;
END $$;

-- A bad journey id never fails the send.
INSERT INTO public.tasks (id, organization_id, title, task_type, status, metadata) VALUES
  ('54300000-0000-0000-0000-0000000000e4', 'org_lpc_543', 'Late accept, bad id', 'nurture_reminder', 'pending',
   '{"source": "late_accept", "campaign_contact_id": "not-a-uuid"}');
UPDATE public.tasks SET status = 'completed' WHERE id = '54300000-0000-0000-0000-0000000000e4';

SELECT 'linkedin-profile-connections-contract ok';
ROLLBACK;
