-- The timeline tables and task columns 511 writes, on top of the CRM core fixtures, as full_schema.sql has them. A disposable
-- database only; never run against a deployed database.
DO $$ BEGIN
  CREATE TYPE public.activity_type AS ENUM ('email_sent','email_received','call','meeting','note','task','deal_created','deal_updated',
    'status_change','email_draft_created','email_reply_sent','campaign_added');
EXCEPTION WHEN duplicate_object THEN NULL; END $$;
DO $$ BEGIN
  CREATE TYPE public.company_activity_type AS ENUM ('company_verification_approved','company_verification_declined','note_added',
    'meeting_prepared','contact_added','campaign_added','icp_score_updated','company_updated');
EXCEPTION WHEN duplicate_object THEN NULL; END $$;
CREATE TABLE IF NOT EXISTS public.contact_activities (
  id uuid DEFAULT gen_random_uuid() PRIMARY KEY,
  contact_id uuid NOT NULL REFERENCES public.contacts(id) ON DELETE CASCADE,
  organization_id text NOT NULL REFERENCES public.organization(id) ON DELETE CASCADE,
  user_id text REFERENCES public."user"(id) ON DELETE SET NULL,
  activity_type public.activity_type NOT NULL,
  title text NOT NULL,
  description text,
  metadata jsonb DEFAULT '{}'::jsonb,
  related_to_id uuid,
  related_to_type text,
  occurred_at timestamptz DEFAULT now(),
  created_at timestamptz DEFAULT now(),
  updated_at timestamptz DEFAULT now()
);
CREATE TABLE IF NOT EXISTS public.company_activities (
  id uuid DEFAULT gen_random_uuid() PRIMARY KEY,
  organization_id text NOT NULL REFERENCES public.organization(id) ON DELETE CASCADE,
  company_id uuid NOT NULL REFERENCES public.companies(id) ON DELETE CASCADE,
  contact_id uuid REFERENCES public.contacts(id) ON DELETE SET NULL,
  campaign_id uuid,
  task_id uuid,
  activity_type public.company_activity_type NOT NULL,
  title text NOT NULL,
  description text,
  created_by_user_id text NOT NULL,
  metadata jsonb DEFAULT '{}'::jsonb,
  created_at timestamptz NOT NULL DEFAULT now(),
  updated_at timestamptz NOT NULL DEFAULT now()
);
ALTER TABLE public.tasks
  ADD COLUMN IF NOT EXISTS description text,
  ADD COLUMN IF NOT EXISTS due_date timestamptz,
  ADD COLUMN IF NOT EXISTS completed_at timestamptz,
  ADD COLUMN IF NOT EXISTS completed_by_user_id text,
  ADD COLUMN IF NOT EXISTS created_by_user_id text;
