-- Minimal schema for the CRM core contract tests (456 onward) on a disposable PostgreSQL 15.
-- Only the columns the deal migrations (349, 350, 367, 415, 452) and the CRM core migrations read.
-- Never run against a deployed database.
DO $$ BEGIN CREATE ROLE anon; EXCEPTION WHEN duplicate_object THEN NULL; END $$;
DO $$ BEGIN CREATE ROLE authenticated; EXCEPTION WHEN duplicate_object THEN NULL; END $$;
DO $$ BEGIN CREATE ROLE service_role BYPASSRLS; EXCEPTION WHEN duplicate_object THEN NULL; END $$;

CREATE TYPE public.task_type AS ENUM ('review_draft','meeting','company_verification','email_generation_processing',
  'review_reply','nurture_reminder','linkedin_connect','manual_outreach','call','add_contact','company_signal');
CREATE TYPE public.task_status AS ENUM ('pending','in_progress','completed','cancelled','scheduled','failed','in_review');

CREATE TABLE public.organization (id text PRIMARY KEY, name text);
CREATE TABLE public."user" (id text PRIMARY KEY, created_at timestamptz DEFAULT now(), email text);
CREATE TABLE public.user_organizations (user_id text, organization_id text, role text);
CREATE TABLE public.organization_settings (
  id uuid PRIMARY KEY DEFAULT gen_random_uuid(),
  organization_id text UNIQUE REFERENCES public.organization(id) ON DELETE CASCADE
);
CREATE TABLE public.companies (
  id uuid PRIMARY KEY DEFAULT gen_random_uuid(),
  organization_id text NOT NULL REFERENCES public.organization(id) ON DELETE CASCADE,
  name text,
  assigned_to_user_id text,
  created_at timestamptz DEFAULT now(),
  updated_at timestamptz DEFAULT now()
);
CREATE TABLE public.contacts (
  id uuid PRIMARY KEY DEFAULT gen_random_uuid(),
  organization_id text NOT NULL REFERENCES public.organization(id) ON DELETE CASCADE,
  name text,
  firstname text,
  lastname text,
  email text,
  pipeline_stage text,
  stage_updated_at timestamptz,
  last_incoming_email_at timestamptz,
  assigned_to_user_id text,
  do_not_contact boolean DEFAULT false,
  created_at timestamptz DEFAULT now(),
  updated_at timestamptz DEFAULT now()
);
CREATE TABLE public.company_contacts (
  id uuid PRIMARY KEY DEFAULT gen_random_uuid(),
  organization_id text NOT NULL,
  company_id uuid NOT NULL REFERENCES public.companies(id) ON DELETE CASCADE,
  contact_id uuid NOT NULL REFERENCES public.contacts(id) ON DELETE CASCADE,
  created_at timestamptz DEFAULT now(),
  updated_at timestamptz DEFAULT now()
);
CREATE TABLE public.campaigns (
  id uuid PRIMARY KEY DEFAULT gen_random_uuid(),
  organization_id text NOT NULL REFERENCES public.organization(id) ON DELETE CASCADE,
  user_id text,
  name text
);
CREATE TABLE public.campaign_companies (
  id uuid PRIMARY KEY DEFAULT gen_random_uuid(),
  campaign_id uuid NOT NULL,
  company_id uuid NOT NULL,
  organization_id text NOT NULL
);
CREATE TABLE public.campaign_contacts (
  id uuid PRIMARY KEY DEFAULT gen_random_uuid(),
  campaign_id uuid NOT NULL,
  contact_id uuid NOT NULL,
  organization_id text NOT NULL
);
CREATE TABLE public.contact_notes (
  id uuid PRIMARY KEY DEFAULT gen_random_uuid(),
  contact_id uuid NOT NULL REFERENCES public.contacts(id) ON DELETE CASCADE,
  organization_id text NOT NULL,
  user_id text,
  content text NOT NULL,
  note_type text NOT NULL DEFAULT 'general',
  is_pinned boolean NOT NULL DEFAULT false,
  created_at timestamptz NOT NULL DEFAULT now(),
  updated_at timestamptz NOT NULL DEFAULT now()
);
CREATE TABLE public.tasks (
  id uuid PRIMARY KEY DEFAULT gen_random_uuid(),
  organization_id text,
  title text,
  status public.task_status DEFAULT 'pending',
  contact_id uuid,
  campaign_id uuid,
  company_id uuid,
  deal_id uuid,
  assigned_to_user_id text,
  task_type public.task_type,
  metadata jsonb DEFAULT '{}',
  created_at timestamptz DEFAULT now(),
  updated_at timestamptz DEFAULT now()
);
-- 459, 460 (DB-4): referenced tables.
CREATE TABLE public.organization_files (
  id uuid PRIMARY KEY DEFAULT gen_random_uuid(),
  organization_id text NOT NULL,
  file_name text NOT NULL DEFAULT 'file'
);
CREATE TABLE public.company_signals (brain_signal_id bigint PRIMARY KEY, company_domain text NOT NULL DEFAULT 'x.example.com');
