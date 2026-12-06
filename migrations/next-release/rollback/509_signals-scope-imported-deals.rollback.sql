-- Reverses 509: signal_scope_companies is 441's again (every company with any deal, imported and synced ones included, is
-- in the paid scope) and the two functions and the trigger are dropped. Roll back the app PR first if it is live: its tick calls them.
-- crm_imports.options.signals and crm_connections.settings.watch_signals stay as they are; nothing reads them without 509.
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
    -- With a deal, open or closed (D1: Won and Lost both stay watched; D4: as long as the deal exists).
    SELECT d.company_id
    FROM public.deals d
    WHERE d.organization_id = signal_scope_companies.organization_id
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
  'The companies a workspace watches for Brain signals (D3): in an active play, in a finished play (paused, discovery_completed, completed, fully_completed) changed in the last 6 months once the poll stamped the workspace and general_settings.signals.finished_plays is not false (441), with a deal (open, Won or Lost, 426), or in a list marked in general_settings.signals.list_ids. By default only those with a domain, which is what a history read touches; include_without_domain lets the poll count the ones it skips.';

REVOKE ALL ON FUNCTION public.signal_scope_companies(text, boolean) FROM PUBLIC, anon, authenticated;
GRANT EXECUTE ON FUNCTION public.signal_scope_companies(text, boolean) TO service_role;

DROP TRIGGER IF EXISTS trg_crm_connection_tick_ends ON public.crm_connections;
DROP FUNCTION IF EXISTS public.crm_connection_tick_ends();
DROP FUNCTION IF EXISTS public.signal_crm_watch_companies(text, uuid, uuid, boolean);
DROP FUNCTION IF EXISTS public.crm_set_import_signals(text, uuid, boolean, text);
