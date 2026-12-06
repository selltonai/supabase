-- ============================================================
-- Migration: 483_crm-imports
-- Date:      2026-12-01
-- Purpose:   PLAN_SELLTON_CRM_AND_CONNECTORS_A_TO_Z_2026_11_30 section 3 (C42 to C46), tasks I-12 and I-13;
--            docs/CONTRACT_CRM.md section 7.3; decision 2 confirmed by Borce 2026-12-01 ("2. defaults").
--              1. crm_imports: one row per CSV import or export of companies, people or deals. An import runs as a
--                 sync run of the workspace's csv connection (481); run_id names that run, and the undo deletes what
--                 the run created (crm_external_ids.created_run_id, 482) and nothing touched since. No import column
--                 on companies, contacts or deals.
--                 Not crm_import_jobs: that table needs a list (252), and the list import stays as it is (C42).
-- Projects:  selltonai-database/supabase (owner); selltonai-modal (the csv_import and csv_export jobs, I-12, I-13)
--            and selltonai (api/deals/import, api/deals/export) read and write it with the service role.
-- Contract:  Additive. One new table. No function yet (the undo function comes with I-12).
-- Depends:   481 (crm_sync_runs).
-- Rollback:  rollback/483_crm-imports.rollback.sql
-- ============================================================

SET LOCAL lock_timeout = '10s';

CREATE TABLE IF NOT EXISTS public.crm_imports (
  id              uuid PRIMARY KEY DEFAULT gen_random_uuid(),
  organization_id text NOT NULL REFERENCES public.organization(id) ON DELETE CASCADE,
  kind            text NOT NULL,
  object          text NOT NULL,
  status          text NOT NULL DEFAULT 'waiting',
  file_path       text,
  file_name       text,
  mapping         jsonb NOT NULL DEFAULT '{}'::jsonb,
  value_map       jsonb NOT NULL DEFAULT '{}'::jsonb,
  options         jsonb NOT NULL DEFAULT '{}'::jsonb,
  counts          jsonb NOT NULL DEFAULT '{}'::jsonb,
  run_id          uuid REFERENCES public.crm_sync_runs(id) ON DELETE SET NULL,
  job_id          uuid REFERENCES public.crm_jobs(id) ON DELETE SET NULL,
  result_path     text,
  error_code      text,
  undo_until      timestamptz,
  undone_at       timestamptz,
  created_by      text,
  created_at      timestamptz NOT NULL DEFAULT now(),
  updated_at      timestamptz NOT NULL DEFAULT now(),
  finished_at     timestamptz,
  CONSTRAINT crm_imports_kind_check CHECK (kind IN ('import', 'export')),
  CONSTRAINT crm_imports_object_check CHECK (object IN ('company', 'person', 'deal')),
  CONSTRAINT crm_imports_status_check CHECK (status IN ('waiting', 'running', 'done', 'failed', 'undone')),
  CONSTRAINT crm_imports_undo_only_import CHECK (kind = 'import' OR (undo_until IS NULL AND undone_at IS NULL))
);

COMMENT ON TABLE public.crm_imports IS
  'One CSV import or export (plan section 3, C42 to C46). An import''s undo reads crm_external_ids.created_run_id of run_id (decision 2).';
COMMENT ON COLUMN public.crm_imports.mapping IS 'CSV column to Sellton field.';
COMMENT ON COLUMN public.crm_imports.value_map IS
  'C43: each pipeline, stage, offer, label, close reason and owner value of the file mapped to an existing id or to "create".';
COMMENT ON COLUMN public.crm_imports.options IS
  'C44: start_follow_ups (bool), signals (bool); export: filters.';
COMMENT ON COLUMN public.crm_imports.result_path IS
  'Storage path of the skipped-rows file (import) or of the export file.';

CREATE INDEX IF NOT EXISTS idx_crm_imports_org_created ON public.crm_imports (organization_id, created_at DESC);
-- C45: at most 3 running imports per workspace (the count read before a new one starts)
CREATE INDEX IF NOT EXISTS idx_crm_imports_org_running
  ON public.crm_imports (organization_id) WHERE status IN ('waiting', 'running');

REVOKE ALL ON TABLE public.crm_imports FROM anon, authenticated;
GRANT ALL ON TABLE public.crm_imports TO service_role;
ALTER TABLE public.crm_imports ENABLE ROW LEVEL SECURITY;
