-- Reverses 564: crm_backfill_queue, crm_backfill_stop, crm_backfill_status and crm_take_names_candidates go back to their
-- 562 bodies (copied as they are), the helper crm_backfill_sent goes, and the column crm_backfills.sent with it. Roll back
-- Modal first (its resolver closes issues whose name came back, harmless either way), then this. Nothing written in the
-- CRM changes; issues resolved stay resolved; the progress reads as 562 read it again (sent = queued - waiting).
SET LOCAL lock_timeout = '10s';

-- 5. The queue (before start, which calls it) ----------------------------------------------------------------------------
-- For every running job of the workspace: a disconnected connection ends it; its switch off (or no push pipeline) stops
-- it; a paused or not active connection waits. Else the next rows after its cursor go to the outbox, at most 500 waiting
-- backfill rows per connection. A job with nothing after its cursor and nothing waiting is done. Answers the rows added.
CREATE OR REPLACE FUNCTION public.crm_backfill_queue(p_organization_id text)
RETURNS integer
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = public, pg_temp
AS $$
DECLARE
  b public.crm_backfills;
  c public.crm_connections;
  v_room integer;
  v_rows jsonb;
  v_last text;
  v_n integer;
  v_total integer := 0;
  v_marks text[] := ARRAY[public.crm_backfill_mark('push_tasks'), public.crm_backfill_mark('push_fill_blanks'),
                          public.crm_backfill_mark('push_pipeline')];
BEGIN
  FOR b IN SELECT * FROM public.crm_backfills f
            WHERE f.organization_id = p_organization_id AND f.status = 'running' AND f.switch <> 'apply_names'
            ORDER BY f.started_at LOOP
    SELECT * INTO c FROM public.crm_connections x WHERE x.id = b.connection_id;
    IF c.id IS NULL OR c.status = 'disconnected' OR NOT public.crm_provider_is_crm(c.provider) THEN
      UPDATE public.crm_backfills SET status = 'ended', stop_reason = 'disconnected', finished_at = now(), updated_at = now()
       WHERE id = b.id;
      CONTINUE;
    END IF;
    IF NOT public.crm_switch_on(c.settings, b.switch)
       OR (b.switch = 'push_pipeline' AND NULLIF(c.settings->>'push_pipeline_id', '') IS NULL) THEN
      UPDATE public.crm_backfills SET status = 'stopped', stop_reason = 'switched_off', finished_at = now(), updated_at = now()
       WHERE id = b.id;
      CONTINUE;
    END IF;
    CONTINUE WHEN c.status <> 'active' OR c.paused;   -- a pause or a reconnect waits, then goes on
    PERFORM pg_advisory_xact_lock(hashtext('crm_backfill:' || c.id::text));
    SELECT 500 - count(*) INTO v_room
      FROM public.crm_sync_outbox o
     WHERE o.connection_id = c.id AND o.status IN ('waiting', 'in_flight') AND o.fields && v_marks;
    IF v_room > 0 THEN
      WITH nxt AS (
        SELECT k.key, k.object, k.sellton_id, k.operation
          FROM public.crm_backfill_candidates(p_organization_id, c.id, b.switch, b.upto) k
         WHERE b.cursor_key IS NULL OR k.key > b.cursor_key
         ORDER BY k.key
         LIMIT v_room
      )
      SELECT jsonb_agg(jsonb_build_object('object', n.object, 'sellton_id', n.sellton_id, 'operation', n.operation,
                                          'fields', jsonb_build_array(public.crm_backfill_mark(b.switch))) ORDER BY n.key),
             max(n.key), count(*)
        INTO v_rows, v_last, v_n
        FROM nxt n;
      IF COALESCE(v_n, 0) > 0 THEN
        PERFORM public.crm_outbox_add(p_organization_id, c.id, v_rows);
        UPDATE public.crm_backfills SET cursor_key = v_last, queued = queued + v_n, updated_at = now() WHERE id = b.id;
        v_total := v_total + v_n;
        CONTINUE;
      END IF;
    END IF;
    -- nothing after the cursor: done once its last rows are out of the outbox
    IF NOT EXISTS (SELECT 1 FROM public.crm_backfill_candidates(p_organization_id, c.id, b.switch, b.upto) k
                    WHERE b.cursor_key IS NULL OR k.key > b.cursor_key)
       AND NOT EXISTS (SELECT 1 FROM public.crm_sync_outbox o
                        WHERE o.connection_id = c.id AND o.status IN ('waiting', 'in_flight')
                          AND o.fields @> ARRAY[public.crm_backfill_mark(b.switch)]) THEN
      UPDATE public.crm_backfills SET status = 'done', finished_at = now(), updated_at = now() WHERE id = b.id;
    END IF;
  END LOOP;
  RETURN v_total;
