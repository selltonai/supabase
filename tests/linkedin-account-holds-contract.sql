\set ON_ERROR_STOP on

-- 542 (LinkedIn invitation backlog, lane A): the rows of a profile, the weekly pace, the queue of a profile, the intake
-- check with its two thresholds, the deferral and release of queued invitations, a paused play's wait and the cancel of
-- a play's waiting invitations. A disposable database only; everything rolls back.
BEGIN;
SET LOCAL TIME ZONE 'UTC';

CREATE FUNCTION pg_temp.is(p_ok BOOLEAN, p_what TEXT) RETURNS VOID LANGUAGE plpgsql AS $$
BEGIN
  IF p_ok IS NOT TRUE THEN RAISE EXCEPTION 'failed: %', p_what; END IF;
END;
$$;

-- The columns the functions read; the real tables have them, the test fixtures may not.
DO $$
BEGIN
  IF to_regclass('public.linkedin_accounts') IS NULL THEN
    CREATE TABLE public.linkedin_accounts (id uuid PRIMARY KEY DEFAULT gen_random_uuid(), organization_id text NOT NULL,
      user_id text NOT NULL);
  END IF;
  IF to_regclass('public.campaigns') IS NULL THEN
    CREATE TABLE public.campaigns (id uuid PRIMARY KEY DEFAULT gen_random_uuid(), organization_id text NOT NULL);
  END IF;
  IF to_regclass('public.campaign_contacts') IS NULL THEN
    CREATE TABLE public.campaign_contacts (id uuid PRIMARY KEY DEFAULT gen_random_uuid(), campaign_id uuid NOT NULL,
      contact_id uuid NOT NULL, organization_id text NOT NULL);
  END IF;
  IF to_regclass('public.campaign_sequence_actions') IS NULL THEN
    CREATE TABLE public.campaign_sequence_actions (id uuid PRIMARY KEY DEFAULT gen_random_uuid(),
      campaign_contact_id uuid NOT NULL, action_type text NOT NULL, status text NOT NULL DEFAULT 'pending',
      last_error text, updated_at timestamptz DEFAULT now());
  END IF;
  IF to_regclass('public.linkedin_action_log') IS NULL THEN
    CREATE TABLE public.linkedin_action_log (id uuid PRIMARY KEY DEFAULT gen_random_uuid(), unipile_account_id text,
      action_type text, success boolean, recipient_provider_id text, created_at timestamptz DEFAULT now());
  END IF;
END;
$$;
ALTER TABLE public.linkedin_accounts ADD COLUMN IF NOT EXISTS unipile_account_id text;
ALTER TABLE public.linkedin_accounts ADD COLUMN IF NOT EXISTS status text DEFAULT 'active';
ALTER TABLE public.linkedin_accounts ADD COLUMN IF NOT EXISTS capabilities jsonb NOT NULL DEFAULT '{}';
ALTER TABLE public.linkedin_accounts ADD COLUMN IF NOT EXISTS daily_invite_cap integer;
ALTER TABLE public.linkedin_accounts ADD COLUMN IF NOT EXISTS connected_at timestamptz;
ALTER TABLE public.linkedin_accounts ADD COLUMN IF NOT EXISTS created_at timestamptz DEFAULT now();
ALTER TABLE public.campaigns ADD COLUMN IF NOT EXISTS linkedin_account_id uuid;
ALTER TABLE public.campaigns ADD COLUMN IF NOT EXISTS status text;
ALTER TABLE public.campaigns ADD COLUMN IF NOT EXISTS channel_strategy text DEFAULT 'linkedin';
ALTER TABLE public.campaign_contacts ADD COLUMN IF NOT EXISTS journey_state text DEFAULT 'pending';
ALTER TABLE public.campaign_contacts ADD COLUMN IF NOT EXISTS state_metadata jsonb NOT NULL DEFAULT '{}';
ALTER TABLE public.campaign_contacts ADD COLUMN IF NOT EXISTS next_action_at timestamptz;
ALTER TABLE public.campaign_contacts ADD COLUMN IF NOT EXISTS updated_at timestamptz DEFAULT now();
ALTER TABLE public.linkedin_action_log ADD COLUMN IF NOT EXISTS unipile_account_id text;
ALTER TABLE public.linkedin_action_log ADD COLUMN IF NOT EXISTS action_type text;
ALTER TABLE public.linkedin_action_log ADD COLUMN IF NOT EXISTS success boolean;
ALTER TABLE public.linkedin_action_log ADD COLUMN IF NOT EXISTS created_at timestamptz DEFAULT now();
ALTER TABLE public.campaign_sequence_actions ADD COLUMN IF NOT EXISTS last_error text;
ALTER TABLE public.campaign_sequence_actions ADD COLUMN IF NOT EXISTS updated_at timestamptz DEFAULT now();

