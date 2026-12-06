-- 524 (CRM deal owner, cut 1): only the columns crm_member_touches, crm_account_map and crm_person_touches read, on top of the
-- CRM core and import fixtures. A disposable database only; never run against a deployed database.
CREATE TABLE IF NOT EXISTS public.linkedin_accounts (
  id uuid PRIMARY KEY DEFAULT gen_random_uuid(),
  organization_id text NOT NULL,
  user_id text NOT NULL
);
CREATE TABLE IF NOT EXISTS public.linkedin_threads (
  id uuid PRIMARY KEY DEFAULT gen_random_uuid(),
  organization_id text NOT NULL,
  owner_user_id text NOT NULL,
  linkedin_account_id uuid,
  contact_id uuid,
  unipile_chat_id text NOT NULL UNIQUE,
  last_message_at timestamptz,
  last_direction text CHECK (last_direction IN ('inbound', 'outbound')),
  relation_state text
);
CREATE TABLE IF NOT EXISTS public.linkedin_messages (
  id uuid PRIMARY KEY DEFAULT gen_random_uuid(),
  organization_id text NOT NULL,
  user_id text NOT NULL,
  unipile_chat_id text,
  direction text NOT NULL CHECK (direction IN ('inbound', 'outbound')),
  occurred_at timestamptz NOT NULL DEFAULT now()
);
CREATE TABLE IF NOT EXISTS public.conversations (
  id uuid PRIMARY KEY DEFAULT gen_random_uuid(),
  contact_id uuid NOT NULL,
  organization_id text NOT NULL,
  user_id text,
  channel_type text NOT NULL DEFAULT 'email',
  last_message_at timestamptz DEFAULT now()
);
ALTER TABLE public.contacts
  ADD COLUMN IF NOT EXISTS linkedin_signals jsonb DEFAULT '{}'::jsonb,
  ADD COLUMN IF NOT EXISTS last_reply_at timestamptz,
  ADD COLUMN IF NOT EXISTS last_reply_sentiment text;
ALTER TABLE public.tasks ADD COLUMN IF NOT EXISTS due_date timestamptz;
