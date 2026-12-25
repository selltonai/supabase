-- ============================================================
-- Migration: 564_crm-backfill-progress-and-current-names
-- Date:      2026-12-17
-- Purpose:   Two faults the stage QA of lane A2 found in 562 (reads/CRM2_LANES_D_A2_ON_STAGE_2026_12_17.md, A6 and A11).
--            One layer: no vendor name in this file.
--            A6. A backfill stopped at 10 of 20 said "20 of 20 sent": crm_backfill_status took sent = queued - waiting and
--                counted waiting rows only while the job ran, so the rows the stop ended (backfill_stopped) counted as
--                sent; the stop's audit line said "queued of total". Now sent = the job's outbox rows the push ended as
--                done with no reason (written, or nothing was left to write for that record); never the rows the stop
--                ended, rows folded into another, rows that failed or rows ended because the switch was off. A job that
--                ends (stopped, done, ended) keeps that count in the new column crm_backfills.sent, taken at that moment,
--                so the answer stays right after the outbox purge (30 days); a running job counts it live. The stop's
--                audit line says "stopped, <sent> of <total>". The status answer keeps its shape (sent, total, queued,
--                waiting, ...): the app needs no change. waiting is now also counted on a job that ended (rows that held
--                a person's own change too are not ended by a stop and still go out).
--            A11. "Take names" (switch 13) took a stale name: crm_take_names_candidates read the name only from the text
--                of the newest open rename_not_applied issue. Now the name is the CRM's current name as Sellton last read
--                it: the newest staged row of the link's remote record (crm_sync_records, name, or first and last name
--                of a person). That row's payload is cut after 14 days (502's purge): then the issue's name is used only
--                when nothing was read of that record after the issue was written, else the name is unknown and the
--                record is left out. A record whose current CRM name is already Sellton's name is left out (compared as
--                482 compares names). The resolver closes such an issue when the name comes back (Modal, same fix).
-- Projects:  selltonai-database/supabase (owner); selltonai-modal (crm_connect push, store, resolver) and selltonai (the
--            CRM settings routes) call the functions; no caller changes.
-- Contract:  Additive. No signature changes; one nullable column crm_backfills.sent and one helper function
--            crm_backfill_sent. Replaced: crm_backfill_queue, crm_backfill_stop, crm_backfill_status,
--            crm_take_names_candidates (crm_take_names and crm_take_names_preview read it and take the fix as they are).
-- Depends:   482, 502, 557, 562.
-- Rollback:  rollback/564_crm-backfill-progress-and-current-names.rollback.sql
-- ============================================================
SET LOCAL lock_timeout = '10s';

-- A6. Progress -----------------------------------------------------------------------------------------------------------
ALTER TABLE public.crm_backfills ADD COLUMN IF NOT EXISTS sent integer;
ALTER TABLE public.crm_backfills DROP CONSTRAINT IF EXISTS crm_backfills_sent_check;
ALTER TABLE public.crm_backfills ADD CONSTRAINT crm_backfills_sent_check CHECK (sent IS NULL OR sent >= 0);
COMMENT ON COLUMN public.crm_backfills.sent IS
  '564 (QA A6): how many of the job''s rows the push ended as done with no reason, taken when the job ended (stopped, done, ended). NULL while it runs (counted live) and on a job that ended before 564 (counted live as well).';

-- The job's rows the push ended as done with no reason since the job started: its mark on the row (a mark merged into a
-- person's own change counts too), never backfill_stopped, folded, switched_off or a failure. At most what was queued.
CREATE OR REPLACE FUNCTION public.crm_backfill_sent(p_job public.crm_backfills)
RETURNS integer
LANGUAGE sql
STABLE
SET search_path = public, pg_temp
AS $$
  SELECT LEAST(count(*)::integer, p_job.queued)
    FROM public.crm_sync_outbox o
   WHERE o.connection_id = p_job.connection_id
     AND o.fields @> ARRAY[public.crm_backfill_mark(p_job.switch)]
     AND o.status = 'done' AND o.error_code IS NULL
     AND o.finished_at >= p_job.started_at
     AND (p_job.finished_at IS NULL OR p_job.status = 'running' OR o.finished_at <= p_job.finished_at)
$$;

COMMENT ON FUNCTION public.crm_backfill_sent(public.crm_backfills) IS
  '564 (QA A6): the rows of a backfill job the push really ended (done, no reason), at most its queued count.';