-- 542's columns are there with their defaults.
SELECT pg_temp.is((SELECT count(*) FROM information_schema.columns WHERE table_schema = 'public'
  AND table_name = 'linkedin_accounts' AND column_name IN ('invite_hold_until', 'invite_refusals_in_row',
  'invite_stopped_at', 'invite_hold_tried', 'seat_free_readings', 'seat_ended_at', 'intake_paused_at')) = 7,
  'the seven columns exist');
SELECT pg_temp.is(EXISTS (SELECT 1 FROM pg_enum e JOIN pg_type t ON t.oid = e.enumtypid
  WHERE t.typname = 'task_type' AND e.enumlabel = 'linkedin_notice'), 'task_type has linkedin_notice');

INSERT INTO public.organization (id, name) VALUES ('org_li_a', 'Li A'), ('org_other', 'Other') ON CONFLICT DO NOTHING;

-- Accounts: user A has an old disconnected row and an active row of one profile; user B has two active rows.
INSERT INTO public.linkedin_accounts (id, organization_id, user_id, unipile_account_id, status, connected_at, created_at)
VALUES
  ('a5420000-0000-4000-8000-000000000001', 'org_li_a', 'user_li_a', 'uni_old', 'disconnected', now() - interval '200 days', now() - interval '200 days'),
  ('a5420000-0000-4000-8000-000000000002', 'org_li_a', 'user_li_a', 'uni_new', 'active', now() - interval '200 days', now() - interval '3 days'),
  ('a5420000-0000-4000-8000-000000000003', 'org_li_a', 'user_li_b', 'uni_b1', 'active', now() - interval '3 days', now() - interval '3 days'),
  ('a5420000-0000-4000-8000-000000000004', 'org_li_a', 'user_li_b', 'uni_b2', 'active', now() - interval '100 days', now() - interval '100 days'),
  ('a5420000-0000-4000-8000-000000000005', 'org_li_a', 'user_li_c', 'uni_c', 'credentials_expired', now() - interval '100 days', now());

-- The rows of one profile: the old row follows the user's one active row, both ways; two active rows stand alone.
SELECT pg_temp.is(public.linkedin_profile_account_ids('a5420000-0000-4000-8000-000000000002')
  = ARRAY['a5420000-0000-4000-8000-000000000002', 'a5420000-0000-4000-8000-000000000001']::uuid[], 'active row + old row');
SELECT pg_temp.is((public.linkedin_profile_account_ids('a5420000-0000-4000-8000-000000000001'))[1]
  = 'a5420000-0000-4000-8000-000000000002'::uuid, 'the old row leads to the active row first');
SELECT pg_temp.is(public.linkedin_profile_account_ids('a5420000-0000-4000-8000-000000000003')
  = ARRAY['a5420000-0000-4000-8000-000000000003']::uuid[], 'two active rows: each alone');
SELECT pg_temp.is(public.linkedin_profile_account_ids('a5420000-0000-4000-8000-000000000005')
  = ARRAY['a5420000-0000-4000-8000-000000000005']::uuid[], 'another state: alone');
SELECT pg_temp.is(cardinality(public.linkedin_profile_account_ids('a5420000-0000-4000-8000-0000000000ff')) = 0, 'unknown row');

