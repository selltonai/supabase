-- ============================================================
-- Migration: 509_signals-scope-imported-deals
-- Date:      2026-12-03
-- Purpose:   PLAN_CRM_FOLD_IN_2026_12_02.md G1, G2 and F1 (confirmed by Borce 2026-12-03); A to Z plan C44; Pipedrive
--            plan D18. Companies of imported and synced deals stay out of the paid Signals scope until ticked.
--            1. signal_scope_companies(organization_id): 441's body, only the deal branch changes. A deal made by a CSV
--               import (source_kind import) or by a CRM sync (crm_sync) no longer puts its company in the scope, unless
--               its import is ticked (crm_imports.options.signals, the key 483 reserves; unset is off) or it is linked
--               to a CRM connection that is ticked (crm_connections.settings.watch_signals, 501) and not disconnected, by a
--               link that is neither deleted in the CRM nor a tombstone.
--               Active plays, finished plays, marked lists and every other deal count exactly as before; a deal with
--               no source_kind counts as before. signal_finished_play_companies is not touched: it subtracts the scope.
--            2. crm_set_import_signals(organization, import, on, actor): sets the tick of one import of deals and notes
--               who and when. The app's route asks for an admin (the same check as Settings, Pipelines).
--            3. signal_crm_watch_companies(organization, import or connection): the companies with a deal of that
--               import or connection, each with whether the scope holds it now. The count and the price next to the
--               tick come from it: not watched = what the tick adds; signals_history_read_at empty = what a read of
--               past signals would touch.
--            4. trg_crm_connection_tick_ends on crm_connections: a disconnect, and a connect after one, clears
--               watch_signals, so the same account connected again needs a new tick.
--            Nothing is deleted or refunded: signals stored for a company that leaves the scope stay, so do the usage
--            rows and the read stamps (a company ticked later is not read a second time).
-- Projects:  selltonai-database/supabase (owner); selltonai-modal (the poll) and selltonai (history estimate, facts,
--            finished plays) call signal_scope_companies and need no change; selltonai calls the two new functions.
-- Contract:  signal_scope_companies keeps the name, arguments and result columns of 421, 426 and 441. Two new functions,
--            service role only. One trigger and its
--            function. No table, column, index or row changes.
-- Depends:   441, 460 (deals.source_kind), 481, 482 (crm_external_ids), 483 (crm_imports), 501 (watch_signals as an
--            admin setting), 505 (crm_provider_is_crm). None of 506 to 508.
-- Rollback:  rollback/509_signals-scope-imported-deals.rollback.sql
-- ============================================================

SET LOCAL lock_timeout = '10s';

-- 1. The scope -------------------------------------------------------------------------------------------------------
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

-- 2. The tick of an import -------------------------------------------------------------------------------------------
-- Returns the tick as stored. Refusals: 22023 actor_required, not_a_deal_import, import_undone; P0002 import_not_found.
-- Turning it off is allowed for any import, so a tick can always be taken back.
CREATE OR REPLACE FUNCTION public.crm_set_import_signals(
  p_organization_id text,
  p_import_id       uuid,
  p_on              boolean,
  p_actor_user_id   text
) RETURNS boolean
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = public, pg_temp
AS $$
DECLARE
  v_on boolean := COALESCE(p_on, false);
  v public.crm_imports;
BEGIN
  IF NULLIF(btrim(p_actor_user_id), '') IS NULL THEN
    RAISE EXCEPTION 'crm_set_import_signals: the person is required' USING ERRCODE = '22023', DETAIL = 'actor_required';
  END IF;
  SELECT i.* INTO v FROM public.crm_imports i
   WHERE i.id = p_import_id AND i.organization_id = p_organization_id AND i.kind = 'import'
   FOR UPDATE;
  IF v.id IS NULL THEN
    RAISE EXCEPTION 'crm_set_import_signals: import not found' USING ERRCODE = 'P0002', DETAIL = 'import_not_found';
  END IF;
  IF v_on AND v.object <> 'deal' THEN
    RAISE EXCEPTION 'crm_set_import_signals: only an import of deals is watched' USING ERRCODE = '22023', DETAIL = 'not_a_deal_import';
  END IF;
  IF v_on AND v.status = 'undone' THEN
    RAISE EXCEPTION 'crm_set_import_signals: the import was undone' USING ERRCODE = '22023', DETAIL = 'import_undone';
  END IF;
  -- updated_at stays: it is the import's progress clock, and the tick is not progress
  UPDATE public.crm_imports i
     SET options = i.options || jsonb_build_object('signals', v_on, 'signals_by', btrim(p_actor_user_id), 'signals_at', now())
   WHERE i.id = p_import_id;
  RETURN v_on;
END;
$$;

COMMENT ON FUNCTION public.crm_set_import_signals(text, uuid, boolean, text) IS
  '509 (C44): the tick "Watch these companies for Signals" of one CSV import of deals (crm_imports.options.signals, with signals_by and signals_at). The caller checks for an admin.';

