-- ============================================================
-- Migration: 505_crm-providers
-- Date:      2026-12-02
-- Purpose:   Borce's binding rule of 2026-12-02 (LANES_CRM_COMMON: one normalization layer, connectors on top): no vendor
--            list in a SQL function. A connector's SQL registry is one row of crm_providers.
--              1. crm_providers (provider, display_name, is_crm), seeded csv, pipedrive, hubspot. Service role only.
--              2. crm_provider_is_crm(provider): a system of record Sellton syncs with (csv is not). False when unknown.
--              3. crm_provider_display_name(provider) (503): now the table's display name.
--              4. crm_connections.provider references crm_providers; 481's CHECK of three names goes.
--              5. The six functions that held ('pipedrive', 'hubspot') read (2): crm_deal_is_synced (474),
--                 crm_tombstone_links and crm_connect (501), crm_outbox_sweep and crm_record_links (502), and
--                 crm_aged_open_deals (504), which joins the table itself (a list read: no function call per deal). Every
--                 other byte of their bodies is the one of the named migration.
--            A new connector adds one row here and its adapter; no function changes.
-- Projects:  selltonai-database/supabase (owner); selltonai and selltonai-modal may read crm_providers.
-- Contract:  Behaviour is the same for csv, pipedrive and hubspot. docs/CONTRACT_CRM.md 9.7.
-- Depends:   474, 481, 501, 502, 503, 504 (crm_aged_open_deals). 504 does not redefine crm_deal_is_synced, and its
--            project_contact_to_crm_deal is not touched here.
-- Rollback:  rollback/505_crm-providers.rollback.sql
-- ============================================================

SET LOCAL lock_timeout = '10s';

-- 1. The registry -----------------------------------------------------------------------------------------------------
CREATE TABLE IF NOT EXISTS public.crm_providers (
  provider     text PRIMARY KEY,
  display_name text NOT NULL,
  is_crm       boolean NOT NULL,
  created_at   timestamptz NOT NULL DEFAULT now(),
  CONSTRAINT crm_providers_provider_check CHECK (provider ~ '^[a-z][a-z0-9_]{1,40}$'),
  CONSTRAINT crm_providers_display_name_check CHECK (btrim(display_name) <> '' AND length(display_name) <= 40)
);
COMMENT ON TABLE public.crm_providers IS
  'The connectors Sellton knows (binding rule 2026-12-02): one row per connector; is_crm = a system of record Sellton syncs with (csv is not).';

ALTER TABLE public.crm_providers ENABLE ROW LEVEL SECURITY;
REVOKE ALL ON TABLE public.crm_providers FROM anon, authenticated;
GRANT ALL ON TABLE public.crm_providers TO service_role;

INSERT INTO public.crm_providers (provider, display_name, is_crm) VALUES
  ('csv', 'CSV', false), ('pipedrive', 'Pipedrive', true), ('hubspot', 'HubSpot', true)
ON CONFLICT (provider) DO NOTHING;

-- 2. and 3. The two reads ------------------------------------------------------------------------------------------------
CREATE OR REPLACE FUNCTION public.crm_provider_is_crm(p_provider text)
RETURNS boolean
LANGUAGE sql
STABLE
SECURITY DEFINER
SET search_path = public, pg_temp
AS $$
  SELECT EXISTS (SELECT 1 FROM public.crm_providers p WHERE p.provider = p_provider AND p.is_crm);
$$;

CREATE OR REPLACE FUNCTION public.crm_provider_display_name(p_provider text)
RETURNS text
LANGUAGE sql
STABLE
SECURITY DEFINER
SET search_path = public, pg_temp
AS $$
  SELECT p.display_name FROM public.crm_providers p WHERE p.provider = btrim(p_provider);
$$;

REVOKE ALL ON FUNCTION public.crm_provider_is_crm(text) FROM PUBLIC, anon, authenticated;
REVOKE ALL ON FUNCTION public.crm_provider_display_name(text) FROM PUBLIC, anon, authenticated;
GRANT EXECUTE ON FUNCTION public.crm_provider_is_crm(text) TO service_role;
GRANT EXECUTE ON FUNCTION public.crm_provider_display_name(text) TO service_role;

-- 4. crm_connections.provider -----------------------------------------------------------------------------------------------
ALTER TABLE public.crm_connections DROP CONSTRAINT IF EXISTS crm_connections_provider_fkey;
ALTER TABLE public.crm_connections
  ADD CONSTRAINT crm_connections_provider_fkey FOREIGN KEY (provider) REFERENCES public.crm_providers(provider);
