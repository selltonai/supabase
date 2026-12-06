-- What signal_scope_companies (441, 509) reads and the CRM fixtures lack, as on stage: 421's cursor and company columns,
-- the plays' status, the gate, the lists and the settings. A disposable database only; never run on a deployed one.
ALTER TABLE public.organization_settings ADD COLUMN IF NOT EXISTS general_settings jsonb;
ALTER TABLE public.companies
  ADD COLUMN IF NOT EXISTS linkedin_url text,
  ADD COLUMN IF NOT EXISTS brain_company_id bigint,
  ADD COLUMN IF NOT EXISTS brain_requested_at timestamptz,
  ADD COLUMN IF NOT EXISTS signals_history_read_at timestamptz,
  ADD COLUMN IF NOT EXISTS signals_history_skipped_at timestamptz;
ALTER TABLE public.campaigns
  ADD COLUMN IF NOT EXISTS status text NOT NULL DEFAULT 'draft',
  ADD COLUMN IF NOT EXISTS updated_at timestamptz DEFAULT now();
ALTER TABLE public.campaign_companies ADD COLUMN IF NOT EXISTS blocked_by_icp boolean;
CREATE TABLE IF NOT EXISTS public.brain_signal_cursor (
  environment text PRIMARY KEY, next_after text, updated_at timestamptz NOT NULL DEFAULT now());
CREATE TABLE IF NOT EXISTS public.crm_list_members (
  id uuid PRIMARY KEY DEFAULT gen_random_uuid(), organization_id text NOT NULL, list_id uuid NOT NULL,
  company_id uuid, contact_id uuid);
CREATE INDEX IF NOT EXISTS idx_fixture_campaign_companies_org ON public.campaign_companies (organization_id, campaign_id);