-- The pace: 100 by default (the warm-up follows the profile's oldest connection, so a reconnect does not restart it);
-- a young profile 25 (5 a day); a set daily cap; a free owner-profile reading 10; an account-object reading stays 100.
SELECT pg_temp.is(public.linkedin_profile_weekly_pace('a5420000-0000-4000-8000-000000000002') = 100, 'pace 100, reconnect keeps age');
SELECT pg_temp.is(public.linkedin_profile_weekly_pace('a5420000-0000-4000-8000-000000000003') = 25, 'warm-up week 1: 25');
UPDATE public.linkedin_accounts SET daily_invite_cap = 8 WHERE id = 'a5420000-0000-4000-8000-000000000004';
SELECT pg_temp.is(public.linkedin_profile_weekly_pace('a5420000-0000-4000-8000-000000000004') = 40, 'a set cap of 8 a day: 40');
UPDATE public.linkedin_accounts SET capabilities = '{"source":"unipile_owner_profile","salesNavigator":false,"recruiter":false,"premium":false,"premiumFeatures":[],"checkedAt":"2026-12-08T00:00:00Z"}'
 WHERE id = 'a5420000-0000-4000-8000-000000000002';
SELECT pg_temp.is(public.linkedin_profile_weekly_pace('a5420000-0000-4000-8000-000000000002') = 10, 'free reading: 10');
UPDATE public.linkedin_accounts SET capabilities = '{"source":"unipile_account","salesNavigator":false,"recruiter":false,"premium":false,"premiumFeatures":[],"checkedAt":"2026-12-08T00:00:00Z"}'
 WHERE id = 'a5420000-0000-4000-8000-000000000002';
SELECT pg_temp.is(public.linkedin_profile_weekly_pace('a5420000-0000-4000-8000-000000000002') = 100, 'account object: unknown, 100');

-- Plays on the profile: one active (on the old row id, it still counts), one paused, one email-only on no profile.
INSERT INTO public.campaigns (id, organization_id, linkedin_account_id, status) VALUES
  ('c5420000-0000-4000-8000-000000000001', 'org_li_a', 'a5420000-0000-4000-8000-000000000001', 'active'),
  ('c5420000-0000-4000-8000-000000000002', 'org_li_a', 'a5420000-0000-4000-8000-000000000002', 'paused'),
  ('c5420000-0000-4000-8000-000000000003', 'org_li_a', NULL, 'active');

-- Tasks of the active play: 3 queued invitations, 1 waiting for the renewal, 2 for review, 1 queued message.
INSERT INTO public.tasks (organization_id, campaign_id, status, task_type, metadata) VALUES
  ('org_li_a', 'c5420000-0000-4000-8000-000000000001', 'scheduled', 'review_draft', '{"channel":"linkedin","linkedin_action_type":"invitation","unipile_account_id":"uni_new","li_dispatch_at":"2026-01-01T00:00:00.000Z"}'),
  ('org_li_a', 'c5420000-0000-4000-8000-000000000001', 'scheduled', 'review_draft', '{"channel":"linkedin","linkedin_action_type":"invitation","unipile_account_id":"uni_new","li_dispatch_at":"2026-01-01T00:00:00.000Z"}'),
  ('org_li_a', 'c5420000-0000-4000-8000-000000000001', 'scheduled', 'review_draft', '{"channel":"linkedin","linkedin_action_type":"invitation","unipile_account_id":"uni_old","li_dispatch_at":"2026-01-01T00:00:00.000Z"}'),
  ('org_li_a', 'c5420000-0000-4000-8000-000000000001', 'scheduled', 'review_draft', '{"channel":"linkedin","linkedin_action_type":"invitation","unipile_account_id":"uni_new","li_wait_reason":"seat_renewal","li_dispatch_at":"2026-01-01T00:00:00.000Z"}'),
  ('org_li_a', 'c5420000-0000-4000-8000-000000000001', 'pending', 'review_draft', '{"channel":"linkedin","linkedin_action_type":"invitation","unipile_account_id":"uni_new"}'),
  ('org_li_a', 'c5420000-0000-4000-8000-000000000001', 'pending', 'review_draft', '{"channel":"linkedin","linkedin_action_type":"invitation","unipile_account_id":"uni_new"}'),
  ('org_li_a', 'c5420000-0000-4000-8000-000000000001', 'scheduled', 'review_draft', '{"channel":"linkedin","linkedin_action_type":"message","unipile_account_id":"uni_new","li_dispatch_at":"2026-01-01T00:00:00.000Z"}'),
  ('org_li_a', 'c5420000-0000-4000-8000-000000000002', 'scheduled', 'review_draft', '{"channel":"linkedin","linkedin_action_type":"invitation","unipile_account_id":"uni_new","li_dispatch_at":"2026-01-01T00:00:00.000Z"}'),
  ('org_li_a', 'c5420000-0000-4000-8000-000000000003', 'scheduled', 'review_draft', '{"channel":"email"}');

-- Journeys and steps not yet written: 2 in the active play, 1 in the paused play.
INSERT INTO public.campaign_contacts (id, campaign_id, contact_id, organization_id, journey_state) VALUES
  ('d5420000-0000-4000-8000-000000000001', 'c5420000-0000-4000-8000-000000000001', gen_random_uuid(), 'org_li_a', 'queued_invite'),
  ('d5420000-0000-4000-8000-000000000002', 'c5420000-0000-4000-8000-000000000001', gen_random_uuid(), 'org_li_a', 'pending'),
  ('d5420000-0000-4000-8000-000000000003', 'c5420000-0000-4000-8000-000000000002', gen_random_uuid(), 'org_li_a', 'queued_invite'),
  ('d5420000-0000-4000-8000-000000000004', 'c5420000-0000-4000-8000-000000000001', gen_random_uuid(), 'org_li_a', 'accepted');
INSERT INTO public.campaign_sequence_actions (campaign_contact_id, action_type, status) VALUES
  ('d5420000-0000-4000-8000-000000000001', 'linkedin_invitation', 'pending'),
  ('d5420000-0000-4000-8000-000000000002', 'linkedin_invitation', 'pending'),
  ('d5420000-0000-4000-8000-000000000003', 'linkedin_invitation', 'pending'),
  ('d5420000-0000-4000-8000-000000000004', 'linkedin_message', 'pending'),
  ('d5420000-0000-4000-8000-000000000004', 'linkedin_invitation', 'executed');

-- Sent this week: 2 from the new row, 1 from the old row, 1 failed, 1 too old, 1 message.
INSERT INTO public.linkedin_action_log (unipile_account_id, action_type, success, created_at) VALUES
  ('uni_new', 'invitation', true, now() - interval '1 day'),
  ('uni_new', 'invitation', true, now() - interval '2 days'),
  ('uni_old', 'invitation', true, now() - interval '3 days'),
  ('uni_new', 'invitation', false, now() - interval '1 day'),
  ('uni_new', 'invitation', true, now() - interval '9 days'),
  ('uni_new', 'message', true, now() - interval '1 day');

DO $$
DECLARE
  q JSONB := public.linkedin_profile_invite_queue('a5420000-0000-4000-8000-000000000002');
BEGIN
  PERFORM pg_temp.is((q->>'queued')::int = 3, 'queued 3 (old row id counts) ' || q::text);
  PERFORM pg_temp.is((q->>'renewal_waiting')::int = 1, 'renewal 1');
  PERFORM pg_temp.is((q->>'review')::int = 2, 'review 2');
  PERFORM pg_temp.is((q->>'undrafted')::int = 2, 'undrafted 2');
  PERFORM pg_temp.is((q->>'waiting')::int = 8, 'waiting 3 + 2 + 2 + 1');
  PERFORM pg_temp.is((q->>'paused_waiting')::int = 2, 'paused: 1 task + 1 step');
  PERFORM pg_temp.is((q->>'active_plays')::int = 1, 'one active play');
  PERFORM pg_temp.is((q->>'sent_7d')::int = 3, 'sent 3 in 7 days across both rows');
  PERFORM pg_temp.is((q->>'weekly_pace')::int = 100, 'pace 100');
  PERFORM pg_temp.is((q->>'weeks')::numeric = 0.1, 'weeks 0.1');
  PERFORM pg_temp.is(q->>'hold_until' IS NULL, 'no hold');
END;
$$;

-- Intake: pace 25 for user B's young row with nothing waiting: not paused. Then a pace of 3 (a daily cap of 0.6 is not
-- possible, so a cap of 1 a day = 5 a week) with 8 waiting on A: over 2 weeks (10)? no; a cap of 0 gives pace 0.
UPDATE public.linkedin_accounts SET daily_invite_cap = 1 WHERE id = 'a5420000-0000-4000-8000-000000000002';
DO $$
DECLARE
  r JSONB;
