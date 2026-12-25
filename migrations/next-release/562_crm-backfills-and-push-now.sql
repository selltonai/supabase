-- ============================================================
-- Migration: 562_crm-backfills-and-push-now
-- Date:      2026-12-17
-- Purpose:   PLAN_CRM_TWO_WAY_SIGNALS_AND_SYNC_2026_12_16.md section 19 (D88 to D97), lane A2 (what lane A left out). One
--            layer: no vendor name in this file; every branch asks crm_provider_is_crm.
--            1. crm_backfills: one job per switch and connection (D92), started by an admin as the backfill choice when
--               the switch is turned on or as the manual "push now" (D97), with its count, its progress, and a stop.
--            2. crm_backfill_candidates: what each job sends, from Sellton's own tables only (no CRM call):
--               push_tasks (switch 5): the open tasks of linked deals that were never pushed;
--               push_fill_blanks (switch 8): every linked company and person once;
--               push_pipeline (switch 10, D96): the deals of the push pipeline made since the connection and before the
--               pipeline was chosen, not linked.
--            3. crm_backfill_preview: the count, per object, and the remote's last known day budget (the app adds the
--               cost and the days at a third of it, from the connector's own units).
--            4. crm_backfill_start / crm_backfill_stop: an admin starts or stops a job (audit rows, direction admin).
--            5. crm_backfill_queue: the hourly sweep (and the start) hands the next rows of every running job to the
--               outbox, at most 500 waiting per connection, marked `backfill:<switch>` in the row's fields. The push
--               writes them only while less than a third of the day's budget is spent (D94, Modal push.py, the share of
--               D68); HubSpot has no day budget and runs under its burst answers. A job ends when nothing is left; a
--               switch turned off stops it; a pause waits; a disconnect ends it. What was written stays (D95).
--            6. crm_backfill_status: the newest job per switch with its progress, for the settings section.
--            7. crm_take_names_preview / crm_take_names (switch 13, "Take {count} names from {provider}"): the names the
--               open rename_not_applied issues list are taken now, through 556's follow_names writers; no CRM call.
--            8. crm_signal_note_status / crm_signal_note_now (switch 3, "Write this signal to {provider}"): one signal
--               of a linked CRM company as a note now, through 557's system note path and its switch gate; the daily 3
--               do not hold it (an admin chose it); refused with a reason otherwise.
-- Projects:  selltonai-database/supabase (owner); selltonai-modal (crm_connect push, store) and selltonai (the CRM
--            settings routes, the signal button) call the functions.
-- Contract:  Additive. No signature of an existing function changes; no stored row changes.
-- Depends:   482, 501, 502, 507, 556, 557, 560.
-- Rollback:  rollback/562_crm-backfills-and-push-now.rollback.sql
-- ============================================================

SET LOCAL lock_timeout = '10s';

-- 1. The jobs ----------------------------------------------------------------------------------------------------------
CREATE TABLE IF NOT EXISTS public.crm_backfills (
  id              uuid PRIMARY KEY DEFAULT gen_random_uuid(),
  organization_id text NOT NULL REFERENCES public.organization(id) ON DELETE CASCADE,
  connection_id   uuid NOT NULL REFERENCES public.crm_connections(id) ON DELETE CASCADE,
  switch          text NOT NULL CHECK (switch IN ('push_tasks', 'push_fill_blanks', 'push_pipeline', 'apply_names')),
  how             text NOT NULL CHECK (how IN ('backfill', 'manual')),
  status          text NOT NULL DEFAULT 'running' CHECK (status IN ('running', 'stopped', 'done', 'ended')),
  upto            timestamptz NOT NULL DEFAULT now(),
  total           integer NOT NULL DEFAULT 0 CHECK (total >= 0),
  queued          integer NOT NULL DEFAULT 0 CHECK (queued >= 0),
  cursor_key      text,
  stop_reason     text CHECK (stop_reason IS NULL OR length(stop_reason) <= 100),
  started_by      text,
  started_at      timestamptz NOT NULL DEFAULT now(),
  stopped_by      text,
  finished_at     timestamptz,
  updated_at      timestamptz NOT NULL DEFAULT now()
);

COMMENT ON TABLE public.crm_backfills IS
  '562 (section 19, D88 to D97): one backfill or manual push now per switch and connection. Rows go to crm_sync_outbox in id order (cursor_key) marked backfill:<switch>; the push spends at most a third of the day budget on them (D94). Stopped by an admin or by the switch; what was written stays.';