-- 3. What a tick adds ------------------------------------------------------------------------------------------------
-- Exactly one of import_id and connection_id. Nothing for another workspace's id, an undone import, the csv connection
-- or a disconnected one. watched: the scope holds the company now, for any reason.
CREATE OR REPLACE FUNCTION public.signal_crm_watch_companies(
  organization_id text,
  import_id uuid DEFAULT NULL,
  connection_id uuid DEFAULT NULL,
  include_without_domain boolean DEFAULT false
)
RETURNS TABLE (
  company_id uuid,
  domain text,
  signals_history_read_at timestamptz,
  watched boolean
)
LANGUAGE sql
STABLE
SET search_path = public, pg_temp
AS $$
  WITH made AS (
    SELECT d.company_id
    FROM public.crm_imports i
    JOIN public.crm_external_ids e
      ON e.created_run_id = i.run_id AND e.organization_id = i.organization_id AND e.object = 'deal'
    JOIN public.deals d ON d.id = e.sellton_id AND d.organization_id = e.organization_id
    WHERE i.id = signal_crm_watch_companies.import_id
      AND signal_crm_watch_companies.connection_id IS NULL
      AND i.organization_id = signal_crm_watch_companies.organization_id
      AND i.kind = 'import'
      AND i.status <> 'undone'
    UNION
    SELECT d.company_id
    FROM public.crm_connections c
    JOIN public.crm_external_ids e
      ON e.connection_id = c.id AND e.organization_id = c.organization_id AND e.object = 'deal'
     AND e.remote_deleted_at IS NULL AND e.tombstoned_at IS NULL
    JOIN public.deals d ON d.id = e.sellton_id AND d.organization_id = e.organization_id
    WHERE c.id = signal_crm_watch_companies.connection_id
      AND signal_crm_watch_companies.import_id IS NULL
      AND c.organization_id = signal_crm_watch_companies.organization_id
      AND c.status <> 'disconnected'
      AND public.crm_provider_is_crm(c.provider)
  ),
  scope AS (
    SELECT s.company_id
    FROM public.signal_scope_companies(signal_crm_watch_companies.organization_id, true) s
  )
  SELECT co.id, co.domain, co.signals_history_read_at, scope.company_id IS NOT NULL
  FROM made
  JOIN public.companies co ON co.id = made.company_id
  LEFT JOIN scope ON scope.company_id = made.company_id
  WHERE co.organization_id = signal_crm_watch_companies.organization_id
    AND (signal_crm_watch_companies.include_without_domain OR co.domain IS NOT NULL);
$$;

COMMENT ON FUNCTION public.signal_crm_watch_companies(text, uuid, uuid, boolean) IS
  '509 (C44, D18): the companies with a deal of one CSV import, or of one CRM connection, and whether the Signals scope holds each now. Not watched = what the tick adds; signals_history_read_at empty = what a read of past signals would touch. By default only those with a domain, as signal_scope_companies.';

REVOKE ALL ON FUNCTION public.crm_set_import_signals(text, uuid, boolean, text) FROM PUBLIC, anon, authenticated;
GRANT EXECUTE ON FUNCTION public.crm_set_import_signals(text, uuid, boolean, text) TO service_role;
REVOKE ALL ON FUNCTION public.signal_crm_watch_companies(text, uuid, uuid, boolean) FROM PUBLIC, anon, authenticated;
GRANT EXECUTE ON FUNCTION public.signal_crm_watch_companies(text, uuid, uuid, boolean) TO service_role;

-- 4. A tick ends with its connection ----------------------------------------------------------------------------------
-- crm_connect (505) brings a disconnected row of the same account back with its settings and links. Money never starts
-- again by that: the tick is cleared when a connection is disconnected and, for a row disconnected before 509 or a tick
-- written while disconnected, when it comes back. An admin ticks again and sees the count and the price.
CREATE OR REPLACE FUNCTION public.crm_connection_tick_ends()
RETURNS trigger
LANGUAGE plpgsql
SET search_path = public, pg_temp
AS $$
BEGIN
  NEW.settings := NEW.settings - 'watch_signals';
  RETURN NEW;
END;
$$;

COMMENT ON FUNCTION public.crm_connection_tick_ends() IS
  '509 (D18): a CRM connection that is disconnected, or comes back from it, loses settings.watch_signals.';

REVOKE ALL ON FUNCTION public.crm_connection_tick_ends() FROM PUBLIC, anon, authenticated;

DROP TRIGGER IF EXISTS trg_crm_connection_tick_ends ON public.crm_connections;
CREATE TRIGGER trg_crm_connection_tick_ends
  BEFORE UPDATE OF status ON public.crm_connections
  FOR EACH ROW
  WHEN (OLD.status IS DISTINCT FROM NEW.status AND 'disconnected' IN (OLD.status, NEW.status))
  EXECUTE FUNCTION public.crm_connection_tick_ends();

-- Verify:
-- select count(*) from public.signal_scope_companies('<org>', true);
-- select count(*) filter (where not watched) from public.signal_crm_watch_companies('<org>', import_id => '<import>');
