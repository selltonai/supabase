-- Reverses 557: 511's admin keys, 520's signal_scope_companies, 521's crm_outbox_sweep and 507's crm_outbox_finish again;
-- the switch functions, the CRM company scope and count, the signal note functions, the written list and crm_system_notes
-- go. Roll back the app first, then Modal, then this. Not recoverable: the switch changes in crm_sync_audit (deleted here,
-- the column goes) and the rows of crm_system_notes (the notes already written stay in the CRM). settings.switches stays
-- on the connections and is read by nothing after this.
SET LOCAL lock_timeout = '10s';

DROP FUNCTION IF EXISTS public.crm_written_list(text, uuid, integer, bigint);
DROP FUNCTION IF EXISTS public.crm_signal_notes_estimate(text, uuid, integer);
DROP FUNCTION IF EXISTS public.crm_signal_notes_queue(text, timestamptz);
DROP FUNCTION IF EXISTS public.crm_signal_note_candidates(text, uuid, timestamptz);
DROP FUNCTION IF EXISTS public.signal_crm_watch_estimate(text, uuid);
DROP FUNCTION IF EXISTS public.signal_crm_company_scope(text, uuid, boolean);
DROP FUNCTION IF EXISTS public.crm_set_connection_switch(text, uuid, text, boolean, text, timestamptz);
DROP TABLE IF EXISTS public.crm_system_notes;
DROP TRIGGER IF EXISTS zz_companies_keep_updated_at_for_signal_marks ON public.companies;
DROP FUNCTION IF EXISTS public.companies_keep_updated_at_for_signal_marks();

-- 520's scope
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
  )
  SELECT co.id, co.domain, co.linkedin_url, co.brain_company_id, co.brain_requested_at,
         co.signals_history_read_at, co.signals_history_skipped_at
  FROM scope
  JOIN public.companies co ON co.id = scope.company_id
  WHERE co.organization_id = signal_scope_companies.organization_id
    AND (signal_scope_companies.include_without_domain OR co.domain IS NOT NULL);
$$;

COMMENT ON FUNCTION public.signal_scope_companies(text, boolean) IS
  'The companies a workspace watches for Brain signals (D3): in an active play, in a finished play (paused, discovery_completed, completed, fully_completed) changed in the last 6 months once the poll stamped the workspace and general_settings.signals.finished_plays is not false (441), with a deal (open, Won or Lost, 426) that no CSV import and no CRM sync made, with a deal of a ticked import (crm_imports.options.signals) or of a ticked CRM connection (settings.watch_signals) (509), in a list marked in general_settings.signals.list_ids, or switched on by a person (companies.signals_watch, 520). By default only those with a domain, which is what a history read touches; include_without_domain lets the poll count the ones it skips.';

REVOKE ALL ON FUNCTION public.signal_scope_companies(text, boolean) FROM PUBLIC, anon, authenticated;
GRANT EXECUTE ON FUNCTION public.signal_scope_companies(text, boolean) TO service_role;


-- 521's sweep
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
       AND d.created_at > v_conn.created_at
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


-- 507's finish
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
             error_code = NULL, error_text = NULL, in_flight_until = NULL, finished_at = now(), updated_at = now()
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


DROP FUNCTION IF EXISTS public.crm_switch_from(jsonb, text);
DROP FUNCTION IF EXISTS public.crm_switch_on(jsonb, text);
DROP FUNCTION IF EXISTS public.crm_switch_time(jsonb, text, text);
DROP FUNCTION IF EXISTS public.crm_switch_default(text);

-- 511's admin keys
CREATE OR REPLACE FUNCTION public.crm_connection_admin_keys()
RETURNS text[]
LANGUAGE sql
IMMUTABLE
AS $$ SELECT ARRAY['mostly_private_ok', 'pull_activity_tasks', 'pull_filter_remote_id', 'pull_pipeline_remote_ids', 'pull_private_records', 'push_pipeline_id', 'watch_signals']::text[] $$;

-- the audit as 502 made it
DELETE FROM public.crm_sync_audit WHERE direction = 'admin' OR object = 'connection';
ALTER TABLE public.crm_sync_audit DROP CONSTRAINT IF EXISTS crm_sync_audit_direction_check;
ALTER TABLE public.crm_sync_audit ADD CONSTRAINT crm_sync_audit_direction_check CHECK (direction IN ('pull', 'push'));
ALTER TABLE public.crm_sync_audit DROP CONSTRAINT IF EXISTS crm_sync_audit_object_check;
ALTER TABLE public.crm_sync_audit ADD CONSTRAINT crm_sync_audit_object_check CHECK (object IN (
    'user', 'company', 'person', 'pipeline', 'stage', 'offer', 'deal', 'deal_line', 'note', 'activity', 'label',
    'close_reason'));
ALTER TABLE public.crm_sync_audit DROP COLUMN IF EXISTS actor_user_id;