ALTER TABLE public.crm_connections DROP CONSTRAINT IF EXISTS crm_connections_provider_check;

-- 5. The functions ----------------------------------------------------------------------------------------------------------
-- crm_deal_is_synced: 474's body, the list replaced
CREATE OR REPLACE FUNCTION public.crm_deal_is_synced(p_organization_id TEXT, p_deal_id UUID)
RETURNS BOOLEAN
LANGUAGE sql
STABLE
SECURITY DEFINER
SET search_path = public, pg_temp
AS $$
  SELECT EXISTS (
    SELECT 1
    FROM public.crm_external_ids e
    JOIN public.crm_connections c ON c.id = e.connection_id AND c.organization_id = e.organization_id
    WHERE e.organization_id = p_organization_id
      AND e.object = 'deal'
      AND e.sellton_id = p_deal_id
      AND e.remote_deleted_at IS NULL
      AND public.crm_provider_is_crm(c.provider)
      AND c.status <> 'disconnected'
  );
$$;

-- crm_tombstone_links: 501's body, the list replaced
CREATE OR REPLACE FUNCTION public.crm_tombstone_links()
RETURNS trigger
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = public, pg_temp
AS $$
BEGIN
  BEGIN
    UPDATE public.crm_external_ids x
       SET tombstoned_at = now(), updated_at = now()
      FROM old_rows o, public.crm_connections c
     WHERE x.organization_id = o.organization_id
       AND x.object = TG_ARGV[0]
       AND x.sellton_id = o.id
       AND x.tombstoned_at IS NULL
       AND c.id = x.connection_id
       AND public.crm_provider_is_crm(c.provider);
  EXCEPTION WHEN OTHERS THEN
    RAISE WARNING 'crm_tombstone_links(%): % %', TG_ARGV[0], SQLSTATE, SQLERRM;
  END;
  RETURN NULL;
END;
$$;

-- crm_connect: 501's body, the list replaced
CREATE OR REPLACE FUNCTION public.crm_connect(
  p_organization_id   text,
  p_provider          text,
  p_remote_account_id text,
  p_auth_type         text,
  p_settings          jsonb,
  p_actor_user_id     text
) RETURNS public.crm_connections
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = public, pg_temp
AS $$
DECLARE
  v public.crm_connections;
  v_settings jsonb := COALESCE(p_settings, '{}'::jsonb);
BEGIN
  IF NOT public.crm_provider_is_crm(p_provider) OR NULLIF(btrim(p_remote_account_id), '') IS NULL
     OR p_auth_type NOT IN ('api_token', 'oauth') OR jsonb_typeof(v_settings) <> 'object' THEN
    RAISE EXCEPTION 'crm_connect: provider, remote account and auth type are required' USING ERRCODE = '22023';
  END IF;
  IF NOT EXISTS (SELECT 1 FROM public.organization o WHERE o.id = p_organization_id) THEN
    RAISE EXCEPTION 'crm_connect: no such workspace' USING ERRCODE = 'P0002';
  END IF;
  PERFORM pg_advisory_xact_lock(hashtext('crm_connect:' || p_organization_id || ':' || p_provider));

  SELECT * INTO v FROM public.crm_connections c
   WHERE c.organization_id = p_organization_id AND c.provider = p_provider AND c.status <> 'disconnected';
  IF v.id IS NOT NULL AND v.remote_account_id IS DISTINCT FROM p_remote_account_id THEN
    RAISE EXCEPTION 'crm_connect: the workspace is connected to another account'
      USING ERRCODE = '55000', DETAIL = 'other_account_connected';
  END IF;
  IF v.id IS NULL THEN
    -- D37: the same remote account connected before: its row (and its links) come back
    SELECT * INTO v FROM public.crm_connections c
     WHERE c.organization_id = p_organization_id AND c.provider = p_provider AND c.status = 'disconnected'
       AND c.remote_account_id = p_remote_account_id
     ORDER BY c.disconnected_at DESC NULLS LAST, c.created_at DESC
     LIMIT 1;
  END IF;

  IF v.id IS NOT NULL THEN
    UPDATE public.crm_connections c
       SET status = 'active', disconnected_at = NULL, auth_type = p_auth_type, last_error = NULL,
           settings = c.settings || v_settings, updated_at = now()
     WHERE c.id = v.id
    RETURNING * INTO v;
  ELSE
    INSERT INTO public.crm_connections (organization_id, provider, status, auth_type, remote_account_id, settings,
                                        created_by)
    VALUES (p_organization_id, p_provider, 'active', p_auth_type, p_remote_account_id, v_settings,
            NULLIF(btrim(p_actor_user_id), ''))
    RETURNING * INTO v;
  END IF;
  RETURN v;