CREATE UNIQUE INDEX IF NOT EXISTS uq_crm_backfills_running
  ON public.crm_backfills (connection_id, switch) WHERE status = 'running';
CREATE INDEX IF NOT EXISTS idx_crm_backfills_connection ON public.crm_backfills (connection_id, switch, started_at DESC);
CREATE INDEX IF NOT EXISTS idx_crm_backfills_org ON public.crm_backfills (organization_id) WHERE status = 'running';

ALTER TABLE public.crm_backfills ENABLE ROW LEVEL SECURITY;
-- No policies on purpose, as the other CRM tables: the service role reads and writes, browser keys see nothing.

-- the outbox mark of a job's rows; the push takes it off before it writes (Modal push.py BACKFILL_MARK)
CREATE OR REPLACE FUNCTION public.crm_backfill_mark(p_switch text)
RETURNS text
LANGUAGE sql
IMMUTABLE
AS $$ SELECT 'backfill:' || p_switch $$;

-- 2. What a job sends ----------------------------------------------------------------------------------------------------
-- key: object:sellton_id, the order a job walks in (cursor_key). Only what still needs it: a task never pushed, a deal
-- not linked, a record whose link is live. plpgsql on purpose: the tables are read when it runs, not when it is made.
CREATE OR REPLACE FUNCTION public.crm_backfill_candidates(
  p_organization_id text,
  p_connection_id   uuid,
  p_switch          text,
  p_upto            timestamptz DEFAULT now()
)
RETURNS TABLE (key text, object text, sellton_id uuid, operation text)
LANGUAGE plpgsql
STABLE
SET search_path = public, pg_temp
AS $$
DECLARE
  v public.crm_connections := public.crm_connection_of(p_organization_id, p_connection_id);
  v_from timestamptz;
BEGIN
  IF p_switch = 'push_tasks' THEN
    -- switch 5: the open tasks of linked deals now (outbox.is_pushed_task: calls, manual outreach, add a person, a nurture
    -- draft that is not a look-at-this task), never pushed (a task with any link is left: it was pushed or deleted there)
    RETURN QUERY
      SELECT 'activity:' || t.id::text, 'activity'::text, t.id, 'create'::text
        FROM public.tasks t
       WHERE t.organization_id = p_organization_id
         AND t.deal_id IS NOT NULL
         AND t.created_at <= p_upto
         AND t.status::text NOT IN ('completed', 'cancelled', 'failed')
         AND (t.task_type::text IN ('call', 'manual_outreach', 'add_contact')
              OR (t.task_type::text = 'nurture_reminder'
                  AND COALESCE(t.metadata->>'no_draft', 'false') NOT IN ('true', 't', '1')
                  AND COALESCE(t.metadata->>'reason', '') NOT IN ('crm_sync_guard', 'cold_decide', 'reply_no_decide',
                                                                  'account_checkin')))
         AND EXISTS (SELECT 1 FROM public.crm_external_ids x
                      WHERE x.connection_id = p_connection_id AND x.organization_id = p_organization_id
                        AND x.object = 'deal' AND x.sellton_id = t.deal_id
                        AND x.tombstoned_at IS NULL AND x.remote_deleted_at IS NULL)
         AND NOT EXISTS (SELECT 1 FROM public.crm_external_ids x
                          WHERE x.connection_id = p_connection_id AND x.organization_id = p_organization_id
                            AND x.object = 'activity' AND x.sellton_id = t.id);
  ELSIF p_switch = 'push_fill_blanks' THEN
    -- switch 8: every linked company and person once (one read and at most one write a record)
    RETURN QUERY
      SELECT x.object || ':' || x.sellton_id::text, x.object, x.sellton_id, 'update'::text
        FROM public.crm_external_ids x
       WHERE x.connection_id = p_connection_id AND x.organization_id = p_organization_id
         AND x.object IN ('company', 'person')
         AND x.tombstoned_at IS NULL AND x.remote_deleted_at IS NULL
         AND x.created_at <= p_upto
         AND ((x.object = 'company' AND EXISTS (SELECT 1 FROM public.companies c
                                                 WHERE c.id = x.sellton_id AND c.organization_id = p_organization_id))
              OR (x.object = 'person' AND EXISTS (SELECT 1 FROM public.contacts ct
                                                   WHERE ct.id = x.sellton_id AND ct.organization_id = p_organization_id)));
  ELSIF p_switch = 'push_pipeline' THEN
    -- switch 10 (D96): the deals of the push pipeline made since the connection and before the pipeline was chosen (the
    -- sweep sends the later ones); with no `from` stamp the sweep sends them all already, so there is nothing to add
    v_from := public.crm_switch_time(v.settings, 'push_pipeline', 'from');
    IF NULLIF(v.settings->>'push_pipeline_id', '') IS NULL OR v_from IS NULL THEN
      RETURN;
    END IF;
    RETURN QUERY
      SELECT 'deal:' || d.id::text, 'deal'::text, d.id, 'create'::text
        FROM public.deals d
       WHERE d.organization_id = p_organization_id
         AND d.pipeline_id::text = v.settings->>'push_pipeline_id'
         AND d.source_kind IS DISTINCT FROM 'crm_sync'
         AND d.created_at > v.created_at
         AND d.created_at <= LEAST(v_from, p_upto)
         AND NOT EXISTS (SELECT 1 FROM public.crm_external_ids x
                          WHERE x.organization_id = p_organization_id AND x.object = 'deal' AND x.sellton_id = d.id
                            AND x.connection_id = p_connection_id);
  END IF;