-- 562's crm_backfill_queue; the only change: a job that ends here (ended, stopped by its switch, done) keeps its sent count.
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
      UPDATE public.crm_backfills SET status = 'ended', stop_reason = 'disconnected', sent = public.crm_backfill_sent(b),
                                      finished_at = now(), updated_at = now()
       WHERE id = b.id;
      CONTINUE;
    END IF;
    IF NOT public.crm_switch_on(c.settings, b.switch)
       OR (b.switch = 'push_pipeline' AND NULLIF(c.settings->>'push_pipeline_id', '') IS NULL) THEN
      UPDATE public.crm_backfills SET status = 'stopped', stop_reason = 'switched_off', sent = public.crm_backfill_sent(b),
                                      finished_at = now(), updated_at = now()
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
      UPDATE public.crm_backfills SET status = 'done', sent = public.crm_backfill_sent(b), finished_at = now(),
                                      updated_at = now()
       WHERE id = b.id;
    END IF;
  END LOOP;
  RETURN v_total;
END;
$$;

COMMENT ON FUNCTION public.crm_backfill_queue(text) IS
  '562 (D94), 564: hands the next rows of every running backfill of the workspace to the outbox (at most 500 waiting per connection, marked backfill:<switch>); ends, stops or finishes jobs and keeps their sent count. Called by the hourly sweep and by crm_backfill_start. Runs twice = the second run adds nothing it already added.';

-- 562's crm_backfill_stop; the change: the rows the stop ends are ended first, then the job keeps what was really sent and
-- the audit line says it ("stopped, <sent> of <total>").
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
  SELECT * INTO v_row FROM public.crm_backfills f
   WHERE f.connection_id = v.id AND f.switch = p_switch AND f.status = 'running'
   FOR UPDATE;
  IF v_row.id IS NULL THEN
    RETURN NULL;
  END IF;
  UPDATE public.crm_sync_outbox o
     SET status = 'done', error_code = 'backfill_stopped', finished_at = now(), updated_at = now()
   WHERE o.connection_id = v.id AND o.status = 'waiting' AND o.fields = ARRAY[public.crm_backfill_mark(p_switch)];
  UPDATE public.crm_backfills f
     SET status = 'stopped', stop_reason = 'stopped', stopped_by = left(p_actor_user_id, 200),
         sent = public.crm_backfill_sent(v_row), finished_at = now(), updated_at = now()
   WHERE f.id = v_row.id
  RETURNING * INTO v_row;
  INSERT INTO public.crm_sync_audit (organization_id, connection_id, run_id, object, sellton_id, remote_id, field,
                                     before_value, after_value, direction, actor_user_id)
  VALUES (p_organization_id, v.id, NULL, 'connection', v.id, NULL, 'backfill:' || p_switch, NULL,
          'stopped, ' || v_row.sent || ' of ' || v_row.total, 'admin', left(p_actor_user_id, 200));
  RETURN to_jsonb(v_row);
END;
$$;

-- 562's crm_backfill_status, same answer shape. sent: the count a job kept when it ended, else counted live (a running job,
-- or one that ended before 564); apply_names: what was taken (queued), as before. waiting: rows still in the outbox with
-- the job's mark, on any job.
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
           'waiting', w.n,
           'sent', CASE WHEN f.switch = 'apply_names' THEN f.queued
                        WHEN f.status <> 'running' AND f.sent IS NOT NULL THEN f.sent
                        ELSE public.crm_backfill_sent(f) END,
           'stop_reason', f.stop_reason,
           'started_at', f.started_at, 'finished_at', f.finished_at) ORDER BY f.switch), '[]'::jsonb)
    FROM (SELECT DISTINCT ON (x.switch) x.*
            FROM public.crm_backfills x
           WHERE x.organization_id = p_organization_id AND x.connection_id = p_connection_id
           ORDER BY x.switch, x.started_at DESC) f
    CROSS JOIN LATERAL (
      SELECT CASE WHEN f.switch = 'apply_names' THEN 0 ELSE (
               SELECT count(*)::integer FROM public.crm_sync_outbox o
                WHERE o.connection_id = f.connection_id AND o.status IN ('waiting', 'in_flight')
                  AND o.fields @> ARRAY[public.crm_backfill_mark(f.switch)]) END AS n) w
$$;