BEGIN
  -- pace 5: 8 waiting is under 2 weeks (10): not paused.
  r := public.linkedin_profile_intake_check('a5420000-0000-4000-8000-000000000002');
  PERFORM pg_temp.is((r->>'intake_paused')::boolean = FALSE AND (r->>'weekly_pace')::int = 5, '8 of pace 5: runs ' || r::text);
END;
$$;
-- Three more for review: 11 waiting > 10: paused, on both rows of the profile.
INSERT INTO public.tasks (organization_id, campaign_id, status, task_type, metadata)
SELECT 'org_li_a', 'c5420000-0000-4000-8000-000000000001', 'pending', 'review_draft',
       '{"channel":"linkedin","linkedin_action_type":"invitation","unipile_account_id":"uni_new"}'
  FROM generate_series(1, 3);
DO $$
DECLARE
  r JSONB;
BEGIN
  r := public.linkedin_profile_intake_check('a5420000-0000-4000-8000-000000000002');
  PERFORM pg_temp.is((r->>'intake_paused')::boolean AND (r->>'intake_changed')::boolean, '11 > 10: paused ' || r::text);
  PERFORM pg_temp.is((SELECT count(*) FROM public.linkedin_accounts WHERE intake_paused_at IS NOT NULL
    AND id IN ('a5420000-0000-4000-8000-000000000001', 'a5420000-0000-4000-8000-000000000002')) = 2, 'both rows marked');
