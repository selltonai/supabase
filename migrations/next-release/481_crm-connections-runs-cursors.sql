-- ============================================================
-- Migration: 481_crm-connections-runs-cursors
-- Date:      2026-12-01
-- Purpose:   PLAN_SELLTON_CRM_AND_CONNECTORS_A_TO_Z_2026_11_30 section 7.2, task I-4; docs/CONTRACT_CRM.md section 9.0
--            and 9.K-I.6; design decisions 1 and 3 confirmed by Borce 2026-12-01 ("2. defaults").
--              1. crm_connections: one per workspace and provider while not disconnected; the `csv` row is made on the
--                 first import (decision 1). The sealed secret columns exist now and stay empty until Pipedrive
--                 (decision 3; the 404 pattern, key CRM_CREDENTIALS_KEY).
--              2. crm_sync_runs: one row per import, poll or reconciliation, with its counts per object.
--              3. crm_sync_cursors: per connection and object, the page cursor, the changed-since watermark, and the
--                 run that pulled the object to its end.
--              4. crm_ensure_csv_connection(p_organization_id): the workspace's csv connection, made once.
-- Projects:  selltonai-database/supabase (owner); selltonai-modal sellton_api/services/crm_connect/store.py and
--            runner.py read and write these tables with the service role.
-- Contract:  Additive. Three new tables, one new function. No change to an existing table.
-- Depends:   public.organization.
-- Rollback:  rollback/481_crm-connections-runs-cursors.rollback.sql
-- ============================================================

SET LOCAL lock_timeout = '10s';

CREATE TABLE IF NOT EXISTS public.crm_connections (
  id                       uuid PRIMARY KEY DEFAULT gen_random_uuid(),
  organization_id          text NOT NULL REFERENCES public.organization(id) ON DELETE CASCADE,
  provider                 text NOT NULL,
  status                   text NOT NULL DEFAULT 'active',
  paused                   boolean NOT NULL DEFAULT false,
  auth_type                text NOT NULL DEFAULT 'none',
  secret_ciphertext        text CHECK (secret_ciphertext IS NULL OR secret_ciphertext LIKE 'v1:%'),
  refresh_token_ciphertext text CHECK (refresh_token_ciphertext IS NULL OR refresh_token_ciphertext LIKE 'v1:%'),
  secret_expires_at        timestamptz,
  remote_account_id        text,
  settings                 jsonb NOT NULL DEFAULT '{}'::jsonb,
  created_by               text,
  last_error               text CHECK (last_error IS NULL OR length(last_error) <= 300),
  created_at               timestamptz NOT NULL DEFAULT now(),
  updated_at               timestamptz NOT NULL DEFAULT now(),
  disconnected_at          timestamptz,
  CONSTRAINT crm_connections_provider_check CHECK (provider IN ('csv', 'pipedrive', 'hubspot')),
  CONSTRAINT crm_connections_status_check CHECK (status IN ('active', 'needs_reconnect', 'disconnected')),
  CONSTRAINT crm_connections_auth_type_check CHECK (auth_type IN ('none', 'api_token', 'oauth')),
  CONSTRAINT crm_connections_csv_has_no_secret CHECK (
    provider <> 'csv' OR (secret_ciphertext IS NULL AND refresh_token_ciphertext IS NULL))
);

COMMENT ON TABLE public.crm_connections IS
  'A workspace''s link to a CRM (plan 7.2). One per workspace and provider while not disconnected. The csv row has no secret.';
COMMENT ON COLUMN public.crm_connections.secret_ciphertext IS
  'AES-256-GCM "v1:<iv b64>:<ciphertext+tag b64>", sealed with CRM_CREDENTIALS_KEY, associated data "<organization_id>:<id>:<provider>" (the 404 pattern). Empty until Pipedrive (decision 3).';
COMMENT ON COLUMN public.crm_connections.settings IS
  'day_budget_override (int or null) for a remote that sends no budget header; the adapter''s own keys (Pipedrive: api_domain, marker_field_keys).';

CREATE UNIQUE INDEX IF NOT EXISTS uq_crm_connections_org_provider_open
  ON public.crm_connections (organization_id, provider) WHERE status <> 'disconnected';

