-- What 520 reads and the CRM fixtures lack, as on stage: the list import's tables and three company columns.
-- A disposable database only; never run on a deployed one.
ALTER TABLE public.companies
  ADD COLUMN IF NOT EXISTS deep_research jsonb,
  ADD COLUMN IF NOT EXISTS crm_list_id text;
CREATE TABLE IF NOT EXISTS public.crm_lists (
  id uuid PRIMARY KEY DEFAULT gen_random_uuid(), organization_id text NOT NULL, name text, updated_at timestamptz DEFAULT now());
CREATE TABLE IF NOT EXISTS public.crm_import_jobs (
  id uuid PRIMARY KEY DEFAULT gen_random_uuid(), organization_id text NOT NULL, list_id uuid NOT NULL,
  created_at timestamptz NOT NULL DEFAULT now());
CREATE TABLE IF NOT EXISTS public.crm_raw_records (
  id uuid PRIMARY KEY DEFAULT gen_random_uuid(), organization_id text NOT NULL, list_id uuid NOT NULL,
  extracted_company_id uuid, created_at timestamptz NOT NULL DEFAULT now());