END;
$$;

-- 3. The count before the choice (D92, D97) ------------------------------------------------------------------------------
-- count, per object, the remote's last known day budget (NULL: none known, or a remote without one), and whether a job of
-- this switch runs now. The app adds the cost (count x its connector's units) and the days at a third of the budget.
CREATE OR REPLACE FUNCTION public.crm_backfill_preview(
  p_organization_id text,
  p_connection_id   uuid,
  p_switch          text
) RETURNS jsonb
LANGUAGE plpgsql
STABLE
SECURITY DEFINER
SET search_path = public, pg_temp
AS $$
DECLARE
  v_objects jsonb;
  v_count integer;
  v_budget integer;
BEGIN
  IF p_switch NOT IN ('push_tasks', 'push_fill_blanks', 'push_pipeline') THEN
    RAISE EXCEPTION 'crm_backfill_preview: % has no backfill', p_switch USING ERRCODE = '22023', DETAIL = 'no_backfill';
  END IF;
  SELECT COALESCE(jsonb_object_agg(k.object, k.n), '{}'::jsonb), COALESCE(sum(k.n), 0)
    INTO v_objects, v_count
    FROM (SELECT c.object, count(*) AS n
            FROM public.crm_backfill_candidates(p_organization_id, p_connection_id, p_switch, now()) c
           GROUP BY c.object) k;
  SELECT b.remote_day_budget INTO v_budget
    FROM public.crm_api_budget b
   WHERE b.connection_id = p_connection_id AND b.organization_id = p_organization_id AND b.remote_day_budget IS NOT NULL
   ORDER BY b.day DESC LIMIT 1;
  RETURN jsonb_build_object('switch', p_switch, 'count', v_count, 'objects', v_objects, 'day_budget', v_budget,
                            'running', EXISTS (SELECT 1 FROM public.crm_backfills f
                                                WHERE f.connection_id = p_connection_id AND f.switch = p_switch
                                                  AND f.status = 'running'));
END;
$$;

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

-- 4. Start and stop -------------------------------------------------------------------------------------------------------
-- An admin starts the job of a switch: the switch must be on (D95 off stops only), push_pipeline needs a push pipeline, a
-- job that runs is answered as it is (one per switch). total = the count now. The first rows go to the outbox at once.
CREATE OR REPLACE FUNCTION public.crm_backfill_start(
  p_organization_id text,
  p_connection_id   uuid,
  p_switch          text,
  p_how             text,
  p_actor_user_id   text
) RETURNS jsonb
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = public, pg_temp
AS $$
DECLARE
  v public.crm_connections := public.crm_connection_of(p_organization_id, p_connection_id);
  v_row public.crm_backfills;
  v_total integer;
BEGIN
  IF p_switch NOT IN ('push_tasks', 'push_fill_blanks', 'push_pipeline') THEN
    RAISE EXCEPTION 'crm_backfill_start: % has no backfill', p_switch USING ERRCODE = '22023', DETAIL = 'no_backfill';
  END IF;
  IF p_how NOT IN ('backfill', 'manual') THEN
    RAISE EXCEPTION 'crm_backfill_start: how is backfill or manual' USING ERRCODE = '22023';
  END IF;
  IF v.provider = 'csv' OR NOT public.crm_provider_is_crm(v.provider) THEN
    RAISE EXCEPTION 'crm_backfill_start: not a CRM connection' USING ERRCODE = '22023', DETAIL = 'not_a_crm';
  END IF;
  IF v.status = 'disconnected' THEN
    RAISE EXCEPTION 'crm_backfill_start: the connection is disconnected' USING ERRCODE = '22023', DETAIL = 'disconnected';
  END IF;
  IF NOT public.crm_switch_on(v.settings, p_switch) THEN
    RAISE EXCEPTION 'crm_backfill_start: % is off', p_switch USING ERRCODE = '22023', DETAIL = 'switched_off';
  END IF;
  IF p_switch = 'push_pipeline' AND NULLIF(v.settings->>'push_pipeline_id', '') IS NULL THEN
    RAISE EXCEPTION 'crm_backfill_start: no push pipeline' USING ERRCODE = '22023', DETAIL = 'no_push_pipeline';
  END IF;
  PERFORM pg_advisory_xact_lock(hashtext('crm_backfill:' || p_connection_id::text));
  SELECT * INTO v_row FROM public.crm_backfills f
   WHERE f.connection_id = p_connection_id AND f.switch = p_switch AND f.status = 'running';
  IF v_row.id IS NOT NULL THEN
    RETURN to_jsonb(v_row);
  END IF;
  SELECT count(*) INTO v_total FROM public.crm_backfill_candidates(p_organization_id, p_connection_id, p_switch, now());
  INSERT INTO public.crm_backfills (organization_id, connection_id, switch, how, status, total, started_by, finished_at)
  VALUES (p_organization_id, p_connection_id, p_switch, p_how, CASE WHEN v_total = 0 THEN 'done' ELSE 'running' END,
          v_total, left(p_actor_user_id, 200), CASE WHEN v_total = 0 THEN now() END)
  RETURNING * INTO v_row;
  INSERT INTO public.crm_sync_audit (organization_id, connection_id, run_id, object, sellton_id, remote_id, field,
                                     before_value, after_value, direction, actor_user_id)
  VALUES (p_organization_id, p_connection_id, NULL, 'connection', p_connection_id, NULL, 'backfill:' || p_switch, NULL,
          p_how || ' started, ' || v_total, 'admin', left(p_actor_user_id, 200));
  IF v_total > 0 THEN
    PERFORM public.crm_backfill_queue(p_organization_id);
    SELECT * INTO v_row FROM public.crm_backfills WHERE id = v_row.id;
  END IF;
  RETURN to_jsonb(v_row);
END;
$$;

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

CREATE OR REPLACE FUNCTION public.crm_take_names_preview(
  p_organization_id text,
  p_connection_id   uuid
) RETURNS jsonb
LANGUAGE sql
STABLE
SECURITY DEFINER
SET search_path = public, pg_temp
AS $$
  SELECT jsonb_build_object('count', count(*), 'companies', count(*) FILTER (WHERE k.object = 'company'),
                            'people', count(*) FILTER (WHERE k.object = 'person'))
    FROM public.crm_take_names_candidates(p_organization_id, p_connection_id) k
$$;

-- An admin takes the listed names (at most 1000 a press): companies through crm_update_companies and people through
-- crm_update_contacts, both with follow_names (556: never blank, a company name another company holds is refused and its
-- issue stays open). A person's full name gives the first name (the first word) and the last name (the rest). The links
-- are stamped as pulled, so the sweep does not send the name back. The issues taken are resolved; one audit row and one
-- done job row (apply_names) say who and how many. Taken whatever the switch says: an admin asked for it (D97).
CREATE OR REPLACE FUNCTION public.crm_take_names(
  p_organization_id text,
  p_connection_id   uuid,
  p_actor_user_id   text
) RETURNS jsonb
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = public, pg_temp
AS $$
DECLARE
  v public.crm_connections := public.crm_connection_of(p_organization_id, p_connection_id);
  v_companies jsonb;
  v_people jsonb;
  v_answer jsonb;
  v_refused uuid[] := '{}'::uuid[];
  v_taken integer := 0;
  v_total integer;
BEGIN
  IF v.provider = 'csv' OR NOT public.crm_provider_is_crm(v.provider) THEN
    RAISE EXCEPTION 'crm_take_names: not a CRM connection' USING ERRCODE = '22023', DETAIL = 'not_a_crm';
  END IF;
  IF v.status = 'disconnected' THEN
    RAISE EXCEPTION 'crm_take_names: the connection is disconnected' USING ERRCODE = '22023', DETAIL = 'disconnected';
  END IF;
  PERFORM pg_advisory_xact_lock(hashtext('crm_take_names:' || v.id::text));
  CREATE TEMP TABLE IF NOT EXISTS pg_temp.crm_names_now (issue_id bigint, object text, sellton_id uuid, name text)
    ON COMMIT DROP;
  TRUNCATE pg_temp.crm_names_now;
  INSERT INTO pg_temp.crm_names_now
  SELECT * FROM public.crm_take_names_candidates(p_organization_id, v.id) LIMIT 1000;
  SELECT count(*) INTO v_total FROM pg_temp.crm_names_now;

  SELECT jsonb_agg(jsonb_build_object('id', n.sellton_id, 'name', n.name, 'follow_names', true))
    INTO v_companies FROM pg_temp.crm_names_now n WHERE n.object = 'company';
  IF v_companies IS NOT NULL THEN
    v_answer := public.crm_update_companies(p_organization_id, v_companies);
    SELECT COALESCE(array_agg(r::uuid), '{}'::uuid[]) INTO v_refused
      FROM jsonb_array_elements_text(COALESCE(v_answer->'refused_names', '[]'::jsonb)) r;
  END IF;
  SELECT jsonb_agg(jsonb_build_object('id', n.sellton_id, 'name', n.name, 'follow_names', true,
                                      'firstname', split_part(n.name, ' ', 1),
                                      'lastname', NULLIF(btrim(substring(n.name FROM position(' ' IN n.name) + 1)), '')))
    INTO v_people FROM pg_temp.crm_names_now n WHERE n.object = 'person';
  IF v_people IS NOT NULL THEN
    v_answer := public.crm_update_contacts(p_organization_id, v_people);
    SELECT v_refused || COALESCE(array_agg((r->>'id')::uuid), '{}'::uuid[]) INTO v_refused
      FROM jsonb_array_elements(COALESCE(v_answer->'refused', '[]'::jsonb)) r
     WHERE r ? 'id';
  END IF;

  UPDATE public.crm_sync_issues i SET resolved_at = now()
    FROM pg_temp.crm_names_now n
   WHERE i.connection_id = v.id AND i.organization_id = p_organization_id AND i.kind = 'rename_not_applied'
     AND i.resolved_at IS NULL AND i.object = n.object AND i.sellton_id = n.sellton_id
     AND NOT (n.sellton_id = ANY (v_refused));
  UPDATE public.crm_external_ids x SET last_pulled_at = now(), updated_at = now()
    FROM pg_temp.crm_names_now n
   WHERE x.connection_id = v.id AND x.organization_id = p_organization_id AND x.object = n.object
     AND x.sellton_id = n.sellton_id AND NOT (n.sellton_id = ANY (v_refused));
  SELECT count(*) INTO v_taken FROM pg_temp.crm_names_now n WHERE NOT (n.sellton_id = ANY (v_refused));

  INSERT INTO public.crm_backfills (organization_id, connection_id, switch, how, status, total, queued, started_by,
                                    finished_at)
  VALUES (p_organization_id, v.id, 'apply_names', 'manual', 'done', v_total, v_taken, left(p_actor_user_id, 200), now());
  INSERT INTO public.crm_sync_audit (organization_id, connection_id, run_id, object, sellton_id, remote_id, field,
                                     before_value, after_value, direction, actor_user_id)
  VALUES (p_organization_id, v.id, NULL, 'connection', v.id, NULL, 'backfill:apply_names', NULL,
          'names taken, ' || v_taken || ' of ' || v_total, 'admin', left(p_actor_user_id, 200));
  RETURN jsonb_build_object('taken', v_taken, 'kept', v_total - v_taken,
                            'left', (SELECT count(*) FROM public.crm_take_names_candidates(p_organization_id, v.id)));
END;
$$;

-- 8. One signal as a note now (switch 3) ----------------------------------------------------------------------------------
-- Which of these companies are linked on the connection, and which of these signals were written already (the button).
CREATE OR REPLACE FUNCTION public.crm_signal_note_status(
  p_organization_id text,
  p_connection_id   uuid,
  p_company_ids     uuid[],
  p_signal_ids      bigint[]
) RETURNS jsonb
LANGUAGE sql
STABLE
SECURITY DEFINER
SET search_path = public, pg_temp
AS $$
  SELECT jsonb_build_object(
    'linked', COALESCE((SELECT jsonb_agg(DISTINCT x.sellton_id) FROM public.crm_external_ids x
                         WHERE x.connection_id = p_connection_id AND x.organization_id = p_organization_id
                           AND x.object = 'company' AND x.sellton_id = ANY (COALESCE(p_company_ids, '{}'::uuid[]))
                           AND x.tombstoned_at IS NULL AND x.remote_deleted_at IS NULL), '[]'::jsonb),
    'written', COALESCE((SELECT jsonb_agg(DISTINCT n.source_key::bigint) FROM public.crm_system_notes n
                          WHERE n.connection_id = p_connection_id AND n.organization_id = p_organization_id
                            AND n.kind = 'signal' AND n.object = 'company'
                            AND n.source_key = ANY (SELECT s::text FROM unnest(COALESCE(p_signal_ids, '{}'::bigint[])) s)),
                        '[]'::jsonb))
$$;

-- An admin writes one signal of the workspace onto its linked CRM company now: one crm_system_notes row (kind signal, as
-- 557's queue) and one outbox row; the push writes it through the same switch gate and the same audit (D98). The daily 3
-- of 557 do not hold it. Refused with a reason: switched_off (push_signals off), not_this_workspace, no_company,
-- not_linked (D24: a signal never creates a CRM record), already_written (D20, D28).
CREATE OR REPLACE FUNCTION public.crm_signal_note_now(
  p_organization_id text,
  p_connection_id   uuid,
  p_brain_signal_id bigint,
  p_actor_user_id   text
) RETURNS jsonb
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = public, pg_temp
AS $$
DECLARE
  v public.crm_connections := public.crm_connection_of(p_organization_id, p_connection_id);
  v_company uuid;
  v_found boolean;
  v_note uuid;
BEGIN
  IF v.provider = 'csv' OR NOT public.crm_provider_is_crm(v.provider) THEN
    RAISE EXCEPTION 'crm_signal_note_now: not a CRM connection' USING ERRCODE = '22023', DETAIL = 'not_a_crm';
  END IF;
  IF v.status = 'disconnected' THEN
    RAISE EXCEPTION 'crm_signal_note_now: the connection is disconnected' USING ERRCODE = '22023', DETAIL = 'disconnected';
  END IF;
  IF NOT public.crm_switch_on(v.settings, 'push_signals') OR public.crm_switch_from(v.settings, 'push_signals') IS NULL THEN
    RAISE EXCEPTION 'crm_signal_note_now: push_signals is off' USING ERRCODE = '22023', DETAIL = 'switched_off';
  END IF;
  SELECT true, w.company_id INTO v_found, v_company
    FROM public.company_signal_workspace w
   WHERE w.organization_id = p_organization_id AND w.brain_signal_id = p_brain_signal_id;
  IF NOT COALESCE(v_found, false) THEN
    RAISE EXCEPTION 'crm_signal_note_now: not a signal of this workspace' USING ERRCODE = 'P0002',
      DETAIL = 'not_this_workspace';
  END IF;
  IF v_company IS NULL THEN
    RAISE EXCEPTION 'crm_signal_note_now: the signal has no company' USING ERRCODE = '22023', DETAIL = 'no_company';
  END IF;
  IF NOT EXISTS (SELECT 1 FROM public.crm_external_ids x
                  WHERE x.connection_id = v.id AND x.organization_id = p_organization_id AND x.object = 'company'
                    AND x.sellton_id = v_company AND x.tombstoned_at IS NULL AND x.remote_deleted_at IS NULL) THEN
    RAISE EXCEPTION 'crm_signal_note_now: the company is not linked' USING ERRCODE = '22023', DETAIL = 'not_linked';
  END IF;
  INSERT INTO public.crm_system_notes (organization_id, connection_id, kind, object, record_id, source_key)
  VALUES (p_organization_id, v.id, 'signal', 'company', v_company, p_brain_signal_id::text)
  ON CONFLICT (connection_id, kind, source_key, object) DO NOTHING
  RETURNING id INTO v_note;
  IF v_note IS NULL THEN
    RAISE EXCEPTION 'crm_signal_note_now: written already' USING ERRCODE = '22023', DETAIL = 'already_written';
  END IF;
  PERFORM public.crm_outbox_add(p_organization_id, v.id,
                                jsonb_build_array(jsonb_build_object('object', 'note', 'sellton_id', v_note,
                                                                     'operation', 'create')));
  INSERT INTO public.crm_sync_audit (organization_id, connection_id, run_id, object, sellton_id, remote_id, field,
                                     before_value, after_value, direction, actor_user_id)
  VALUES (p_organization_id, v.id, NULL, 'connection', v.id, NULL, 'signal_note_now', NULL,
          p_brain_signal_id::text, 'admin', left(p_actor_user_id, 200));
  RETURN jsonb_build_object('queued', true, 'note_id', v_note, 'company_id', v_company);
END;
$$;

-- 9. Who may call --------------------------------------------------------------------------------------------------------
REVOKE ALL ON FUNCTION public.crm_backfill_mark(text) FROM PUBLIC, anon, authenticated;
REVOKE ALL ON FUNCTION public.crm_backfill_candidates(text, uuid, text, timestamptz) FROM PUBLIC, anon, authenticated;
REVOKE ALL ON FUNCTION public.crm_backfill_preview(text, uuid, text) FROM PUBLIC, anon, authenticated;
REVOKE ALL ON FUNCTION public.crm_backfill_queue(text) FROM PUBLIC, anon, authenticated;
REVOKE ALL ON FUNCTION public.crm_backfill_start(text, uuid, text, text, text) FROM PUBLIC, anon, authenticated;
REVOKE ALL ON FUNCTION public.crm_backfill_stop(text, uuid, text, text) FROM PUBLIC, anon, authenticated;
REVOKE ALL ON FUNCTION public.crm_backfill_status(text, uuid) FROM PUBLIC, anon, authenticated;
REVOKE ALL ON FUNCTION public.crm_take_names_candidates(text, uuid) FROM PUBLIC, anon, authenticated;
REVOKE ALL ON FUNCTION public.crm_take_names_preview(text, uuid) FROM PUBLIC, anon, authenticated;
REVOKE ALL ON FUNCTION public.crm_take_names(text, uuid, text) FROM PUBLIC, anon, authenticated;
REVOKE ALL ON FUNCTION public.crm_signal_note_status(text, uuid, uuid[], bigint[]) FROM PUBLIC, anon, authenticated;
REVOKE ALL ON FUNCTION public.crm_signal_note_now(text, uuid, bigint, text) FROM PUBLIC, anon, authenticated;
GRANT EXECUTE ON FUNCTION public.crm_backfill_mark(text) TO service_role;
GRANT EXECUTE ON FUNCTION public.crm_backfill_candidates(text, uuid, text, timestamptz) TO service_role;
GRANT EXECUTE ON FUNCTION public.crm_backfill_preview(text, uuid, text) TO service_role;
GRANT EXECUTE ON FUNCTION public.crm_backfill_queue(text) TO service_role;
GRANT EXECUTE ON FUNCTION public.crm_backfill_start(text, uuid, text, text, text) TO service_role;
GRANT EXECUTE ON FUNCTION public.crm_backfill_stop(text, uuid, text, text) TO service_role;
GRANT EXECUTE ON FUNCTION public.crm_backfill_status(text, uuid) TO service_role;
GRANT EXECUTE ON FUNCTION public.crm_take_names_candidates(text, uuid) TO service_role;
GRANT EXECUTE ON FUNCTION public.crm_take_names_preview(text, uuid) TO service_role;
GRANT EXECUTE ON FUNCTION public.crm_take_names(text, uuid, text) TO service_role;
GRANT EXECUTE ON FUNCTION public.crm_signal_note_status(text, uuid, uuid[], bigint[]) TO service_role;
GRANT EXECUTE ON FUNCTION public.crm_signal_note_now(text, uuid, bigint, text) TO service_role;

-- Verify:
-- select public.crm_backfill_preview('<org>', '<connection>', 'push_tasks');
-- select public.crm_backfill_status('<org>', '<connection>');      -> [] until an admin starts one
-- select public.crm_backfill_queue('<org>');                      -> 0 while no job runs