END;
$$;

COMMENT ON FUNCTION public.crm_backfill_queue(text) IS
  '562 (D94): hands the next rows of every running backfill of the workspace to the outbox (at most 500 waiting per connection, marked backfill:<switch>); ends, stops or finishes jobs. Called by the hourly sweep and by crm_backfill_start. Runs twice = the second run adds nothing it already added.';
-- An admin stops the running job of a switch. Its rows that wait only for it end as done with the reason
-- backfill_stopped (nothing is deleted; what was written stays). No job running: answers null.
CREATE OR REPLACE FUNCTION public.crm_backfill_stop(
  p_organization_id text,
  p_connection_id   uuid,
  p_switch          text,
  p_actor_user_id   text
) RETURNS jsonb
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = public, pg_temp
AS $$
DECLARE
  v public.crm_connections := public.crm_connection_of(p_organization_id, p_connection_id);
  v_row public.crm_backfills;
BEGIN
  PERFORM pg_advisory_xact_lock(hashtext('crm_backfill:' || v.id::text));
  UPDATE public.crm_backfills f
     SET status = 'stopped', stop_reason = 'stopped', stopped_by = left(p_actor_user_id, 200), finished_at = now(),
         updated_at = now()
   WHERE f.connection_id = v.id AND f.switch = p_switch AND f.status = 'running'
  RETURNING * INTO v_row;
  IF v_row.id IS NULL THEN
    RETURN NULL;
  END IF;
  UPDATE public.crm_sync_outbox o
     SET status = 'done', error_code = 'backfill_stopped', finished_at = now(), updated_at = now()
   WHERE o.connection_id = v.id AND o.status = 'waiting' AND o.fields = ARRAY[public.crm_backfill_mark(p_switch)];
  INSERT INTO public.crm_sync_audit (organization_id, connection_id, run_id, object, sellton_id, remote_id, field,
                                     before_value, after_value, direction, actor_user_id)
  VALUES (p_organization_id, v.id, NULL, 'connection', v.id, NULL, 'backfill:' || p_switch, NULL,
          'stopped, ' || v_row.queued || ' of ' || v_row.total, 'admin', left(p_actor_user_id, 200));
  RETURN to_jsonb(v_row);
END;
$$;

-- 6. Progress -------------------------------------------------------------------------------------------------------------
-- The newest job of each switch: total, handed to the outbox (queued), still waiting there, and so sent (queued - waiting).
CREATE OR REPLACE FUNCTION public.crm_backfill_status(
  p_organization_id text,
  p_connection_id   uuid
) RETURNS jsonb
LANGUAGE sql
STABLE
SECURITY DEFINER
SET search_path = public, pg_temp
AS $$
  SELECT COALESCE(jsonb_agg(jsonb_build_object(
           'switch', f.switch, 'how', f.how, 'status', f.status, 'total', f.total, 'queued', f.queued,
           'waiting', w.n, 'sent', GREATEST(f.queued - w.n, 0), 'stop_reason', f.stop_reason,
           'started_at', f.started_at, 'finished_at', f.finished_at) ORDER BY f.switch), '[]'::jsonb)
    FROM (SELECT DISTINCT ON (x.switch) x.*
            FROM public.crm_backfills x
           WHERE x.organization_id = p_organization_id AND x.connection_id = p_connection_id
           ORDER BY x.switch, x.started_at DESC) f
    CROSS JOIN LATERAL (
      SELECT CASE WHEN f.status = 'running' THEN (
               SELECT count(*)::integer FROM public.crm_sync_outbox o
                WHERE o.connection_id = f.connection_id AND o.status IN ('waiting', 'in_flight')
                  AND o.fields @> ARRAY[public.crm_backfill_mark(f.switch)])
             ELSE 0 END AS n) w