END;
$$;
-- Down to 6 (still 1 week or more): stays paused. Down to 4 (under 1 week): starts again.
UPDATE public.tasks SET status = 'completed' WHERE id IN (SELECT id FROM public.tasks WHERE status = 'pending'
  AND campaign_id = 'c5420000-0000-4000-8000-000000000001' LIMIT 5);
DO $$
DECLARE
  r JSONB;
BEGIN
  r := public.linkedin_profile_intake_check('a5420000-0000-4000-8000-000000000002');
  PERFORM pg_temp.is((r->>'waiting')::int = 6 AND (r->>'intake_paused')::boolean AND NOT (r->>'intake_changed')::boolean,
    '6 of 5: still paused ' || r::text);
END;
$$;
UPDATE public.campaign_sequence_actions SET status = 'executed' WHERE campaign_contact_id IN
  ('d5420000-0000-4000-8000-000000000001', 'd5420000-0000-4000-8000-000000000002') AND action_type = 'linkedin_invitation';
DO $$
DECLARE
  r JSONB;
BEGIN
  r := public.linkedin_profile_intake_check('a5420000-0000-4000-8000-000000000002');
  PERFORM pg_temp.is((r->>'waiting')::int = 4 AND NOT (r->>'intake_paused')::boolean, '4 of 5: runs again ' || r::text);
  PERFORM pg_temp.is((SELECT count(*) FROM public.linkedin_accounts WHERE intake_paused_at IS NOT NULL) = 0, 'cleared');
END;
$$;
UPDATE public.linkedin_accounts SET daily_invite_cap = NULL WHERE id = 'a5420000-0000-4000-8000-000000000002';

-- Deferral: the queued invitations of both rows move to the hold's end; the message and an already later one do not.
INSERT INTO public.tasks (organization_id, campaign_id, status, task_type, metadata) VALUES
  ('org_li_a', 'c5420000-0000-4000-8000-000000000001', 'scheduled', 'review_draft', '{"channel":"linkedin","linkedin_action_type":"invitation","unipile_account_id":"uni_new","li_dispatch_at":"2099-01-01T00:00:00.000Z"}');
DO $$
DECLARE
  n INTEGER;
  v_until TEXT := public.linkedin_iso_time('2030-06-01 10:00:00+00');
