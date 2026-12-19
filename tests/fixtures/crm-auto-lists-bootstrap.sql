-- What 571 reads and the CRM fixtures lack, as on stage (read 2026-12-19): the list columns, the member source, the keys,
-- the checks and the unique indexes of crm_lists and crm_list_members (migrations 315, 346, 400, 411). The source default
-- here is a fixture's only (stage has none), so the older suites that insert a bare list still run. The three keys of
-- crm_list_members (list, company, contact, all ON DELETE CASCADE on stage) are added by the 571 suite inside its own
-- transaction: older suites insert member rows of made-up lists.
-- A disposable database only; never run on a deployed one.
ALTER TABLE public.crm_lists
  ADD COLUMN IF NOT EXISTS description text,
  ADD COLUMN IF NOT EXISTS source text NOT NULL DEFAULT 'csv_import',
  ADD COLUMN IF NOT EXISTS row_count integer NOT NULL DEFAULT 0,
  ADD COLUMN IF NOT EXISTS created_at timestamptz NOT NULL DEFAULT now(),
  ADD COLUMN IF NOT EXISTS is_existing_connections boolean NOT NULL DEFAULT false,
  ADD COLUMN IF NOT EXISTS user_id text,
  ADD COLUMN IF NOT EXISTS delete_state text,
  ADD COLUMN IF NOT EXISTS campaign_id uuid;
ALTER TABLE public.crm_list_members
  ADD COLUMN IF NOT EXISTS source text NOT NULL DEFAULT 'manual',
  ADD COLUMN IF NOT EXISTS created_at timestamptz NOT NULL DEFAULT now();

DO $$
BEGIN
  ALTER TABLE public.crm_lists ADD CONSTRAINT crm_lists_source_check
    CHECK (source = ANY (ARRAY['csv_import'::text, 'manual'::text, 'campaign_output'::text]));
EXCEPTION WHEN duplicate_object THEN NULL;
END $$;
DO $$
BEGIN
  ALTER TABLE public.crm_list_members ADD CONSTRAINT crm_list_members_source_check
    CHECK (source = ANY (ARRAY['manual'::text, 'campaign_selection'::text, 'play'::text]));
EXCEPTION WHEN duplicate_object THEN NULL;
END $$;
DO $$
BEGIN
  ALTER TABLE public.crm_list_members ADD CONSTRAINT crm_list_members_one_entity_check
    CHECK ((company_id IS NOT NULL AND contact_id IS NULL) OR (company_id IS NULL AND contact_id IS NOT NULL));
EXCEPTION WHEN duplicate_object THEN NULL;
END $$;
CREATE UNIQUE INDEX IF NOT EXISTS idx_crm_list_members_unique_company
  ON public.crm_list_members (list_id, organization_id, company_id) WHERE company_id IS NOT NULL;
CREATE UNIQUE INDEX IF NOT EXISTS idx_crm_list_members_unique_contact
  ON public.crm_list_members (list_id, organization_id, contact_id) WHERE contact_id IS NOT NULL;