END;
$$;

-- crm_outbox_sweep: 502's body, the list replaced
CREATE OR REPLACE FUNCTION public.crm_outbox_sweep(
  p_organization_id text,
  p_connection_id   uuid,
  p_limit           integer DEFAULT 1000
) RETURNS jsonb
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = public, pg_temp
AS $$
DECLARE
  v_conn public.crm_connections := public.crm_connection_of(p_organization_id, p_connection_id);
  v_rows jsonb;
BEGIN
  IF v_conn.status <> 'active' OR NOT public.crm_provider_is_crm(v_conn.provider) THEN
    RETURN jsonb_build_object('added', 0, 'dropped', 0, 'job_queued', false);
  END IF;
  WITH changed AS (
    SELECT x.object, x.sellton_id, r.updated_at
      FROM public.crm_external_ids x
      JOIN LATERAL (
        SELECT d.updated_at FROM public.deals d
         WHERE x.object = 'deal' AND d.id = x.sellton_id AND d.organization_id = p_organization_id
        UNION ALL
        SELECT c.updated_at FROM public.companies c
         WHERE x.object = 'company' AND c.id = x.sellton_id AND c.organization_id = p_organization_id
        UNION ALL
        SELECT ct.updated_at FROM public.contacts ct
         WHERE x.object = 'person' AND ct.id = x.sellton_id AND ct.organization_id = p_organization_id
      ) r ON true
     WHERE x.connection_id = p_connection_id AND x.organization_id = p_organization_id
       AND x.object IN ('deal', 'company', 'person')
       AND x.tombstoned_at IS NULL AND x.remote_deleted_at IS NULL
       AND r.updated_at > GREATEST(x.created_at, COALESCE(x.last_pulled_at, x.created_at),
                                   COALESCE(x.last_pushed_at, x.created_at)) + interval '1 minute'
       AND NOT EXISTS (SELECT 1 FROM public.crm_sync_outbox o
                        WHERE o.connection_id = p_connection_id AND o.object = x.object
                          AND o.sellton_id = x.sellton_id AND o.status IN ('waiting', 'in_flight'))
     ORDER BY r.updated_at
     LIMIT LEAST(GREATEST(COALESCE(p_limit, 1000), 1), 1000)
  ), unlinked AS (
    -- D21: a deal made in Sellton (by a person or by a reply) in the connection's push pipeline, not yet linked
    SELECT 'deal'::text AS object, d.id AS sellton_id
      FROM public.deals d
     WHERE d.organization_id = p_organization_id
       AND d.pipeline_id::text = v_conn.settings->>'push_pipeline_id'
       AND d.source_kind IS DISTINCT FROM 'crm_sync'
       AND d.created_at > v_conn.created_at
       AND NOT EXISTS (SELECT 1 FROM public.crm_external_ids x
                        WHERE x.organization_id = p_organization_id AND x.object = 'deal' AND x.sellton_id = d.id
                          AND x.connection_id = p_connection_id)
       AND NOT EXISTS (SELECT 1 FROM public.crm_sync_outbox o
                        WHERE o.connection_id = p_connection_id AND o.object = 'deal' AND o.sellton_id = d.id
                          AND o.status IN ('waiting', 'in_flight', 'failed'))
     ORDER BY d.created_at
     LIMIT LEAST(GREATEST(COALESCE(p_limit, 1000), 1), 1000)
  )
  SELECT COALESCE(jsonb_agg(z.row), '[]'::jsonb) INTO v_rows FROM (
    SELECT jsonb_build_object('object', ch.object, 'sellton_id', ch.sellton_id, 'operation', 'update') AS row FROM changed ch
    UNION ALL
    SELECT jsonb_build_object('object', u.object, 'sellton_id', u.sellton_id, 'operation', 'create') FROM unlinked u
  ) z;
  IF jsonb_array_length(v_rows) = 0 THEN
    RETURN jsonb_build_object('added', 0, 'dropped', 0, 'job_queued', false);
  END IF;
  RETURN public.crm_outbox_add(p_organization_id, p_connection_id, v_rows);
END;
$$;