BEGIN
  PERFORM pg_temp.is(v_until = '2030-06-01T10:00:00.000Z', 'iso time as the app writes it: ' || v_until);
  n := public.linkedin_defer_profile_invitations(ARRAY['uni_new', 'uni_old'], '2030-06-01 10:00:00+00', 'profile_hold');
  -- the 3 queued, the renewal one, the paused play's one (all invitations of the profile); not the 2099 one, not the message
  PERFORM pg_temp.is(n = 5, 'deferred 5, got ' || n);
  PERFORM pg_temp.is((SELECT count(*) FROM public.tasks WHERE metadata->>'li_wait_reason' = 'profile_hold'
    AND metadata->>'li_dispatch_at' = v_until) = 5, 'all five at the hold end');
  PERFORM pg_temp.is((SELECT metadata->>'li_dispatch_at' FROM public.tasks WHERE metadata->>'linkedin_action_type' = 'message')
    = '2026-01-01T00:00:00.000Z', 'the message is not touched');
  n := public.linkedin_release_profile_invitations(ARRAY['uni_new', 'uni_old'], 'profile_hold', 0);
  PERFORM pg_temp.is(n = 5, 'released 5');
  PERFORM pg_temp.is((SELECT count(*) FROM public.tasks WHERE metadata ? 'li_wait_reason'
    AND metadata->>'li_wait_reason' = 'profile_hold') = 0, 'reason removed');
  PERFORM pg_temp.is((SELECT count(*) FROM public.tasks WHERE metadata->>'li_dispatch_at' <= public.linkedin_iso_time(now())
    AND metadata->>'linkedin_action_type' = 'invitation' AND status = 'scheduled') >= 5, 'due now');
END;
$$;

-- A paused play waits until its resume, and is released by it.
DO $$
DECLARE
  n INTEGER;
BEGIN
  n := public.linkedin_defer_campaign_tasks('c5420000-0000-4000-8000-000000000002', now() + interval '1 day', 'play_paused');
  PERFORM pg_temp.is(n = 1, 'paused play: 1 deferred, got ' || n);
  n := public.linkedin_release_campaign_tasks('c5420000-0000-4000-8000-000000000002', 'play_paused', 0);
  PERFORM pg_temp.is(n = 1, 'resume releases 1');
END;
$$;

-- Decision 10: cancel the waiting invitations of the paused play: its invitation task and step, the journey waiting for it.
-- A message step and an accepted journey are not touched; another workspace cannot.
DO $$
DECLARE
  r JSONB;
BEGIN
  r := public.linkedin_cancel_waiting_invitations('c5420000-0000-4000-8000-000000000002', 'org_other');
  PERFORM pg_temp.is((r->>'ok')::boolean = FALSE, 'another workspace: refused');
  r := public.linkedin_cancel_waiting_invitations('c5420000-0000-4000-8000-000000000002', 'org_li_a');
  PERFORM pg_temp.is((r->>'tasks')::int = 1 AND (r->>'steps')::int = 1 AND (r->>'journeys')::int = 1, 'cancelled ' || r::text);
  PERFORM pg_temp.is((SELECT journey_state FROM public.campaign_contacts WHERE id = 'd5420000-0000-4000-8000-000000000003')
    = 'cancelled', 'journey ended');
  PERFORM pg_temp.is((SELECT state_metadata->>'cancel_reason' FROM public.campaign_contacts
    WHERE id = 'd5420000-0000-4000-8000-000000000003') = 'waiting_invitation_cancelled', 'its own reason');
  r := public.linkedin_cancel_waiting_invitations('c5420000-0000-4000-8000-000000000001', 'org_li_a');
  PERFORM pg_temp.is((SELECT status FROM public.campaign_sequence_actions WHERE campaign_contact_id =
    'd5420000-0000-4000-8000-000000000004' AND action_type = 'linkedin_message') = 'pending', 'a message step stays');
  PERFORM pg_temp.is((SELECT journey_state FROM public.campaign_contacts WHERE id = 'd5420000-0000-4000-8000-000000000004')
    = 'accepted', 'an accepted person stays');
  PERFORM pg_temp.is((SELECT count(*) FROM public.tasks WHERE campaign_id = 'c5420000-0000-4000-8000-000000000001'
    AND metadata->>'linkedin_action_type' = 'message' AND status = 'scheduled') = 1, 'the queued message stays');
END;
$$;

ROLLBACK;
\echo 'linkedin-account-holds-contract: all passed'
