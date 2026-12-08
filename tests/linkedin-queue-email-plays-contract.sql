\set ON_ERROR_STOP on

-- 544: linkedin_profile_invite_queue counts LinkedIn and mixed plays only. An email-only play bound to the profile is not an
-- active play of it. A disposable database only; everything rolls back.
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
ALTER TABLE public.campaigns ADD COLUMN IF NOT EXISTS channel_strategy text;

INSERT INTO public.organization (id, name) VALUES ('org_q544', 'Q544') ON CONFLICT DO NOTHING;
INSERT INTO public.linkedin_accounts (id, organization_id, user_id, unipile_account_id, status, connected_at, created_at)
VALUES ('a5440000-0000-4000-8000-000000000001', 'org_q544', 'user_q544', 'uni_q544', 'active', now() - interval '100 days', now() - interval '100 days');

INSERT INTO public.campaigns (id, organization_id, linkedin_account_id, status, channel_strategy) VALUES
  ('c5440000-0000-4000-8000-000000000001', 'org_q544', 'a5440000-0000-4000-8000-000000000001', 'active', 'linkedin'),
  ('c5440000-0000-4000-8000-000000000002', 'org_q544', 'a5440000-0000-4000-8000-000000000001', 'active', 'mixed'),
  ('c5440000-0000-4000-8000-000000000003', 'org_q544', 'a5440000-0000-4000-8000-000000000001', 'active', 'email'),
  ('c5440000-0000-4000-8000-000000000004', 'org_q544', 'a5440000-0000-4000-8000-000000000001', 'active', NULL),
  ('c5440000-0000-4000-8000-000000000005', 'org_q544', 'a5440000-0000-4000-8000-000000000001', 'paused', 'email'),
  ('c5440000-0000-4000-8000-000000000006', 'org_q544', 'a5440000-0000-4000-8000-000000000001', 'paused', 'linkedin');

SELECT pg_temp.is((public.linkedin_profile_invite_queue('a5440000-0000-4000-8000-000000000001')->>'active_plays')::int = 2,
  'two active plays: linkedin and mixed; the email and the unset strategy do not count');
SELECT pg_temp.is((public.linkedin_profile_invite_queue('a5440000-0000-4000-8000-000000000001')->>'paused_plays')::int = 1,
  'one paused play: the linkedin one');

ROLLBACK;
\echo 'linkedin-queue-email-plays-contract: all passed'