-- crm_record_links: 502's body, the list replaced
CREATE OR REPLACE FUNCTION public.crm_record_links(
  p_organization_id text,
  p_object          text,
  p_sellton_ids     uuid[]
) RETURNS TABLE (sellton_id uuid, connection_id uuid, provider text, remote_id text, remote_owner_id text,
                 remote_owner_name text, owner_paired boolean, owner_frozen_at timestamptz,
                 remote_deleted_at timestamptz, archived_remote_at timestamptz)
LANGUAGE sql
STABLE
SECURITY DEFINER
SET search_path = public, pg_temp
AS $$
  SELECT x.sellton_id, x.connection_id, c.provider, x.remote_id, x.remote_owner_id, p.name,
         p.sellton_user_id IS NOT NULL, x.owner_frozen_at, x.remote_deleted_at, x.archived_remote_at
    FROM public.crm_external_ids x
    JOIN public.crm_connections c ON c.id = x.connection_id AND c.status <> 'disconnected'
         AND public.crm_provider_is_crm(c.provider)
    LEFT JOIN public.crm_user_pairs p ON p.connection_id = x.connection_id AND p.remote_user_id = x.remote_owner_id
   WHERE x.organization_id = p_organization_id AND x.object = p_object
     AND x.sellton_id = ANY (COALESCE(p_sellton_ids[1:500], '{}'::uuid[]))
     AND x.tombstoned_at IS NULL
   ORDER BY x.sellton_id, x.id
$$;

-- crm_aged_open_deals: 504's body, the list replaced
CREATE OR REPLACE FUNCTION public.crm_aged_open_deals(
  p_organization_ids TEXT[],
  p_cutoff TIMESTAMPTZ,
  p_limit INTEGER DEFAULT 200,
  p_pipeline_id UUID DEFAULT NULL,
  p_linked BOOLEAN DEFAULT FALSE
)
RETURNS TABLE (
  id UUID,
  organization_id TEXT,
  company_id UUID,
  name TEXT,
  stage TEXT,
  owner_user_id TEXT,
  primary_contact_id UUID,
  last_activity_at TIMESTAMPTZ,
  pipeline_id UUID
)
LANGUAGE sql
STABLE
SECURITY DEFINER
SET search_path = public, pg_temp
AS $$
  SELECT d.id, d.organization_id, d.company_id, d.name, d.stage, d.owner_user_id, d.primary_contact_id,
         d.last_activity_at, d.pipeline_id
  FROM public.deals d
  WHERE d.organization_id = ANY (p_organization_ids)
    AND d.closed_at IS NULL
    AND d.last_activity_at < p_cutoff
    AND (p_pipeline_id IS NULL OR d.pipeline_id = p_pipeline_id)
    AND NOT EXISTS (
      SELECT 1 FROM public.pipeline_nurture_prefs p
      WHERE p.organization_id = d.organization_id AND p.pipeline_id = d.pipeline_id
        AND d.last_activity_at >= NOW() - MAKE_INTERVAL(days => p.close_days)
    )
    -- The same rule as crm_deal_is_synced (474).
    AND COALESCE(p_linked, FALSE) = EXISTS (
      SELECT 1
      FROM public.crm_external_ids e
      JOIN public.crm_connections c ON c.id = e.connection_id AND c.organization_id = e.organization_id
      WHERE e.organization_id = d.organization_id
        AND e.object = 'deal'
        AND e.sellton_id = d.id
        AND e.remote_deleted_at IS NULL
        AND EXISTS (SELECT 1 FROM public.crm_providers pr WHERE pr.provider = c.provider AND pr.is_crm)
        AND c.status <> 'disconnected'
    )
    AND (NOT COALESCE(p_linked, FALSE) OR NOT EXISTS (
      SELECT 1 FROM public.deal_activities a
      WHERE a.organization_id = d.organization_id
        AND a.source_event_key = 'crm_sync_guard:aged_close:' || d.id::TEXT
    ))
  ORDER BY d.last_activity_at
  LIMIT LEAST(GREATEST(COALESCE(p_limit, 200), 0), 1000);
$$;

REVOKE ALL ON FUNCTION public.crm_aged_open_deals(TEXT[], TIMESTAMPTZ, INTEGER, UUID, BOOLEAN) FROM PUBLIC, anon, authenticated;
GRANT EXECUTE ON FUNCTION public.crm_aged_open_deals(TEXT[], TIMESTAMPTZ, INTEGER, UUID, BOOLEAN) TO service_role;
