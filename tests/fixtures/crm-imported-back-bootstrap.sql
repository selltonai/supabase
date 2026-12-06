-- What 517 reads of a company and the CRM fixtures lack, as on stage. A disposable database only.
ALTER TABLE public.companies
  ADD COLUMN IF NOT EXISTS failure_reason text,
  ADD COLUMN IF NOT EXISTS processing_error text,
  ADD COLUMN IF NOT EXISTS retry_attempts integer NOT NULL DEFAULT 0,
  ADD COLUMN IF NOT EXISTS next_retry_at timestamptz,
  ADD COLUMN IF NOT EXISTS deep_research jsonb,
  ADD COLUMN IF NOT EXISTS processing_log jsonb,
  ADD COLUMN IF NOT EXISTS contact_extraction_status text DEFAULT 'extraction_not_started';