$$;

-- 7. Names from the CRM now (switch 13) -----------------------------------------------------------------------------------
-- The open rename_not_applied issues of a connection (the resolver wrote "the source calls it|them <name>"), one per
-- record (the newest), on a live link, and not a name the admin's field rules keep in Sellton (a field map of name, first
-- or last name that only pushes or that Sellton wins).
CREATE OR REPLACE FUNCTION public.crm_take_names_candidates(
  p_organization_id text,
  p_connection_id   uuid
)
RETURNS TABLE (issue_id bigint, object text, sellton_id uuid, name text)
LANGUAGE sql
STABLE
SET search_path = public, pg_temp
AS $$
  SELECT k.issue_id, k.object, k.sellton_id, k.name
    FROM (
      SELECT DISTINCT ON (i.object, i.sellton_id) i.id AS issue_id, i.object, i.sellton_id,
             btrim(substring(i.reason FROM '^the source calls (?:it|them) (.+)$')) AS name
        FROM public.crm_sync_issues i
       WHERE i.organization_id = p_organization_id AND i.connection_id = p_connection_id
         AND i.kind = 'rename_not_applied' AND i.resolved_at IS NULL
         AND i.object IN ('company', 'person') AND i.sellton_id IS NOT NULL
         AND i.reason ~ '^the source calls (it|them) .'
         AND EXISTS (SELECT 1 FROM public.crm_external_ids x
                      WHERE x.connection_id = p_connection_id AND x.organization_id = p_organization_id
                        AND x.object = i.object AND x.sellton_id = i.sellton_id
                        AND x.tombstoned_at IS NULL AND x.remote_deleted_at IS NULL)
         AND NOT EXISTS (SELECT 1 FROM public.crm_field_maps f
                          WHERE f.connection_id = p_connection_id AND f.object = i.object AND f.map_kind = 'field'
                            AND f.sellton_key IN ('name', 'firstname', 'lastname')
                            AND (f.direction = 'push' OR f.wins = 'sellton'))
       ORDER BY i.object, i.sellton_id, i.id DESC
    ) k
   WHERE NULLIF(k.name, '') IS NOT NULL
$$;

DROP FUNCTION IF EXISTS public.crm_backfill_sent(public.crm_backfills);
ALTER TABLE public.crm_backfills DROP CONSTRAINT IF EXISTS crm_backfills_sent_check;
ALTER TABLE public.crm_backfills DROP COLUMN IF EXISTS sent;

REVOKE ALL ON FUNCTION public.crm_backfill_queue(text) FROM PUBLIC, anon, authenticated;
REVOKE ALL ON FUNCTION public.crm_backfill_stop(text, uuid, text, text) FROM PUBLIC, anon, authenticated;
REVOKE ALL ON FUNCTION public.crm_backfill_status(text, uuid) FROM PUBLIC, anon, authenticated;
REVOKE ALL ON FUNCTION public.crm_take_names_candidates(text, uuid) FROM PUBLIC, anon, authenticated;
GRANT EXECUTE ON FUNCTION public.crm_backfill_queue(text) TO service_role;
GRANT EXECUTE ON FUNCTION public.crm_backfill_stop(text, uuid, text, text) TO service_role;
GRANT EXECUTE ON FUNCTION public.crm_backfill_status(text, uuid) TO service_role;
GRANT EXECUTE ON FUNCTION public.crm_take_names_candidates(text, uuid) TO service_role;