CREATE TABLE IF NOT EXISTS public.crm_sync_runs (
  id              uuid PRIMARY KEY DEFAULT gen_random_uuid(),
  organization_id text NOT NULL REFERENCES public.organization(id) ON DELETE CASCADE,
  connection_id   uuid NOT NULL REFERENCES public.crm_connections(id) ON DELETE CASCADE,
  mode            text NOT NULL,
  objects         text[] NOT NULL DEFAULT '{}'::text[],
  status          text NOT NULL DEFAULT 'running',
  counts          jsonb NOT NULL DEFAULT '{}'::jsonb,
  started_at      timestamptz NOT NULL DEFAULT now(),
  finished_at     timestamptz,
  CONSTRAINT crm_sync_runs_mode_check CHECK (mode IN ('first_import', 'poll', 'reconcile')),
  CONSTRAINT crm_sync_runs_status_check CHECK (status IN ('running', 'done', 'failed')),
  CONSTRAINT crm_sync_runs_objects_check CHECK (objects <@ ARRAY[
    'user', 'company', 'person', 'pipeline', 'stage', 'offer', 'deal', 'deal_line', 'note', 'activity', 'label',
    'close_reason']::text[])
);

COMMENT ON COLUMN public.crm_sync_runs.counts IS
  'Per object: {read, created, matched, updated, unchanged, skipped, issues}.';

CREATE INDEX IF NOT EXISTS idx_crm_sync_runs_connection_started
  ON public.crm_sync_runs (connection_id, started_at DESC);
CREATE INDEX IF NOT EXISTS idx_crm_sync_runs_org_started
  ON public.crm_sync_runs (organization_id, started_at DESC);

CREATE TABLE IF NOT EXISTS public.crm_sync_cursors (
  organization_id text NOT NULL REFERENCES public.organization(id) ON DELETE CASCADE,
  connection_id   uuid NOT NULL REFERENCES public.crm_connections(id) ON DELETE CASCADE,
  object          text NOT NULL,
  cursor          text,
  since_watermark text,
  object_done     boolean NOT NULL DEFAULT false,
  run_id          uuid REFERENCES public.crm_sync_runs(id) ON DELETE SET NULL,
  updated_at      timestamptz NOT NULL DEFAULT now(),
  PRIMARY KEY (connection_id, object),
  CONSTRAINT crm_sync_cursors_object_check CHECK (object IN (
    'user', 'company', 'person', 'pipeline', 'stage', 'offer', 'deal', 'deal_line', 'note', 'activity', 'label',
    'close_reason'))
);

COMMENT ON COLUMN public.crm_sync_cursors.cursor IS
  'The adapter''s next page cursor; NULL once the object is pulled to its end.';
COMMENT ON COLUMN public.crm_sync_cursors.run_id IS
  'The run that wrote the cursor last: with object_done, a call that ran out of time after the last page does not start the object again.';

REVOKE ALL ON TABLE public.crm_connections, public.crm_sync_runs, public.crm_sync_cursors FROM anon, authenticated;
GRANT ALL ON TABLE public.crm_connections, public.crm_sync_runs, public.crm_sync_cursors TO service_role;
ALTER TABLE public.crm_connections ENABLE ROW LEVEL SECURITY;
ALTER TABLE public.crm_sync_runs ENABLE ROW LEVEL SECURITY;
ALTER TABLE public.crm_sync_cursors ENABLE ROW LEVEL SECURITY;

-- ------------------------------------------------------------
-- crm_ensure_csv_connection
-- ------------------------------------------------------------
CREATE OR REPLACE FUNCTION public.crm_ensure_csv_connection(p_organization_id text)
RETURNS SETOF public.crm_connections
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = public, pg_temp
AS $$
DECLARE
  v_row public.crm_connections;
BEGIN
  IF p_organization_id IS NULL OR btrim(p_organization_id) = '' THEN
    RAISE EXCEPTION 'crm_ensure_csv_connection: workspace is required' USING ERRCODE = '22023';
  END IF;

  INSERT INTO public.crm_connections (organization_id, provider, status, auth_type)
  VALUES (p_organization_id, 'csv', 'active', 'none')
  ON CONFLICT (organization_id, provider) WHERE status <> 'disconnected' DO NOTHING
  RETURNING * INTO v_row;

  IF v_row.id IS NULL THEN
    SELECT * INTO v_row FROM public.crm_connections
     WHERE organization_id = p_organization_id AND provider = 'csv' AND status <> 'disconnected'
     LIMIT 1;
  END IF;

  RETURN NEXT v_row;
END;
$$;

REVOKE ALL ON FUNCTION public.crm_ensure_csv_connection(text) FROM PUBLIC, anon, authenticated;
GRANT EXECUTE ON FUNCTION public.crm_ensure_csv_connection(text) TO service_role;
