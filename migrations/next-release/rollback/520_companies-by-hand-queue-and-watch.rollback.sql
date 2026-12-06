-- Reverses 520: signal_scope_companies is 509's again and everything of 520 goes: the queue with its waiting rows,
-- and the "Watch for signals" of every company (not recoverable). Roll back the app first, then Modal, then this.
SET LOCAL lock_timeout = '10s';

CREATE OR REPLACE FUNCTION public.signal_scope_companies(
  organization_id text,
  include_without_domain boolean DEFAULT false
)
RETURNS TABLE (
  company_id uuid,
  domain text,
  linkedin_url text,
  brain_company_id bigint,
  brain_requested_at timestamptz,
  signals_history_read_at timestamptz,
  signals_history_skipped_at timestamptz
)
LANGUAGE sql
STABLE
SET search_path = public, pg_temp
AS $$
  WITH marked_lists AS (
    SELECT marked.value AS list_id
    FROM public.organization_settings s
    CROSS JOIN LATERAL jsonb_array_elements_text(
      CASE WHEN jsonb_typeof(s.general_settings #> '{signals,list_ids}') = 'array'
           THEN s.general_settings #> '{signals,list_ids}'
           ELSE '[]'::jsonb END
    ) AS marked(value)
    WHERE s.organization_id = signal_scope_companies.organization_id
  ),
  finished_plays_on AS (
    -- 441: the poll has handled the companies of finished plays for this workspace, and the switch is not off.
    SELECT 1 AS on_
    WHERE EXISTS (
            SELECT 1 FROM public.brain_signal_cursor c
            WHERE c.environment = 'finished_plays:' || signal_scope_companies.organization_id
          )
      AND NOT EXISTS (
            SELECT 1 FROM public.organization_settings s
            WHERE s.organization_id = signal_scope_companies.organization_id
              AND s.general_settings #>> '{signals,finished_plays}' = 'false'
          )
  ),
  scope AS (
    -- In an active play. A company the gate blocked in that play is not being worked.
    SELECT pc.company_id
    FROM public.campaign_companies pc
    JOIN public.campaigns p ON p.id = pc.campaign_id
    WHERE pc.organization_id = signal_scope_companies.organization_id
      AND p.status = 'active'
      AND pc.blocked_by_icp IS NOT TRUE
    UNION
    -- 441 (D2, D3): in a finished play changed in the last 6 months, once the workspace is stamped (see above).
    SELECT pc.company_id
    FROM public.campaign_companies pc
    JOIN public.campaigns p ON p.id = pc.campaign_id
    CROSS JOIN finished_plays_on
    WHERE pc.organization_id = signal_scope_companies.organization_id
      AND p.status::text IN ('paused', 'discovery_completed', 'completed', 'fully_completed')
      AND p.updated_at >= now() - interval '6 months'
      AND pc.blocked_by_icp IS NOT TRUE
    UNION
    -- With a deal, open or closed (D1: Won and Lost both stay watched; D4: as long as the deal exists). 509 (C44, D18):
    -- not a deal a CSV import or a CRM sync made; those count through the two branches below. No source counts as before.
    SELECT d.company_id
    FROM public.deals d
    WHERE d.organization_id = signal_scope_companies.organization_id
      AND (d.source_kind IS NULL OR d.source_kind NOT IN ('import', 'crm_sync'))
    UNION
    -- 509 (C44): with a deal made by an import whose tick is on (crm_imports.options.signals), until it is undone.
    SELECT d.company_id
    FROM public.crm_imports i
    JOIN public.crm_external_ids e
      ON e.created_run_id = i.run_id AND e.organization_id = i.organization_id AND e.object = 'deal'
    JOIN public.deals d ON d.id = e.sellton_id AND d.organization_id = e.organization_id
    WHERE i.organization_id = signal_scope_companies.organization_id
      AND i.kind = 'import'
      AND i.status <> 'undone'
      AND i.options ->> 'signals' = 'true'
    UNION
    -- 509 (D18): with a deal linked to a CRM connection whose tick is on (settings.watch_signals), until the
    -- deal is deleted there or the connection is disconnected. A paused connection, or one whose token ran out, keeps it.
    SELECT d.company_id
    FROM public.crm_connections c
    JOIN public.crm_external_ids e
      ON e.connection_id = c.id AND e.organization_id = c.organization_id AND e.object = 'deal'
     AND e.remote_deleted_at IS NULL AND e.tombstoned_at IS NULL
    JOIN public.deals d ON d.id = e.sellton_id AND d.organization_id = e.organization_id
    WHERE c.organization_id = signal_scope_companies.organization_id
      AND c.status <> 'disconnected'
      AND c.settings ->> 'watch_signals' = 'true'
      AND public.crm_provider_is_crm(c.provider)
    UNION
    -- In a list marked in settings, as a company.
    SELECT m.company_id
    FROM public.crm_list_members m
    JOIN marked_lists l ON l.list_id = m.list_id::text
    WHERE m.organization_id = signal_scope_companies.organization_id
      AND m.company_id IS NOT NULL
    UNION
    -- In a list marked in settings, through one of its people.
    SELECT link.company_id
    FROM public.crm_list_members m
    JOIN marked_lists l ON l.list_id = m.list_id::text
    JOIN public.company_contacts link
      ON link.contact_id = m.contact_id AND link.organization_id = m.organization_id
    WHERE m.organization_id = signal_scope_companies.organization_id
      AND m.contact_id IS NOT NULL
  )
  SELECT co.id, co.domain, co.linkedin_url, co.brain_company_id, co.brain_requested_at,
         co.signals_history_read_at, co.signals_history_skipped_at
  FROM scope
  JOIN public.companies co ON co.id = scope.company_id
  WHERE co.organization_id = signal_scope_companies.organization_id
    AND (signal_scope_companies.include_without_domain OR co.domain IS NOT NULL);
$$;

COMMENT ON FUNCTION public.signal_scope_companies(text, boolean) IS
  'The companies a workspace watches for Brain signals (D3): in an active play, in a finished play (paused, discovery_completed, completed, fully_completed) changed in the last 6 months once the poll stamped the workspace and general_settings.signals.finished_plays is not false (441), with a deal (open, Won or Lost, 426) that no CSV import and no CRM sync made, with a deal of a ticked import (crm_imports.options.signals) or of a ticked CRM connection (settings.watch_signals) (509), or in a list marked in general_settings.signals.list_ids. By default only those with a domain, which is what a history read touches; include_without_domain lets the poll count the ones it skips.';

REVOKE ALL ON FUNCTION public.signal_scope_companies(text, boolean) FROM PUBLIC, anon, authenticated;
GRANT EXECUTE ON FUNCTION public.signal_scope_companies(text, boolean) TO service_role;

DROP FUNCTION IF EXISTS public.company_work_finish(uuid, uuid, text, text, boolean);
DROP FUNCTION IF EXISTS public.company_work_start_paid(uuid, uuid);
DROP FUNCTION IF EXISTS public.company_work_claim(text, integer);
DROP FUNCTION IF EXISTS public.company_work_queue_upload(text, uuid);
DROP FUNCTION IF EXISTS public.company_work_take_upload(text, uuid, uuid);
DROP FUNCTION IF EXISTS public.company_work_ask_upload(text, uuid, text, boolean);
DROP FUNCTION IF EXISTS public.company_work_retry_details(text, uuid, text);
DROP FUNCTION IF EXISTS public.company_has_usable_research(jsonb);
DROP FUNCTION IF EXISTS public.company_work_wait(integer);
DROP TABLE IF EXISTS public.company_work_queue;
ALTER TABLE public.crm_import_jobs DROP COLUMN IF EXISTS work_asked_by, DROP COLUMN IF EXISTS work_research;
ALTER TABLE public.crm_lists DROP COLUMN IF EXISTS upload_asked_at, DROP COLUMN IF EXISTS upload_asked_by, DROP COLUMN IF EXISTS upload_research;
DROP INDEX IF EXISTS public.idx_companies_signals_watch;
ALTER TABLE public.companies DROP COLUMN IF EXISTS signals_watch;