-- A11. Names from the CRM now (switch 13) -----------------------------------------------------------------------------------
-- The records with an open rename_not_applied issue (the newest per record), on a live link, not a name the admin's field
-- rules keep in Sellton, with the CRM's current name as Sellton last read it: the newest staged row of the link's remote
-- record (not a row that read nothing). A payload cut by the purge: the issue's name when nothing of that record was
-- read after the issue, else unknown (left out). Left out as well: a record whose current CRM name is Sellton's name.
CREATE OR REPLACE FUNCTION public.crm_take_names_candidates(
  p_organization_id text,
  p_connection_id   uuid
)
RETURNS TABLE (issue_id bigint, object text, sellton_id uuid, name text)
LANGUAGE sql
STABLE
SET search_path = public, pg_temp
AS $$
  SELECT k.issue_id, k.object, k.sellton_id, n.crm_name
    FROM (
      SELECT DISTINCT ON (i.object, i.sellton_id) i.id AS issue_id, i.object, i.sellton_id, i.created_at AS issue_at,
             btrim(substring(i.reason FROM '^the source calls (?:it|them) (.+)$')) AS issue_name, x.remote_id
        FROM public.crm_sync_issues i
        JOIN LATERAL (SELECT l.remote_id FROM public.crm_external_ids l
                       WHERE l.connection_id = p_connection_id AND l.organization_id = p_organization_id
                         AND l.object = i.object AND l.sellton_id = i.sellton_id
                         AND l.tombstoned_at IS NULL AND l.remote_deleted_at IS NULL
                       ORDER BY (l.remote_id = i.remote_id) DESC, l.updated_at DESC
                       LIMIT 1) x ON true
       WHERE i.organization_id = p_organization_id AND i.connection_id = p_connection_id
         AND i.kind = 'rename_not_applied' AND i.resolved_at IS NULL
         AND i.object IN ('company', 'person') AND i.sellton_id IS NOT NULL
         AND i.reason ~ '^the source calls (it|them) .'
         AND NOT EXISTS (SELECT 1 FROM public.crm_field_maps f
                          WHERE f.connection_id = p_connection_id AND f.object = i.object AND f.map_kind = 'field'
                            AND f.sellton_key IN ('name', 'firstname', 'lastname')
                            AND (f.direction = 'push' OR f.wins = 'sellton'))
       ORDER BY i.object, i.sellton_id, i.id DESC
    ) k
    LEFT JOIN LATERAL (
      SELECT r.payload, r.created_at
        FROM public.crm_sync_records r
       WHERE r.connection_id = p_connection_id AND r.object = k.object AND r.remote_id = k.remote_id
         AND NOT COALESCE(r.payload ? 'not_read', false)
       ORDER BY r.id DESC
       LIMIT 1) s ON true
    CROSS JOIN LATERAL (
      SELECT CASE
               WHEN s.created_at IS NULL THEN k.issue_name
               WHEN s.payload IS NOT NULL AND k.object = 'company' THEN NULLIF(btrim(s.payload->>'name'), '')
               WHEN s.payload IS NOT NULL THEN COALESCE(
                 NULLIF(btrim(s.payload->>'name'), ''),
                 NULLIF(btrim(concat_ws(' ', NULLIF(btrim(s.payload->>'first_name'), ''),
                                             NULLIF(btrim(s.payload->>'last_name'), ''))), ''))
               WHEN s.created_at <= k.issue_at THEN k.issue_name
             END AS crm_name) n
    LEFT JOIN public.companies co
      ON k.object = 'company' AND co.id = k.sellton_id AND co.organization_id = p_organization_id
    LEFT JOIN public.contacts ct
      ON k.object = 'person' AND ct.id = k.sellton_id AND ct.organization_id = p_organization_id
   WHERE NULLIF(n.crm_name, '') IS NOT NULL
     AND lower(btrim(btrim(regexp_replace(n.crm_name, '\s+', ' ', 'g')), '.,;:'))
         IS DISTINCT FROM lower(btrim(btrim(regexp_replace(COALESCE(co.name, ct.name), '\s+', ' ', 'g')), '.,;:'))
$$;

-- Who may call ----------------------------------------------------------------------------------------------------------
REVOKE ALL ON FUNCTION public.crm_backfill_sent(public.crm_backfills) FROM PUBLIC, anon, authenticated;
REVOKE ALL ON FUNCTION public.crm_backfill_queue(text) FROM PUBLIC, anon, authenticated;
REVOKE ALL ON FUNCTION public.crm_backfill_stop(text, uuid, text, text) FROM PUBLIC, anon, authenticated;
REVOKE ALL ON FUNCTION public.crm_backfill_status(text, uuid) FROM PUBLIC, anon, authenticated;
REVOKE ALL ON FUNCTION public.crm_take_names_candidates(text, uuid) FROM PUBLIC, anon, authenticated;
GRANT EXECUTE ON FUNCTION public.crm_backfill_sent(public.crm_backfills) TO service_role;
GRANT EXECUTE ON FUNCTION public.crm_backfill_queue(text) TO service_role;
GRANT EXECUTE ON FUNCTION public.crm_backfill_stop(text, uuid, text, text) TO service_role;
GRANT EXECUTE ON FUNCTION public.crm_backfill_status(text, uuid) TO service_role;
GRANT EXECUTE ON FUNCTION public.crm_take_names_candidates(text, uuid) TO service_role;

-- Verify:
-- select public.crm_backfill_status('<org>', '<connection>');   -> a stopped job: sent = rows the push wrote, not queued
-- select * from public.crm_take_names_candidates('<org>', '<connection>');   -> the CRM's current names only
