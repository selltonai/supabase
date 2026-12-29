-- ============================================================
-- Migration: 557_crm-switches-watch-companies-signal-notes
-- Date:      2026-12-17
-- Purpose:   PLAN_CRM_TWO_WAY_SIGNALS_AND_SYNC_2026_12_16.md, lane A (confirmed by Borce 2026-12-17 on the defaults):
--            foundation (D3, D4), build 1 (D6 to D17), build 2 (D18 to D29) and the switch gate of section 19 (D87 to
--            D98). One layer: no vendor name in this file; every branch asks crm_provider_is_crm.
--            1. crm_connection_admin_keys gains switches, import_scope, pull_filters (D3, once).
--            2. Switches (D87 to D91, D95): settings.switches.<name> = {on, at, by, from}. crm_switch_default,
--               crm_switch_on, crm_switch_from read them; crm_set_connection_switch is the one writer, stamps at, by and
--               from, and writes the change to crm_sync_audit with who and when (D89). An unset switch reads as its
--               default, so a connection nobody touched behaves as before.
--            3. crm_sync_audit: actor_user_id, object 'connection', direction 'admin' (the switch changes). D98's list
--               crm_written_list reads only direction 'push'.
--            4. crm_system_notes (D4): the notes Sellton writes by itself (kind signal now, touch for build 5).
--            5. signal_scope_companies: 520's text plus one branch: every company linked to a CRM connection whose
--               switch watch_companies is on and confirmed (D6, D11). signal_crm_company_scope and
--               signal_crm_watch_estimate count them before the tick (D7, D10).
--            6. crm_signal_notes_queue (D19 to D21, D24, D28, D29) and crm_signal_notes_estimate (the 30 day choice, D92).
--            7. companies: the poll's Brain and history marks no longer move updated_at (5b), so the CRM sweep does
--               not take every watched CRM company as changed by Sellton.
--            8. crm_outbox_sweep (521's body): a deal made in Sellton is swept only after the push pipeline's `from`
--               (D96); no stamp reads as before. crm_outbox_finish (507's body): a row that ends `ok` keeps the reason the
--               push gives (`switched_off`, D95) as its error_code; without a reason nothing changes.
-- Projects:  selltonai-database/supabase (owner); selltonai-modal (brain_signals_poll, crm_connect push, outbox, store)
--            and selltonai (the CRM settings routes) call the functions.
-- Contract:  Additive. No signature of an existing function changes; no stored row changes. Safe to run twice.
-- Depends:   421, 502, 505, 507, 509, 511, 520, 521, 546.
-- Rollback:  rollback/557_crm-switches-watch-companies-signal-notes.rollback.sql
-- ============================================================

SET LOCAL lock_timeout = '10s';

-- 1. The admin keys (D3) -------------------------------------------------------------------------------------------------
CREATE OR REPLACE FUNCTION public.crm_connection_admin_keys()
RETURNS text[]
LANGUAGE sql
IMMUTABLE
AS $$ SELECT ARRAY['import_scope', 'mostly_private_ok', 'pull_activity_tasks', 'pull_filter_remote_id', 'pull_filters', 'pull_pipeline_remote_ids', 'pull_private_records', 'push_pipeline_id', 'switches', 'watch_signals']::text[] $$;

-- 2. Switches (section 19) -----------------------------------------------------------------------------------------------
-- The names and their defaults (D90): what the sync does today is on, what writes something new or watches every company
-- is off. push_pipeline only holds the `from` of the push pipeline (D96): on and off follow push_pipeline_id.
CREATE OR REPLACE FUNCTION public.crm_switch_default(p_name text)
RETURNS boolean
LANGUAGE sql
IMMUTABLE
AS $$
  SELECT CASE p_name
    WHEN 'watch_companies'   THEN false
    WHEN 'push_signals'      THEN false
    WHEN 'push_touches'      THEN false
    WHEN 'push_tasks'        THEN true
    WHEN 'push_deal_changes' THEN true
    WHEN 'push_record_edits' THEN true
    WHEN 'push_fill_blanks'  THEN true
    WHEN 'push_person_notes' THEN true
    WHEN 'push_pipeline'     THEN true
    WHEN 'apply_names'       THEN true
  END
$$;

-- A time kept in a switch entry; anything that is not a time reads as none, so a bad value never stops a caller.
CREATE OR REPLACE FUNCTION public.crm_switch_time(p_settings jsonb, p_name text, p_key text)
RETURNS timestamptz
LANGUAGE plpgsql
IMMUTABLE
AS $$
DECLARE
  v text := p_settings #>> ARRAY['switches', p_name, p_key];
BEGIN
  IF v IS NULL OR v = '' THEN
    RETURN NULL;
  END IF;
  RETURN v::timestamptz;
EXCEPTION WHEN others THEN
  RETURN NULL;
END;
$$;

CREATE OR REPLACE FUNCTION public.crm_switch_on(p_settings jsonb, p_name text)
RETURNS boolean
LANGUAGE sql
IMMUTABLE
AS $$
  SELECT CASE WHEN jsonb_typeof(p_settings #> ARRAY['switches', p_name, 'on']) = 'boolean'
              THEN (p_settings #>> ARRAY['switches', p_name, 'on'])::boolean
              ELSE COALESCE(public.crm_switch_default(p_name), false) END
$$;

-- "From that moment" (D91): the time a switch acts from, while it is on. NULL: no stamp (as before) or off.
CREATE OR REPLACE FUNCTION public.crm_switch_from(p_settings jsonb, p_name text)
RETURNS timestamptz
LANGUAGE sql
IMMUTABLE
AS $$
  SELECT CASE WHEN public.crm_switch_on(p_settings, p_name)
              THEN COALESCE(public.crm_switch_time(p_settings, p_name, 'from'), public.crm_switch_time(p_settings, p_name, 'at'))
         END
$$;

-- 3. The audit learns who changed a switch (D89) -------------------------------------------------------------------------
ALTER TABLE public.crm_sync_audit ADD COLUMN IF NOT EXISTS actor_user_id text;
COMMENT ON COLUMN public.crm_sync_audit.actor_user_id IS
  '557 (D89): the member who changed a switch (object connection, direction admin). NULL on every sync row.';
ALTER TABLE public.crm_sync_audit DROP CONSTRAINT IF EXISTS crm_sync_audit_object_check;
ALTER TABLE public.crm_sync_audit ADD CONSTRAINT crm_sync_audit_object_check CHECK (object IN (
    'user', 'company', 'person', 'pipeline', 'stage', 'offer', 'deal', 'deal_line', 'note', 'activity', 'label',
    'close_reason', 'connection')) NOT VALID;
ALTER TABLE public.crm_sync_audit VALIDATE CONSTRAINT crm_sync_audit_object_check;
ALTER TABLE public.crm_sync_audit DROP CONSTRAINT IF EXISTS crm_sync_audit_direction_check;
ALTER TABLE public.crm_sync_audit ADD CONSTRAINT crm_sync_audit_direction_check
  CHECK (direction IN ('pull', 'push', 'admin')) NOT VALID;
ALTER TABLE public.crm_sync_audit VALIDATE CONSTRAINT crm_sync_audit_direction_check;

-- The one writer of a switch. p_on NULL is refused. p_from: only for a backfill choice (D92), never later than now;
-- push_signals goes back at most 30 days (signals are fresh for 30 days). The same state again with no p_from changes
-- nothing and writes no audit row (a default-on switch "turned on" keeps its unset state), except push_pipeline, which
-- the app turns on each time the push pipeline changes. Off keeps the last `from`.
-- Last save wins; both saves are in the audit.
CREATE OR REPLACE FUNCTION public.crm_set_connection_switch(
  p_organization_id text,
  p_connection_id   uuid,
  p_name            text,
  p_on              boolean,
  p_actor_user_id   text,
  p_from            timestamptz DEFAULT NULL
) RETURNS jsonb
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = public, pg_temp
AS $$
DECLARE
  v public.crm_connections := public.crm_connection_of(p_organization_id, p_connection_id);
  v_was boolean;
  v_entry jsonb;
  v_settings jsonb;
  v_now timestamptz := now();
BEGIN
  IF public.crm_switch_default(p_name) IS NULL THEN
    RAISE EXCEPTION 'crm_set_connection_switch: % is not a switch', p_name USING ERRCODE = '22023', DETAIL = 'unknown_switch';
  END IF;
  IF p_on IS NULL THEN
    RAISE EXCEPTION 'crm_set_connection_switch: on or off is required' USING ERRCODE = '22023';
  END IF;
  IF v.provider = 'csv' OR NOT public.crm_provider_is_crm(v.provider) THEN
    RAISE EXCEPTION 'crm_set_connection_switch: not a CRM connection' USING ERRCODE = '22023', DETAIL = 'not_a_crm';
  END IF;
  IF v.status = 'disconnected' THEN
    RAISE EXCEPTION 'crm_set_connection_switch: the connection is disconnected' USING ERRCODE = '22023',
      DETAIL = 'disconnected';
  END IF;
  IF p_from IS NOT NULL AND (NOT p_on OR p_from > v_now
                             OR (p_name = 'push_signals' AND p_from < v_now - interval '30 days 1 hour')
                             OR p_name NOT IN ('push_signals', 'push_pipeline')) THEN
    RAISE EXCEPTION 'crm_set_connection_switch: % takes no such start', p_name USING ERRCODE = '22023',
      DETAIL = 'from_not_allowed';
  END IF;
  -- one writer at a time per connection: the read and the write below see each other's result
  PERFORM 1 FROM public.crm_connections c WHERE c.id = p_connection_id FOR UPDATE;
  SELECT c.settings INTO v_settings FROM public.crm_connections c WHERE c.id = p_connection_id;
  v_was := public.crm_switch_on(v_settings, p_name);
  -- push_pipeline is turned on each time a new push pipeline is chosen (D96): it is stamped again, never "unchanged".
  -- An entry written without its time (not by this function) is stamped too, so it starts to act.
  IF v_was = p_on AND p_from IS NULL AND NOT (p_on AND p_name = 'push_pipeline')
     AND (jsonb_typeof(v_settings #> ARRAY['switches', p_name]) IS DISTINCT FROM 'object'
          OR NULLIF(v_settings #>> ARRAY['switches', p_name, 'at'], '') IS NOT NULL) THEN
    RETURN v_settings;
  END IF;
  v_entry := jsonb_build_object('on', p_on, 'at', v_now, 'by', p_actor_user_id,
                                'from', CASE WHEN p_on THEN to_jsonb(COALESCE(p_from, v_now))
                                             ELSE v_settings #> ARRAY['switches', p_name, 'from'] END);
  v_settings := jsonb_set(COALESCE(v_settings, '{}'::jsonb), '{switches}',
                          COALESCE(v_settings -> 'switches', '{}'::jsonb) || jsonb_build_object(p_name, jsonb_strip_nulls(v_entry)));
  UPDATE public.crm_connections c SET settings = v_settings, updated_at = now() WHERE c.id = p_connection_id;
  INSERT INTO public.crm_sync_audit (organization_id, connection_id, run_id, object, sellton_id, remote_id, field,
                                     before_value, after_value, direction, actor_user_id)
  VALUES (p_organization_id, p_connection_id, NULL, 'connection', p_connection_id, NULL, 'switch:' || p_name,
          CASE WHEN v_was THEN 'on' ELSE 'off' END,
          CASE WHEN p_on THEN 'on from ' || to_char(COALESCE(p_from, v_now) AT TIME ZONE 'UTC', 'YYYY-MM-DD"T"HH24:MI:SS"Z"')
               ELSE 'off' END,
          'admin', left(p_actor_user_id, 200));
  RETURN v_settings;
END;
$$;

COMMENT ON FUNCTION public.crm_set_connection_switch(text, uuid, text, boolean, text, timestamptz) IS
  '557 (D87 to D95): turns one switch of a CRM connection on or off, stamps at, by and from (now, or the backfill start of D92), and writes who and when to crm_sync_audit (direction admin). Turning off stops only; nothing is deleted.';

-- 4. Notes Sellton writes by itself (D4) ---------------------------------------------------------------------------------
CREATE TABLE IF NOT EXISTS public.crm_system_notes (
  id              uuid PRIMARY KEY DEFAULT gen_random_uuid(),
  organization_id text NOT NULL REFERENCES public.organization(id) ON DELETE CASCADE,
  connection_id   uuid NOT NULL REFERENCES public.crm_connections(id) ON DELETE CASCADE,
  kind            text NOT NULL CHECK (kind IN ('signal', 'touch')),
  object          text NOT NULL CHECK (object IN ('company', 'person', 'deal')),
  record_id       uuid NOT NULL,
  source_key      text NOT NULL CHECK (length(source_key) BETWEEN 1 AND 200),
  created_at      timestamptz NOT NULL DEFAULT now()
);

COMMENT ON TABLE public.crm_system_notes IS
  '557 (D4): one row per note Sellton writes into a CRM by itself (kind signal: a graded Brain signal on the CRM company; touch: build 5). The text is built at push time from the source row (Modal crm_connect.system_notes); no text is kept here. A row is never made twice (D20, D28).';

CREATE UNIQUE INDEX IF NOT EXISTS uq_crm_system_notes_source
  ON public.crm_system_notes (connection_id, kind, source_key, object);
CREATE INDEX IF NOT EXISTS idx_crm_system_notes_record_day
  ON public.crm_system_notes (connection_id, kind, record_id, created_at);
CREATE INDEX IF NOT EXISTS idx_crm_system_notes_org ON public.crm_system_notes (organization_id);

ALTER TABLE public.crm_system_notes ENABLE ROW LEVEL SECURITY;
-- No policies on purpose, as the other CRM tables: the service role reads and writes, browser keys see nothing.


-- 5. The scope: 520's text plus one branch -------------------------------------------------------------------------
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
    UNION
    -- 520 (F4): a person switched on "Watch for signals" for this company.
    SELECT own.id
    FROM public.companies own
    WHERE own.organization_id = signal_scope_companies.organization_id
      AND own.signals_watch
    UNION
    -- 557 (D6, D11): every company linked to a CRM connection whose switch watch_companies is on and was confirmed
    -- (settings.switches.watch_companies.on and .at), with or without a deal, until it is deleted or merged away there
    -- or the connection is disconnected. A paused connection, or one whose token ran out, keeps it.
    SELECT e.sellton_id
    FROM public.crm_connections c
    JOIN public.crm_external_ids e
      ON e.connection_id = c.id AND e.organization_id = c.organization_id AND e.object = 'company'
     AND e.remote_deleted_at IS NULL AND e.tombstoned_at IS NULL
    WHERE c.organization_id = signal_scope_companies.organization_id
      AND c.status <> 'disconnected'
      AND public.crm_provider_is_crm(c.provider)
      AND c.settings #>> '{switches,watch_companies,on}' = 'true'
      AND NULLIF(c.settings #>> '{switches,watch_companies,at}', '') IS NOT NULL
  )
  SELECT co.id, co.domain, co.linkedin_url, co.brain_company_id, co.brain_requested_at,
         co.signals_history_read_at, co.signals_history_skipped_at
  FROM scope
  JOIN public.companies co ON co.id = scope.company_id
  WHERE co.organization_id = signal_scope_companies.organization_id
    AND (signal_scope_companies.include_without_domain OR co.domain IS NOT NULL);
$$;

COMMENT ON FUNCTION public.signal_scope_companies(text, boolean) IS
  'The companies a workspace watches for Brain signals (D3): in an active play, in a finished play (paused, discovery_completed, completed, fully_completed) changed in the last 6 months once the poll stamped the workspace and general_settings.signals.finished_plays is not false (441), with a deal (open, Won or Lost, 426) that no CSV import and no CRM sync made, with a deal of a ticked import (crm_imports.options.signals) or of a ticked CRM connection (settings.watch_signals) (509), in a list marked in general_settings.signals.list_ids, or switched on by a person (companies.signals_watch, 520), or linked to a CRM connection whose switch watch_companies is on (557). By default only those with a domain, which is what a history read touches; include_without_domain lets the poll count the ones it skips.';

REVOKE ALL ON FUNCTION public.signal_scope_companies(text, boolean) FROM PUBLIC, anon, authenticated;
GRANT EXECUTE ON FUNCTION public.signal_scope_companies(text, boolean) TO service_role;

-- 5b. The poll's own marks are no change of the company (found while checking build 1) ----------------------------------
-- The signals poll writes brain_company_id, brain_requested_at and the two history stamps on every watched company.
-- update_companies_updated_at moved updated_at with them, and crm_outbox_sweep takes a linked company whose updated_at
-- moved as changed by Sellton: one remote read and a fill of blanks per company. With every CRM company watched that is
-- thousands of pushes an hour that nobody made. This trigger runs after update_companies_updated_at (BEFORE triggers run
-- in name order) and keeps updated_at when nothing but those four columns changed.
CREATE OR REPLACE FUNCTION public.companies_keep_updated_at_for_signal_marks()
RETURNS trigger
LANGUAGE plpgsql
AS $$
DECLARE
  -- the marks, and the generated columns (NULL in NEW before the row is stored; they follow the other columns)
  v_skip text[] := ARRAY['updated_at', 'brain_company_id', 'brain_requested_at', 'signals_history_read_at',
                         'signals_history_skipped_at']
                   || ARRAY(SELECT a.attname::text FROM pg_attribute a
                            WHERE a.attrelid = TG_RELID AND a.attnum > 0 AND NOT a.attisdropped AND a.attgenerated <> '');
BEGIN
  IF (to_jsonb(NEW) - v_skip) = (to_jsonb(OLD) - v_skip) THEN
    NEW.updated_at := OLD.updated_at;
  END IF;
  RETURN NEW;
END;
$$;

DROP TRIGGER IF EXISTS zz_companies_keep_updated_at_for_signal_marks ON public.companies;
CREATE TRIGGER zz_companies_keep_updated_at_for_signal_marks
  BEFORE UPDATE ON public.companies
  FOR EACH ROW
  WHEN (OLD.brain_company_id IS DISTINCT FROM NEW.brain_company_id
        OR OLD.brain_requested_at IS DISTINCT FROM NEW.brain_requested_at
        OR OLD.signals_history_read_at IS DISTINCT FROM NEW.signals_history_read_at
        OR OLD.signals_history_skipped_at IS DISTINCT FROM NEW.signals_history_skipped_at)
  EXECUTE FUNCTION public.companies_keep_updated_at_for_signal_marks();

-- 6. The CRM companies and their count (D7, D10) -------------------------------------------------------------------------
-- The companies of the 557 branch: linked to a CRM connection of the workspace (object company, link not deleted and not
-- tombstoned, connection not disconnected), whether the switch is on or not, so the app can count before the tick.
-- switched_on: the connection's switch watch_companies is on and confirmed (the branch counts it). watched: in the
-- scope now, for any reason.
CREATE OR REPLACE FUNCTION public.signal_crm_company_scope(
  p_organization_id        text,
  p_connection_id          uuid DEFAULT NULL,
  p_include_without_domain boolean DEFAULT false
)
RETURNS TABLE (
  company_id uuid,
  connection_id uuid,
  domain text,
  signals_history_read_at timestamptz,
  signals_history_skipped_at timestamptz,
  switched_on boolean,
  watched boolean
)
LANGUAGE sql
STABLE
SET search_path = public, pg_temp
AS $$
  WITH linked AS (
    SELECT DISTINCT ON (e.sellton_id) e.sellton_id AS company_id, c.id AS connection_id,
           (public.crm_switch_on(c.settings, 'watch_companies')
            AND public.crm_switch_time(c.settings, 'watch_companies', 'at') IS NOT NULL) AS switched_on
      FROM public.crm_connections c
      JOIN public.crm_external_ids e
        ON e.connection_id = c.id AND e.organization_id = c.organization_id AND e.object = 'company'
       AND e.remote_deleted_at IS NULL AND e.tombstoned_at IS NULL
     WHERE c.organization_id = p_organization_id
       AND c.status <> 'disconnected'
       AND public.crm_provider_is_crm(c.provider)
       AND (p_connection_id IS NULL OR c.id = p_connection_id)
     ORDER BY e.sellton_id, c.id
  ), scope AS (
    SELECT s.company_id FROM public.signal_scope_companies(p_organization_id, true) s
  )
  SELECT l.company_id, l.connection_id, co.domain, co.signals_history_read_at, co.signals_history_skipped_at,
         l.switched_on, EXISTS (SELECT 1 FROM scope s WHERE s.company_id = l.company_id)
    FROM linked l
    JOIN public.companies co ON co.id = l.company_id AND co.organization_id = p_organization_id
   WHERE p_include_without_domain OR co.domain IS NOT NULL;
$$;

COMMENT ON FUNCTION public.signal_crm_company_scope(text, uuid, boolean) IS
  '557 (D6 to D11): the companies linked to a CRM connection of the workspace, with or without a deal, and whether the switch watch_companies counts them (switched_on) and whether they are watched now for any reason (watched). The poll stamps the switched-on ones with no history stamp as skipped in "new only" mode (D8).';

-- What the warning shows before the tick (D7, D10): linked companies, with and without a website, already watched, and
-- the ones the tick adds.
CREATE OR REPLACE FUNCTION public.signal_crm_watch_estimate(
  p_organization_id text,
  p_connection_id   uuid
)
RETURNS jsonb
LANGUAGE sql
STABLE
SET search_path = public, pg_temp
AS $$
  SELECT jsonb_build_object(
    'linked', count(*),
    'with_website', count(*) FILTER (WHERE s.domain IS NOT NULL),
    'without_website', count(*) FILTER (WHERE s.domain IS NULL),
    'already_watched', count(*) FILTER (WHERE s.domain IS NOT NULL AND s.watched),
    'to_add', count(*) FILTER (WHERE s.domain IS NOT NULL AND NOT s.watched),
    'never_read', count(*) FILTER (WHERE s.domain IS NOT NULL AND NOT s.watched
                                     AND s.signals_history_read_at IS NULL AND s.signals_history_skipped_at IS NULL))
    FROM public.signal_crm_company_scope(p_organization_id, p_connection_id, true) s
$$;

-- 7. Signals onto the CRM company (build 2) ------------------------------------------------------------------------------
-- The signals a connection would write: graded relevant or central (D19), stored from p_since on (D29), not a past signal,
-- on a company with a live link on that connection (D24), not written yet (D20, D28).
CREATE OR REPLACE FUNCTION public.crm_signal_note_candidates(
  p_organization_id text,
  p_connection_id   uuid,
  p_since           timestamptz
)
RETURNS TABLE (brain_signal_id bigint, company_id uuid, created_at timestamptz)
LANGUAGE sql
STABLE
SET search_path = public, pg_temp
AS $$
  SELECT w.brain_signal_id, w.company_id, w.created_at
    FROM public.company_signal_workspace w
    JOIN public.company_signals s ON s.brain_signal_id = w.brain_signal_id
   WHERE w.organization_id = p_organization_id
     AND w.grade IN ('relevant', 'central')
     AND w.created_at >= p_since
     AND s.received_via <> 'history'
     AND EXISTS (SELECT 1 FROM public.crm_external_ids x
                  WHERE x.connection_id = p_connection_id AND x.organization_id = p_organization_id
                    AND x.object = 'company' AND x.sellton_id = w.company_id
                    AND x.remote_deleted_at IS NULL AND x.tombstoned_at IS NULL)
     AND NOT EXISTS (SELECT 1 FROM public.crm_system_notes n
                      WHERE n.connection_id = p_connection_id AND n.kind = 'signal' AND n.object = 'company'
                        AND n.source_key = w.brain_signal_id::text)
$$;

-- For every open CRM connection of the workspace with push_signals on: a crm_system_notes row and one outbox row
-- (note, create) per signal, at most 3 per company per UTC day, oldest first (D21): the rest wait for the next day. Runs
-- twice = the second run adds nothing. p_now only moves the day for a test. Answers the rows queued.
CREATE OR REPLACE FUNCTION public.crm_signal_notes_queue(
  p_organization_id text,
  p_now             timestamptz DEFAULT now()
) RETURNS integer
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = public, pg_temp
AS $$
DECLARE
  c public.crm_connections;
  v_since timestamptz;
  v_day timestamptz := date_trunc('day', COALESCE(p_now, now()) AT TIME ZONE 'UTC') AT TIME ZONE 'UTC';
  v_rows jsonb;
  v_total integer := 0;
BEGIN
  FOR c IN SELECT * FROM public.crm_connections x
            WHERE x.organization_id = p_organization_id AND x.status <> 'disconnected'
              AND public.crm_provider_is_crm(x.provider) AND public.crm_switch_on(x.settings, 'push_signals')
            ORDER BY x.id LOOP
    v_since := public.crm_switch_from(c.settings, 'push_signals');
    CONTINUE WHEN v_since IS NULL;   -- on only by a stamp: a switch never set is off (D25)
    PERFORM pg_advisory_xact_lock(hashtext('crm_signal_notes:' || c.id::text));
    WITH cand AS (
      SELECT k.brain_signal_id, k.company_id, k.created_at,
             row_number() OVER (PARTITION BY k.company_id ORDER BY k.created_at, k.brain_signal_id) AS rn
        FROM public.crm_signal_note_candidates(p_organization_id, c.id, v_since) k
    ), today AS (
      SELECT n.record_id, count(*) AS n
        FROM public.crm_system_notes n
       WHERE n.connection_id = c.id AND n.kind = 'signal' AND n.object = 'company' AND n.created_at >= v_day
         AND n.created_at < v_day + interval '1 day'
       GROUP BY n.record_id
    ), pick AS (
      SELECT cand.brain_signal_id, cand.company_id
        FROM cand LEFT JOIN today t ON t.record_id = cand.company_id
       WHERE cand.rn <= 3 - COALESCE(t.n, 0)
       ORDER BY cand.created_at, cand.brain_signal_id
       LIMIT 1000
    ), ins AS (
      INSERT INTO public.crm_system_notes (organization_id, connection_id, kind, object, record_id, source_key, created_at)
      SELECT p_organization_id, c.id, 'signal', 'company', p.company_id, p.brain_signal_id::text, COALESCE(p_now, now())
        FROM pick p
      ON CONFLICT (connection_id, kind, source_key, object) DO NOTHING
      RETURNING id
    )
    SELECT jsonb_agg(jsonb_build_object('object', 'note', 'sellton_id', ins.id, 'operation', 'create')) INTO v_rows FROM ins;
    IF v_rows IS NOT NULL THEN
      PERFORM public.crm_outbox_add(p_organization_id, c.id, v_rows);
      v_total := v_total + jsonb_array_length(v_rows);
    END IF;
  END LOOP;
  RETURN v_total;
END;
$$;

COMMENT ON FUNCTION public.crm_signal_notes_queue(text, timestamptz) IS
  '557 (build 2, D18 to D29): queues one note per graded signal onto the linked CRM company, for each connection whose switch push_signals is on, from the switch''s from time; at most 3 per company per UTC day. Never creates a CRM record.';

-- The count before the 30 day choice (D92): how many signals and companies, and how many days the daily 3 take.
CREATE OR REPLACE FUNCTION public.crm_signal_notes_estimate(
  p_organization_id text,
  p_connection_id   uuid,
  p_days            integer DEFAULT 30
) RETURNS jsonb
LANGUAGE sql
STABLE
SECURITY DEFINER
SET search_path = public, pg_temp
AS $$
  WITH k AS (
    SELECT k.company_id, count(*) AS n
      FROM public.crm_signal_note_candidates(p_organization_id, p_connection_id,
             now() - make_interval(days => LEAST(GREATEST(COALESCE(p_days, 30), 0), 30))) k
     GROUP BY k.company_id
  )
  SELECT jsonb_build_object('signals', COALESCE(sum(k.n), 0), 'companies', count(*),
                            'days', COALESCE(max(ceil(k.n / 3.0)), 0))
    FROM k
$$;

-- 8. What Sellton wrote (D98) ---------------------------------------------------------------------------------------------
-- The push rows of crm_sync_audit for one connection, newest first, 50 to a page (p_before_id: the last id of the page
-- before). Read only. The audit keeps 90 days.
CREATE OR REPLACE FUNCTION public.crm_written_list(
  p_organization_id text,
  p_connection_id   uuid,
  p_limit           integer DEFAULT 50,
  p_before_id       bigint DEFAULT NULL
) RETURNS TABLE (id bigint, object text, sellton_id uuid, remote_id text, field text, before_value text,
                 after_value text, created_at timestamptz)
LANGUAGE sql
STABLE
SECURITY DEFINER
SET search_path = public, pg_temp
AS $$
  SELECT a.id, a.object, a.sellton_id, a.remote_id, a.field, a.before_value, a.after_value, a.created_at
    FROM public.crm_sync_audit a
   WHERE a.organization_id = p_organization_id AND a.connection_id = p_connection_id AND a.direction = 'push'
     AND (p_before_id IS NULL OR a.id < p_before_id)
   ORDER BY a.id DESC
   LIMIT LEAST(GREATEST(COALESCE(p_limit, 50), 1), 200)
$$;


-- 9. Two bodies of before, one change each -------------------------------------------------------------------------------
-- 521's crm_outbox_sweep; the only change is the `from` of the push pipeline in the part `unlinked` (D96).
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
  v_limit integer := LEAST(GREATEST(COALESCE(p_limit, 1000), 1), 1000);
  v_rows jsonb;
BEGIN
  IF v_conn.status <> 'active' OR NOT public.crm_provider_is_crm(v_conn.provider) THEN
    RETURN jsonb_build_object('added', 0, 'dropped', 0, 'job_queued', false);
  END IF;
  WITH opted AS (
    SELECT x.sellton_id, min(x.id) AS at
      FROM public.crm_external_ids x
      JOIN public.contacts ct ON ct.id = x.sellton_id AND ct.organization_id = p_organization_id
     WHERE x.connection_id = p_connection_id AND x.organization_id = p_organization_id AND x.object = 'person'
       AND x.tombstoned_at IS NULL AND x.remote_deleted_at IS NULL AND x.opt_out_pushed_at IS NULL
       AND (ct.do_not_contact OR ct.unsubscribed_at IS NOT NULL)
       -- D34: only when the admin named the remote's field
       AND EXISTS (SELECT 1 FROM public.crm_field_maps f
                    WHERE f.connection_id = p_connection_id AND f.object = 'person' AND f.map_kind = 'do_not_contact'
                      AND f.remote_key IS NOT NULL)
       AND NOT EXISTS (SELECT 1 FROM public.crm_sync_outbox o
                        WHERE o.connection_id = p_connection_id AND o.object = 'person' AND o.sellton_id = x.sellton_id
                          AND (o.status IN ('waiting', 'in_flight')
                               OR (o.status = 'failed' AND o.finished_at > now() - interval '1 day')
                               OR (o.status = 'done' AND o.finished_at > now() - interval '1 day'
                                   AND o.finished_at >= GREATEST(ct.updated_at, x.updated_at))))
     GROUP BY x.sellton_id
     ORDER BY min(x.id)
     LIMIT (v_limit + 1) / 2
  ), changed AS (
    SELECT x.object, x.sellton_id, min(r.updated_at) AS updated_at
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
       -- 521: what a lookup filled is not the customer's: a company nobody else touched is no change of Sellton's
       AND NOT (x.object = 'company' AND EXISTS (
             SELECT 1 FROM public.company_work_queue q
              WHERE q.company_id = x.sellton_id AND q.kind = 'details' AND q.company_after = r.updated_at
                AND q.company_before <= GREATEST(x.created_at, COALESCE(x.last_pulled_at, x.created_at),
                                                 COALESCE(x.last_pushed_at, x.created_at)) + interval '1 minute'))
       AND NOT EXISTS (SELECT 1 FROM public.crm_sync_outbox o
                        WHERE o.connection_id = p_connection_id AND o.object = x.object
                          AND o.sellton_id = x.sellton_id
                          AND (o.status IN ('waiting', 'in_flight')
                               OR (o.status = 'failed' AND o.finished_at >= r.updated_at)))
     GROUP BY x.object, x.sellton_id
     ORDER BY min(r.updated_at)
     LIMIT v_limit
  ), unlinked AS (
    -- D21: a deal made in Sellton (by a person or by a reply) in the connection's push pipeline, not yet linked
    SELECT 'deal'::text AS object, d.id AS sellton_id, d.created_at
      FROM public.deals d
     WHERE d.organization_id = p_organization_id
       AND d.pipeline_id::text = v_conn.settings->>'push_pipeline_id'
       AND d.source_kind IS DISTINCT FROM 'crm_sync'
       -- 557 (D96): from the moment the push pipeline was chosen in the app; no stamp reads as before
       AND d.created_at > GREATEST(v_conn.created_at,
                                   COALESCE(public.crm_switch_time(v_conn.settings, 'push_pipeline', 'from'), v_conn.created_at))
       AND NOT EXISTS (SELECT 1 FROM public.crm_external_ids x
                        WHERE x.organization_id = p_organization_id AND x.object = 'deal' AND x.sellton_id = d.id
                          AND x.connection_id = p_connection_id)
       AND NOT EXISTS (SELECT 1 FROM public.crm_sync_outbox o
                        WHERE o.connection_id = p_connection_id AND o.object = 'deal' AND o.sellton_id = d.id
                          AND (o.status IN ('waiting', 'in_flight')
                               -- 508: what it waited for is linked since: once more
                               OR (o.status = 'failed' AND NOT (o.error_code = 'create_not_certain' AND EXISTS (
                                     SELECT 1 FROM public.crm_external_ids x
                                      WHERE x.connection_id = p_connection_id AND x.organization_id = p_organization_id
                                        AND ((x.object = 'person' AND x.sellton_id = d.primary_contact_id)
                                             OR (x.object = 'company' AND x.sellton_id = d.company_id))
                                        AND x.tombstoned_at IS NULL AND x.remote_deleted_at IS NULL
                                        AND x.created_at > o.finished_at)))))
     ORDER BY d.created_at
     LIMIT v_limit
  ), queued AS (
    SELECT 0 AS part, row_number() OVER (ORDER BY op.at) AS n, 'person'::text AS object, op.sellton_id,
           'update'::text AS operation
      FROM opted op
    UNION ALL
    SELECT 1, row_number() OVER (ORDER BY ch.updated_at), ch.object, ch.sellton_id, 'update' FROM changed ch
     WHERE NOT (ch.object = 'person' AND ch.sellton_id IN (SELECT op.sellton_id FROM opted op))
    UNION ALL
    SELECT 1, row_number() OVER (ORDER BY u.created_at), u.object, u.sellton_id, 'create' FROM unlinked u
  )
  SELECT COALESCE(jsonb_agg(z.row), '[]'::jsonb) INTO v_rows FROM (
    SELECT jsonb_build_object('object', q.object, 'sellton_id', q.sellton_id, 'operation', q.operation) AS row
      FROM queued q ORDER BY q.part, q.n, q.operation LIMIT v_limit
  ) z;
  IF jsonb_array_length(v_rows) = 0 THEN
    RETURN jsonb_build_object('added', 0, 'dropped', 0, 'job_queued', false);
  END IF;
  RETURN public.crm_outbox_add(p_organization_id, p_connection_id, v_rows);
END;
$$;


-- 507's crm_outbox_finish; the only change: a row that ends ok keeps the push's reason (switched_off, D95).
CREATE OR REPLACE FUNCTION public.crm_outbox_finish(
  p_organization_id text,
  p_connection_id   uuid,
  p_rows            jsonb
) RETURNS jsonb
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = public, pg_temp
AS $$
DECLARE
  r jsonb;
  o public.crm_sync_outbox;
  v_done integer := 0; v_retried integer := 0; v_failed integer := 0; v_folded integer := 0;
  v_twin bigint;
  v_wait interval;
  v_try integer;
BEGIN
  PERFORM public.crm_connection_of(p_organization_id, p_connection_id);
  IF p_rows IS NULL OR jsonb_typeof(p_rows) <> 'array' OR jsonb_array_length(p_rows) > 1000 THEN
    RAISE EXCEPTION 'crm_outbox_finish: rows must be an array of at most 1000' USING ERRCODE = '22023';
  END IF;
  FOR r IN SELECT value FROM jsonb_array_elements(p_rows) LOOP
    SELECT * INTO o FROM public.crm_sync_outbox x
     WHERE x.id = (r->>'id')::bigint AND x.connection_id = p_connection_id
       AND x.organization_id = p_organization_id AND x.status = 'in_flight'
     FOR UPDATE;
    CONTINUE WHEN o.id IS NULL;

    IF COALESCE((r->>'ok')::boolean, false) THEN
      UPDATE public.crm_sync_outbox x
         SET status = 'done', remote_id = NULLIF(r->>'remote_id', ''), pushed_hash = NULLIF(r->>'pushed_hash', ''),
             error_code = NULLIF(left(r->>'reason', 100), ''), error_text = NULL, in_flight_until = NULL, finished_at = now(),
             updated_at = now()
       WHERE x.id = o.id;
      IF NULLIF(r->>'remote_id', '') IS NOT NULL THEN
        INSERT INTO public.crm_external_ids AS l (organization_id, connection_id, object, sellton_id, remote_id,
                                                   field_hash, last_pushed_at)
        VALUES (p_organization_id, p_connection_id, o.object, o.sellton_id, r->>'remote_id',
                NULLIF(r->>'pushed_hash', ''), now())
        ON CONFLICT (connection_id, object, remote_id) DO UPDATE
           SET field_hash = COALESCE(EXCLUDED.field_hash, l.field_hash), last_pushed_at = now(), updated_at = now();
        UPDATE public.crm_external_ids l SET last_pushed_at = now(), updated_at = now()
         WHERE l.connection_id = p_connection_id AND l.organization_id = p_organization_id AND l.object = o.object
           AND l.sellton_id = o.sellton_id AND l.remote_id <> r->>'remote_id'
           AND l.tombstoned_at IS NULL AND l.remote_deleted_at IS NULL;
      END IF;
      v_done := v_done + 1;
    ELSE
      v_try := CASE WHEN r->>'count' = 'false' THEN 0 ELSE 1 END;
      SELECT w.id INTO v_twin FROM public.crm_sync_outbox w
       WHERE w.connection_id = o.connection_id AND w.object = o.object AND w.sellton_id = o.sellton_id
         AND w.status = 'waiting';
      IF v_try = 1 AND o.attempts + 1 > 3 THEN
        UPDATE public.crm_sync_outbox x
           SET status = 'failed', attempts = o.attempts + 1, error_code = left(r->>'error_code', 100),
               error_text = left(r->>'error_text', 300), in_flight_until = NULL, finished_at = now(), updated_at = now()
         WHERE x.id = o.id;
        INSERT INTO public.crm_sync_issues (organization_id, connection_id, object, remote_id, kind, reason, sellton_id)
        VALUES (p_organization_id, p_connection_id, o.object, o.remote_id, 'push_failed',
                left(COALESCE(r->>'error_code', 'failed'), 300), o.sellton_id);
        v_failed := v_failed + 1;
      ELSIF v_twin IS NOT NULL THEN
        -- a newer change of the record waits: this row's fields go into it
        UPDATE public.crm_sync_outbox w
           SET fields = ARRAY(SELECT DISTINCT f FROM unnest(w.fields || o.fields) f ORDER BY f),
               operation = CASE WHEN o.operation = 'create' THEN 'create' ELSE w.operation END,
               attempts = GREATEST(w.attempts, o.attempts + v_try), updated_at = now()
         WHERE w.id = v_twin;
        UPDATE public.crm_sync_outbox x
           SET status = 'done', error_code = 'folded', in_flight_until = NULL, finished_at = now(), updated_at = now()
         WHERE x.id = o.id;
        v_folded := v_folded + 1;
      ELSE
        v_wait := COALESCE(make_interval(secs => NULLIF(r->>'retry_after_seconds', '')::numeric),
                           CASE o.attempts WHEN 0 THEN interval '1 minute' WHEN 1 THEN interval '5 minutes'
                                ELSE interval '30 minutes' END);
        UPDATE public.crm_sync_outbox x
           SET status = 'waiting', attempts = o.attempts + v_try, run_after = now() + v_wait,
               error_code = left(r->>'error_code', 100), error_text = left(r->>'error_text', 300),
               in_flight_until = NULL, updated_at = now()
         WHERE x.id = o.id;
        v_retried := v_retried + 1;
      END IF;
    END IF;
  END LOOP;
  RETURN jsonb_build_object('done', v_done, 'retried', v_retried, 'failed', v_failed, 'folded', v_folded);
END;
$$;


-- 10. Who may call -------------------------------------------------------------------------------------------------------
REVOKE ALL ON FUNCTION public.companies_keep_updated_at_for_signal_marks() FROM PUBLIC, anon, authenticated;
REVOKE ALL ON FUNCTION public.crm_switch_default(text) FROM PUBLIC, anon, authenticated;
REVOKE ALL ON FUNCTION public.crm_switch_time(jsonb, text, text) FROM PUBLIC, anon, authenticated;
REVOKE ALL ON FUNCTION public.crm_switch_on(jsonb, text) FROM PUBLIC, anon, authenticated;
REVOKE ALL ON FUNCTION public.crm_switch_from(jsonb, text) FROM PUBLIC, anon, authenticated;
REVOKE ALL ON FUNCTION public.crm_set_connection_switch(text, uuid, text, boolean, text, timestamptz) FROM PUBLIC, anon, authenticated;
REVOKE ALL ON FUNCTION public.signal_crm_company_scope(text, uuid, boolean) FROM PUBLIC, anon, authenticated;
REVOKE ALL ON FUNCTION public.signal_crm_watch_estimate(text, uuid) FROM PUBLIC, anon, authenticated;
REVOKE ALL ON FUNCTION public.crm_signal_note_candidates(text, uuid, timestamptz) FROM PUBLIC, anon, authenticated;
REVOKE ALL ON FUNCTION public.crm_signal_notes_queue(text, timestamptz) FROM PUBLIC, anon, authenticated;
REVOKE ALL ON FUNCTION public.crm_signal_notes_estimate(text, uuid, integer) FROM PUBLIC, anon, authenticated;
REVOKE ALL ON FUNCTION public.crm_written_list(text, uuid, integer, bigint) FROM PUBLIC, anon, authenticated;
GRANT EXECUTE ON FUNCTION public.crm_switch_default(text) TO service_role;
GRANT EXECUTE ON FUNCTION public.crm_switch_time(jsonb, text, text) TO service_role;
GRANT EXECUTE ON FUNCTION public.crm_switch_on(jsonb, text) TO service_role;
GRANT EXECUTE ON FUNCTION public.crm_switch_from(jsonb, text) TO service_role;
GRANT EXECUTE ON FUNCTION public.crm_set_connection_switch(text, uuid, text, boolean, text, timestamptz) TO service_role;
GRANT EXECUTE ON FUNCTION public.signal_crm_company_scope(text, uuid, boolean) TO service_role;
GRANT EXECUTE ON FUNCTION public.signal_crm_watch_estimate(text, uuid) TO service_role;
GRANT EXECUTE ON FUNCTION public.crm_signal_note_candidates(text, uuid, timestamptz) TO service_role;
GRANT EXECUTE ON FUNCTION public.crm_signal_notes_queue(text, timestamptz) TO service_role;
GRANT EXECUTE ON FUNCTION public.crm_signal_notes_estimate(text, uuid, integer) TO service_role;
GRANT EXECUTE ON FUNCTION public.crm_written_list(text, uuid, integer, bigint) TO service_role;
REVOKE ALL ON TABLE public.crm_system_notes FROM PUBLIC, anon, authenticated;
GRANT ALL ON TABLE public.crm_system_notes TO service_role;

-- Verify:
-- select public.crm_connection_admin_keys();                           -> ten keys, switches among them
-- select count(*) from public.crm_system_notes;                         -> 0
-- select count(*) from public.signal_scope_companies('<org>', true);   -> as before (no connection has the switch yet)
