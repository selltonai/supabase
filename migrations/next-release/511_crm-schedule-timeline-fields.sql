-- ============================================================
-- Migration: 511_crm-schedule-timeline-fields
-- Date:      2026-12-03
-- Purpose:   Lane B of PLAN_CRM_CLOSE_GAPS_2026_12_03 (B1, B2, B3; G3, G4 and F5 of PLAN_CRM_FOLD_IN_2026_12_02; D19, D22 to
--            D24, D36 of the sync plan). Vendor neutral: no connector's name in a function.
--              1. crm_sync_schedule and crm_schedule_due (called every minute by the pg_cron job of 514): the hourly poll of every connection, spread
--                 over the hour, and the weekly reconcile at a quiet hour, as sync_run jobs; back-off and last_error after a
--                 poll that failed.
--              2. crm_reconcile_seen with crm_reconcile_page and crm_reconcile_end: an id list of the remote is kept apart from
--                 the staging, where a row says "this record was read". 502's crm_reconcile_finish stays as it is.
--              3. Pulled notes and activities: crm_timeline_items and crm_timeline_names keep which records each one names (ids only).
--                 The moment one of those may not be seen any more (a link marked private, deleted or tombstoned; another choice of
--                 what is pulled; the end of the connection), what was shown of it is taken off in the same step, by triggers, so
--                 every way that leads there has it; seen again, it is asked for again (crm_timeline_asked). crm_sync_timeline writes
--                 the timeline rows and the tasks of the type crm_task (one deterministic id each, so a repeat writes the same
--                 rows), and only while every named record may be seen; crm_task_sweep queues what was done in Sellton.
--              4. crm_external_ids.remote_fields (the remote's fields Sellton has no place for, at most 8 KB a record) and
--                 private_remote_at (a linked record that is private there now), with crm_note_records and crm_leave_out_links;
--                 gone with the record, and within 30 days of the connection's end (purge_crm_remote_fields, pg_cron, every ten minutes).
--              5. pull_activity_tasks joins the admin's settings (crm_connection_admin_keys, 508); absent is off.
-- Projects:  selltonai-database/supabase (owner); selltonai-modal sellton_api/services/crm_connect (runner.py, reconcile.py,
--            timeline.py, resolver.py, push.py, store.py) calls the functions with the service role. The app shows the timeline
--            rows as they are; the task type crm_task needs its own card there (read and complete only, D19): no task of it is
--            made until an admin turns pull_activity_tasks on. Applied before that code, 511 starts nothing.
-- Contract:  Five tables, three columns, one enum value, eighteen functions and five trigger functions; triggers on crm_sync_records (one),
--            crm_external_ids (three) and crm_connections (two). Replaced: 508 crm_connection_admin_keys (one key more). docs/CONTRACT_CRM.md 9.18.
-- Depends:   480, 481, 482, 501, 502, 503, 505, 508. It comes after 506 to 510; the one column of theirs it reads
--            (crm_external_ids.remote_read_at, 506) is added here too when it is not there.
-- Rollback:  rollback/511_crm-schedule-timeline-fields.rollback.sql
-- ============================================================

SET LOCAL lock_timeout = '10s';

-- 1. The schedule ---------------------------------------------------------------------------------------------------------

CREATE TABLE IF NOT EXISTS public.crm_sync_schedule (
  connection_id     uuid PRIMARY KEY REFERENCES public.crm_connections(id) ON DELETE CASCADE,
  organization_id   text NOT NULL REFERENCES public.organization(id) ON DELETE CASCADE,
  next_poll_at      timestamptz NOT NULL,
  next_reconcile_at timestamptz NOT NULL,
  poll_job_id       uuid,
  reconcile_job_id  uuid,
  poll_failures     integer NOT NULL DEFAULT 0 CHECK (poll_failures >= 0),
  updated_at        timestamptz NOT NULL DEFAULT now()
);
COMMENT ON TABLE public.crm_sync_schedule IS
  '511: when each connection is polled (hourly, at its own minute) and reconciled (weekly). Made once its first import is done; written by crm_schedule_due only.';
COMMENT ON COLUMN public.crm_sync_schedule.poll_job_id IS
  'The job that was queued last and whose end crm_schedule_due has not looked at yet.';
CREATE INDEX IF NOT EXISTS idx_crm_sync_schedule_poll ON public.crm_sync_schedule (next_poll_at);
CREATE INDEX IF NOT EXISTS idx_crm_sync_schedule_reconcile ON public.crm_sync_schedule (next_reconcile_at);
CREATE INDEX IF NOT EXISTS idx_crm_sync_schedule_open ON public.crm_sync_schedule (connection_id)
  WHERE poll_job_id IS NOT NULL OR reconcile_job_id IS NOT NULL;
ALTER TABLE public.crm_sync_schedule ENABLE ROW LEVEL SECURITY;
REVOKE ALL ON TABLE public.crm_sync_schedule FROM PUBLIC, anon, authenticated;
GRANT ALL ON TABLE public.crm_sync_schedule TO service_role;

-- "its first import is done", without reading a year of polls
CREATE INDEX IF NOT EXISTS idx_crm_sync_runs_first_import_done
  ON public.crm_sync_runs (connection_id) WHERE mode = 'first_import' AND status = 'done';

-- The next time after p_after at the connection's own second of the hour.
CREATE OR REPLACE FUNCTION public.crm_poll_slot(p_connection_id uuid, p_after timestamptz)
RETURNS timestamptz
LANGUAGE sql
STABLE
SET search_path = public, pg_temp
AS $$
  SELECT to_timestamp(o.at + 3600 * (floor((extract(epoch FROM p_after) - o.at) / 3600) + 1))
    FROM (SELECT (('x' || substr(md5(p_connection_id::text), 1, 7))::bit(28)::integer % 3600)::numeric AS at) o
$$;

-- The next Sunday after p_after, between 01:00 and 04:00 UTC, at the connection's own second.
CREATE OR REPLACE FUNCTION public.crm_reconcile_slot(p_connection_id uuid, p_after timestamptz)
RETURNS timestamptz
LANGUAGE sql
STABLE
SET search_path = public, pg_temp
AS $$
  SELECT to_timestamp(o.at + 604800 * (floor((extract(epoch FROM p_after) - o.at) / 604800) + 1))
    -- 1970-01-04 was a Sunday
    FROM (SELECT (3 * 86400 + 3600 + ('x' || substr(md5(p_connection_id::text), 8, 7))::bit(28)::integer % 10800)::numeric AS at) o
$$;

-- Queues what is due. Spans workspaces (the scheduler, like crm_claim_jobs); service role and pg_cron only.
--
-- Due is a connection that is active, not paused, imported once, and at its time. Left for the next minute, its time kept:
-- one whose day's budget is used up (a job of it waits for the budget until the remote's next day: it is asked again then, or
-- when the budget is raised), one whose webhooks are being taken away (the disconnect is under way), and one whose own job of
-- this kind is at work, or was and waits: that one has read a part of it already, so it does not stand for this poll. A job that
-- was never begun stands for it. The poll and the reconcile have a key each, so neither hides the other. What was missed (the
-- cron stood still, a pause, a budget day) is made up by one poll, then the connection's own minute counts again.
--
-- The end of a job is looked at here: after a poll that failed the next ones come later (1, 2, 4, 8, 16 hours, then 24) and the
-- connection shows why (last_error `poll_failed: ...`); the first that ends well takes both back. A reconcile that failed is
-- tried the next night.
CREATE OR REPLACE FUNCTION public.crm_schedule_due(
  p_now         timestamptz DEFAULT now(),
  p_limit       integer DEFAULT 200,
  p_max_per_org integer DEFAULT 2
) RETURNS jsonb
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = public, pg_temp
AS $$
DECLARE
  v_limit integer := LEAST(GREATEST(COALESCE(p_limit, 200), 1), 1000);
  v_max   integer := GREATEST(COALESCE(p_max_per_org, 2), 1);
  r record;
  v_job public.crm_jobs;
  v_kind text;
  v_key text;
  v_failed boolean;
  v_made integer := 0; v_polls integer := 0; v_reconciles integer := 0; v_ended integer := 0; v_faults integer := 0;
BEGIN
  IF p_now IS NULL THEN
    RAISE EXCEPTION 'crm_schedule_due: a time is required' USING ERRCODE = '22023';
  END IF;
  IF NOT pg_try_advisory_xact_lock(hashtext('public.crm_schedule_due')) THEN
    RETURN jsonb_build_object('busy', true);
  END IF;

  -- what ended since
  FOR r IN
    SELECT s.connection_id, k.kind, j.status, j.error_code, j.error_text
      FROM public.crm_sync_schedule s
     CROSS JOIN LATERAL (VALUES ('poll', s.poll_job_id), ('reconcile', s.reconcile_job_id)) AS k(kind, id)
      LEFT JOIN public.crm_jobs j ON j.id = k.id
     WHERE (s.poll_job_id IS NOT NULL OR s.reconcile_job_id IS NOT NULL) AND k.id IS NOT NULL
       AND (j.id IS NULL OR j.status IN ('done', 'failed'))
     ORDER BY j.finished_at NULLS FIRST, s.connection_id
     LIMIT v_limit
  LOOP
    BEGIN
      v_ended := v_ended + 1;
      v_failed := COALESCE(r.status = 'failed' AND r.error_code IS DISTINCT FROM 'disconnected', false);
      IF r.kind = 'poll' THEN
        UPDATE public.crm_sync_schedule s
           SET poll_job_id = NULL, updated_at = now(),
               poll_failures = CASE WHEN r.status = 'done' THEN 0 WHEN v_failed THEN LEAST(s.poll_failures + 1, 100)
                                    ELSE s.poll_failures END,
               next_poll_at = CASE WHEN v_failed THEN GREATEST(s.next_poll_at, public.crm_poll_slot(s.connection_id,
                                     p_now + make_interval(hours => LEAST(power(2, LEAST(s.poll_failures, 5))::integer, 24) - 1)))
                                   ELSE s.next_poll_at END
         WHERE s.connection_id = r.connection_id;
      ELSE
        UPDATE public.crm_sync_schedule s
           SET reconcile_job_id = NULL, updated_at = now(),
               next_reconcile_at = CASE WHEN v_failed THEN LEAST(s.next_reconcile_at, p_now + interval '20 hours')
                                        ELSE s.next_reconcile_at END
         WHERE s.connection_id = r.connection_id;
      END IF;
      IF v_failed THEN
        -- another reason that is shown (the sign-in, who may see a record) is the cause and stays
        UPDATE public.crm_connections c
           SET last_error = left(r.kind || '_failed: ' || COALESCE(r.error_code, 'unknown') || COALESCE(': ' || r.error_text, ''), 300)
         WHERE c.id = r.connection_id AND c.status = 'active'
           AND (c.last_error IS NULL OR c.last_error LIKE 'poll\_failed: %' OR c.last_error LIKE 'reconcile\_failed: %');
      ELSIF r.status = 'done' THEN
        UPDATE public.crm_connections c SET last_error = NULL
         WHERE c.id = r.connection_id AND c.last_error LIKE r.kind || '\_failed: %';
      END IF;
    EXCEPTION WHEN OTHERS THEN
      v_faults := v_faults + 1;
      RAISE WARNING 'crm_schedule_due: the end of a job of % not taken: % %', r.connection_id, SQLSTATE, SQLERRM;
    END;
  END LOOP;

  -- imported since: from the next hour on
  INSERT INTO public.crm_sync_schedule (connection_id, organization_id, next_poll_at, next_reconcile_at)
  SELECT c.id, c.organization_id, public.crm_poll_slot(c.id, p_now), public.crm_reconcile_slot(c.id, p_now + interval '1 day')
    FROM public.crm_connections c
   WHERE c.status = 'active' AND NOT c.paused AND public.crm_provider_is_crm(c.provider)
     AND NOT EXISTS (SELECT 1 FROM public.crm_sync_schedule s WHERE s.connection_id = c.id)
     AND EXISTS (SELECT 1 FROM public.crm_sync_runs w
                  WHERE w.connection_id = c.id AND w.mode = 'first_import' AND w.status = 'done')
   LIMIT v_limit
  ON CONFLICT (connection_id) DO NOTHING;
  GET DIAGNOSTICS v_made = ROW_COUNT;

  FOREACH v_kind IN ARRAY ARRAY['poll', 'reconcile'] LOOP
    -- a reconcile that is late (a night missed, one that failed) still waits for the night
    CONTINUE WHEN v_kind = 'reconcile' AND extract(hour FROM p_now AT TIME ZONE 'UTC') NOT BETWEEN 1 AND 4;
    FOR r IN
      WITH due AS (
        SELECT s.connection_id, s.organization_id, s.next_poll_at AS due_at
          FROM public.crm_sync_schedule s WHERE v_kind = 'poll' AND s.next_poll_at <= p_now
        UNION ALL
        SELECT s.connection_id, s.organization_id, s.next_reconcile_at
          FROM public.crm_sync_schedule s WHERE v_kind = 'reconcile' AND s.next_reconcile_at <= p_now
      ), ready AS (
        SELECT d.*, row_number() OVER (PARTITION BY d.organization_id ORDER BY d.due_at, d.connection_id) AS place
          FROM due d
          JOIN public.crm_connections c ON c.id = d.connection_id AND c.organization_id = d.organization_id
         WHERE c.status = 'active' AND NOT c.paused AND public.crm_provider_is_crm(c.provider)
           AND NOT EXISTS (
             SELECT 1 FROM public.crm_jobs j
              WHERE j.dedupe_key = 'sync_run:' || d.connection_id::text || CASE v_kind WHEN 'poll' THEN '' ELSE ':reconcile' END
                AND j.status IN ('waiting', 'running')
                AND (j.status = 'running' OR j.started_at IS NOT NULL
                     OR COALESCE(j.payload->>'mode', 'first_import') NOT IN ('first_import', v_kind)))
           AND NOT EXISTS (
             SELECT 1 FROM public.crm_jobs j
              WHERE j.organization_id = d.organization_id AND j.kind IN ('sync_run', 'sync_push', 'sync_metadata', 'webhook_process')
                AND j.status IN ('waiting', 'running') AND j.payload->>'connection_id' = d.connection_id::text
                AND ((j.status = 'waiting' AND j.run_after > p_now AND j.result->>'waiting_for' = 'budget')
                     OR j.payload->>'action' = 'unregister'))
      )
      SELECT y.connection_id, y.organization_id FROM ready y
       WHERE y.place <= v_max
       ORDER BY y.due_at, y.connection_id
       LIMIT v_limit
    LOOP
      BEGIN
        v_key := 'sync_run:' || r.connection_id::text || CASE v_kind WHEN 'poll' THEN '' ELSE ':reconcile' END;
        SELECT * INTO v_job FROM public.crm_enqueue_job(
          r.organization_id, 'sync_run',
          jsonb_build_object('workspace_id', r.organization_id, 'connection_id', r.connection_id, 'mode', v_kind, 'scheduled', true),
          v_key, p_now);
        IF v_kind = 'poll' THEN
          UPDATE public.crm_sync_schedule s
             -- half an hour on at least: what a late cron made up is not polled again a minute later
             SET next_poll_at = public.crm_poll_slot(s.connection_id, p_now + interval '30 minutes'),
                 poll_job_id = CASE WHEN v_job.payload->>'mode' = 'poll' THEN v_job.id ELSE s.poll_job_id END, updated_at = now()
           WHERE s.connection_id = r.connection_id;
          v_polls := v_polls + 1;
        ELSE
          UPDATE public.crm_sync_schedule s
             SET next_reconcile_at = public.crm_reconcile_slot(s.connection_id, p_now + interval '3 days'),
                 reconcile_job_id = v_job.id, updated_at = now()
           WHERE s.connection_id = r.connection_id;
          v_reconciles := v_reconciles + 1;
        END IF;
      EXCEPTION WHEN OTHERS THEN
        v_faults := v_faults + 1;
        RAISE WARNING 'crm_schedule_due: % of % not queued: % %', v_kind, r.connection_id, SQLSTATE, SQLERRM;
      END;
    END LOOP;
  END LOOP;
  RETURN jsonb_build_object('made', v_made, 'ended', v_ended, 'polls', v_polls, 'reconciles', v_reconciles, 'faults', v_faults);
END;
$$;

-- 2. The id list of a reconcile -------------------------------------------------------------------------------------------

ALTER TABLE public.crm_external_ids ADD COLUMN IF NOT EXISTS remote_read_at timestamptz;   -- 506's

CREATE TABLE IF NOT EXISTS public.crm_reconcile_seen (
  run_id    uuid NOT NULL REFERENCES public.crm_sync_runs(id) ON DELETE CASCADE,
  object    text NOT NULL,
  remote_id text NOT NULL CHECK (length(remote_id) BETWEEN 1 AND 300),
  PRIMARY KEY (run_id, object, remote_id)
);
COMMENT ON TABLE public.crm_reconcile_seen IS
  '511: the ids a reconcile run has read of the remote, until a day after that run ended (or a worker that died could compare with half a list).';
ALTER TABLE public.crm_reconcile_seen ENABLE ROW LEVEL SECURITY;
REVOKE ALL ON TABLE public.crm_reconcile_seen FROM PUBLIC, anon, authenticated;
GRANT ALL ON TABLE public.crm_reconcile_seen TO service_role;

CREATE OR REPLACE FUNCTION public.crm_reconcile_page(
  p_organization_id text,
  p_connection_id   uuid,
  p_run_id          uuid,
  p_object          text,
  p_remote_ids      text[]
) RETURNS integer
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = public, pg_temp
AS $$
DECLARE
  v_count integer;
BEGIN
  PERFORM public.crm_connection_of(p_organization_id, p_connection_id);
  IF cardinality(p_remote_ids) > 5000 THEN
    RAISE EXCEPTION 'crm_reconcile_page: at most 5000 ids' USING ERRCODE = '22023';
  END IF;
  IF NOT EXISTS (SELECT 1 FROM public.crm_sync_runs s
                  WHERE s.id = p_run_id AND s.connection_id = p_connection_id AND s.organization_id = p_organization_id
                    AND s.mode = 'reconcile') THEN
    RAISE EXCEPTION 'crm_reconcile_page: not a reconcile run of this connection'
      USING ERRCODE = 'P0002', DETAIL = 'run_not_found';
  END IF;
  INSERT INTO public.crm_reconcile_seen (run_id, object, remote_id)
  SELECT DISTINCT p_run_id, p_object, i FROM unnest(p_remote_ids) i WHERE i <> ''
  ON CONFLICT DO NOTHING;
  GET DIAGNOSTICS v_count = ROW_COUNT;
  RETURN v_count;
END;
$$;

-- The end of an id list: which linked records it does not hold. A link made or read since the run began counts as seen; one that is
-- private there now is left out (the sign-in may not be shown it: its absence says nothing). Nothing is marked when more than
-- p_max_ratio of them (at least p_floor; of notes and activities no floor) are missing, or when the list is empty: one open line says so, with the newest numbers. Of a
-- note or an activity nothing is marked here either: remote_ids names the ones two runs in a row missed, and the engine takes their
-- rows away. At most p_batch are marked by one call; `more` says to call again. The list stays until its run has ended
-- (purge_crm_remote_fields): a worker that dies after this call asks again with the last page only.
CREATE OR REPLACE FUNCTION public.crm_reconcile_end(
  p_organization_id text,
  p_connection_id   uuid,
  p_run_id          uuid,
  p_object          text,
  p_max_ratio       numeric DEFAULT 0.02,
  p_floor           integer DEFAULT 1,
  p_batch           integer DEFAULT 2000
) RETURNS jsonb
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = public, pg_temp
SET statement_timeout = '60s'
AS $$
DECLARE
  v_run public.crm_sync_runs;
  v_linked integer;
  v_seen integer;
  v_links bigint[];
  v_ids text[];
  v_missing integer;
  v_marked integer := 0;
  v_twice text[];
  v_timeline boolean := p_object IN ('note', 'activity');
BEGIN
  PERFORM public.crm_connection_of(p_organization_id, p_connection_id);
  SELECT * INTO v_run FROM public.crm_sync_runs s
   WHERE s.id = p_run_id AND s.connection_id = p_connection_id AND s.organization_id = p_organization_id AND s.mode = 'reconcile';
  IF v_run.id IS NULL THEN
    RAISE EXCEPTION 'crm_reconcile_end: not a reconcile run of this connection'
      USING ERRCODE = 'P0002', DETAIL = 'run_not_found';
  END IF;
  SELECT count(*) INTO v_seen FROM public.crm_reconcile_seen n WHERE n.run_id = p_run_id AND n.object = p_object;
  SELECT count(*), array_agg(q.id) FILTER (WHERE q.missing), array_agg(q.remote_id) FILTER (WHERE q.missing)
    INTO v_linked, v_links, v_ids
    FROM (
      SELECT x.id, x.remote_id, n.remote_id IS NULL AND COALESCE(x.remote_read_at < v_run.started_at, true) AS missing
        FROM public.crm_external_ids x
        LEFT JOIN public.crm_reconcile_seen n ON n.run_id = p_run_id AND n.object = p_object AND n.remote_id = x.remote_id
       WHERE x.connection_id = p_connection_id AND x.organization_id = p_organization_id AND x.object = p_object
         AND x.remote_deleted_at IS NULL AND x.tombstoned_at IS NULL AND x.private_remote_at IS NULL
         AND x.created_at < v_run.started_at) q;
  v_missing := COALESCE(cardinality(v_links), 0);
  IF v_timeline THEN   -- what this list holds was not missed, and is asked for again where that was given up
    UPDATE public.crm_timeline_items i SET missed_run_id = NULL, tries = CASE WHEN i.ask THEN 0 ELSE i.tries END, asked_at = NULL
     WHERE i.connection_id = p_connection_id AND i.object = p_object AND (i.missed_run_id IS NOT NULL OR (i.ask AND i.tries > 0))
       AND EXISTS (SELECT 1 FROM public.crm_reconcile_seen n WHERE n.run_id = p_run_id AND n.object = p_object AND n.remote_id = i.remote_id);
  END IF;
  IF v_missing = 0 THEN
    RETURN jsonb_build_object('linked', v_linked, 'missing', 0, 'marked', 0, 'stopped', false, 'remote_ids', '[]'::jsonb);
  END IF;
  IF v_seen = 0 OR v_missing > GREATEST(v_linked * COALESCE(p_max_ratio, 0.02), CASE WHEN v_timeline THEN 0 ELSE COALESCE(p_floor, 1) END) THEN
    UPDATE public.crm_sync_issues i SET run_id = p_run_id, reason = format('missing=%s linked=%s', v_missing, v_linked)
     WHERE i.connection_id = p_connection_id AND i.object = p_object AND i.kind = 'reconcile_stopped' AND i.resolved_at IS NULL;
    IF NOT FOUND THEN
      INSERT INTO public.crm_sync_issues (organization_id, connection_id, run_id, object, kind, reason)
      VALUES (p_organization_id, p_connection_id, p_run_id, p_object, 'reconcile_stopped', format('missing=%s linked=%s', v_missing, v_linked));
    END IF;
    RETURN jsonb_build_object('linked', v_linked, 'missing', v_missing, 'marked', 0, 'stopped', true, 'remote_ids', '[]'::jsonb);
  END IF;
  UPDATE public.crm_sync_issues i SET resolved_at = now()
   WHERE i.connection_id = p_connection_id AND i.object = p_object AND i.kind = 'reconcile_stopped' AND i.resolved_at IS NULL;
  IF v_timeline THEN
    -- gone is what two weekly lists in a row did not hold
    SELECT COALESCE(array_agg(i.remote_id), '{}') INTO v_twice FROM public.crm_timeline_items i
     WHERE i.connection_id = p_connection_id AND i.object = p_object AND i.remote_id = ANY (v_ids)
       AND i.missed_run_id IS NOT NULL AND i.missed_run_id <> p_run_id;
    INSERT INTO public.crm_timeline_items AS i (connection_id, object, remote_id, organization_id, missed_run_id)
    SELECT p_connection_id, p_object, m, p_organization_id, p_run_id FROM unnest(v_ids) m WHERE m <> ALL (v_twice)
    ON CONFLICT (connection_id, object, remote_id) DO UPDATE SET missed_run_id = EXCLUDED.missed_run_id;
    RETURN jsonb_build_object('linked', v_linked, 'missing', v_missing, 'marked', 0, 'stopped', false, 'remote_ids', to_jsonb(v_twice));
  END IF;
  WITH u AS (
    UPDATE public.crm_external_ids x SET remote_deleted_at = now(), updated_at = now()
     WHERE x.id = ANY (v_links[1:LEAST(GREATEST(COALESCE(p_batch, 2000), 1), 10000)])
    RETURNING x.remote_id, x.sellton_id
  )
  INSERT INTO public.crm_sync_issues (organization_id, connection_id, run_id, object, remote_id, kind, sellton_id)
  SELECT p_organization_id, p_connection_id, p_run_id, p_object, u.remote_id, 'remote_deleted', u.sellton_id FROM u;
  GET DIAGNOSTICS v_marked = ROW_COUNT;
  RETURN jsonb_build_object('linked', v_linked, 'missing', v_missing, 'marked', v_marked, 'stopped', false, 'remote_ids', '[]'::jsonb,
                            'more', v_marked < v_missing);
END;
$$;

-- 3. Notes and activities of the remote -----------------------------------------------------------------------------------

ALTER TYPE public.task_type ADD VALUE IF NOT EXISTS 'crm_task';

-- The id of one row a pulled note or activity has in Sellton: the same at every pull, so a repeat writes the same row.
CREATE OR REPLACE FUNCTION public.crm_timeline_id(p_connection_id uuid, p_object text, p_remote_id text, p_place text)
RETURNS uuid
LANGUAGE sql
IMMUTABLE
SET search_path = public, pg_temp
AS $$
  SELECT md5(p_connection_id::text || E'\n' || p_object || E'\n' || p_place || E'\n' || p_remote_id)::uuid
$$;

-- What was read of the notes and activities of a connection: which records each names, whether it is shown, whether it is to be
-- read again by its id. No word of any.
CREATE TABLE IF NOT EXISTS public.crm_timeline_items (
  connection_id   uuid NOT NULL REFERENCES public.crm_connections(id) ON DELETE CASCADE,
  object          text NOT NULL CHECK (object IN ('note', 'activity')),
  remote_id       text NOT NULL CHECK (length(remote_id) BETWEEN 1 AND 300),
  organization_id text NOT NULL REFERENCES public.organization(id) ON DELETE CASCADE,
  shown           boolean NOT NULL DEFAULT false,
  ask             boolean NOT NULL DEFAULT false,
  tries           integer NOT NULL DEFAULT 0,
  missed_run_id   uuid,
  kept            boolean NOT NULL DEFAULT false,
  synced          jsonb,
  words_off       boolean NOT NULL DEFAULT false,
  asked_at        timestamptz,
  updated_at      timestamptz NOT NULL DEFAULT now(),
  PRIMARY KEY (connection_id, object, remote_id)
);
COMMENT ON COLUMN public.crm_timeline_items.kept IS
  'Taken off because of a choice or the end of the connection; its task, which a person finished or edited, stayed as it was.';
COMMENT ON COLUMN public.crm_timeline_items.synced IS
  'Hashes of what the sync last wrote of its task''s title, description and due date (crm_task_words): here and not at the task, whose data others write whole.';
COMMENT ON COLUMN public.crm_timeline_items.missed_run_id IS
  'The last weekly reconcile whose list did not hold it: missing in the next one too, it is gone there.';
CREATE INDEX IF NOT EXISTS idx_crm_timeline_items_ask ON public.crm_timeline_items (connection_id, object, updated_at) WHERE ask;
CREATE TABLE IF NOT EXISTS public.crm_timeline_names (
  connection_id uuid NOT NULL,
  object        text NOT NULL,
  remote_id     text NOT NULL,
  named         text NOT NULL,   -- `deal:<remote id>`, `person:...`, `company:...`
  PRIMARY KEY (connection_id, object, remote_id, named),
  FOREIGN KEY (connection_id, object, remote_id) REFERENCES public.crm_timeline_items ON DELETE CASCADE
);
CREATE INDEX IF NOT EXISTS idx_crm_timeline_names_named ON public.crm_timeline_names (connection_id, named);
ALTER TABLE public.crm_timeline_items ENABLE ROW LEVEL SECURITY;
ALTER TABLE public.crm_timeline_names ENABLE ROW LEVEL SECURITY;
REVOKE ALL ON TABLE public.crm_timeline_items, public.crm_timeline_names FROM PUBLIC, anon, authenticated;
GRANT ALL ON TABLE public.crm_timeline_items, public.crm_timeline_names TO service_role;

-- What is written of a connection's notes and activities, and what is taken off, one after the other. Taken last by whoever changes
-- a link (its trigger is deferred to the commit), never held by anyone who waits for a link of a deal, a person or a company.
CREATE OR REPLACE FUNCTION public.crm_timeline_lock(p_connection_id uuid)
RETURNS void
LANGUAGE sql
SET search_path = public, pg_temp
AS $$ SELECT pg_advisory_xact_lock(hashtextextended('crm_timeline:' || p_connection_id::text, 511)) $$;

-- What a person's own delete found the lock taken for: it never waits for it. Taken off by whoever comes next, at the latest by
-- crm_timeline_run_due (every minute).
CREATE TABLE IF NOT EXISTS public.crm_timeline_due (
  connection_id uuid NOT NULL REFERENCES public.crm_connections(id) ON DELETE CASCADE,
  named         text NOT NULL,
  PRIMARY KEY (connection_id, named)
);
ALTER TABLE public.crm_timeline_due ENABLE ROW LEVEL SECURITY;
REVOKE ALL ON TABLE public.crm_timeline_due FROM PUBLIC, anon, authenticated;
GRANT ALL ON TABLE public.crm_timeline_due TO service_role;

-- The part of a connection's settings that says what may be seen.
CREATE OR REPLACE FUNCTION public.crm_timeline_choice(p_settings jsonb)
RETURNS jsonb
LANGUAGE sql
IMMUTABLE
SET search_path = public, pg_temp
AS $$
  SELECT jsonb_build_object('pull_pipeline_remote_ids', p_settings->'pull_pipeline_remote_ids',
                            'pull_filter_remote_id', p_settings->'pull_filter_remote_id',
                            'pull_private_records', p_settings->'pull_private_records')
$$;

-- What the sync last wrote of a task's words (crm_timeline_items.synced): a field that is not this any more is a person's.
CREATE OR REPLACE FUNCTION public.crm_task_words(p_title text, p_description text, p_due_date timestamptz)
RETURNS jsonb
LANGUAGE sql
STABLE
SET search_path = public, pg_temp
AS $$
  SELECT jsonb_build_object('title', md5(COALESCE(p_title, '')), 'description', md5(COALESCE(p_description, '')),
                            'due_date', md5(COALESCE(extract(epoch FROM p_due_date)::text, '')))
$$;

-- The one place where what is shown is taken off: of the items that name one of p_named (NULL: of all of the connection), or of
-- these p_remote_ids of p_object. Rows are deleted, an open task is cancelled, a finished one stays finished, and title, description,
-- due date, contact, company and data of both go, also what a person typed (v_typed_stays); the hash of the link is cleared, so its next
-- read writes it anew. p_ask: they are read again by id. p_keep (a choice,
-- the end of the connection: the records themselves are what they were): a task a person finished or edited stays exactly as it is.
CREATE OR REPLACE FUNCTION public.crm_timeline_take_off(
  p_connection_id uuid,
  p_named         text[],
  p_object        text DEFAULT NULL,
  p_remote_ids    text[] DEFAULT NULL,
  p_ask           boolean DEFAULT false,
  p_keep          boolean DEFAULT false
) RETURNS integer
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = public, pg_temp
AS $$
DECLARE
  v_count integer;
  v_title text;
  v_org text;
  v_objects text[];
  v_ids text[];
  v_old_suppress text := current_setting('app.crm_suppress_notifications', true);
  -- Asked of Borce, 2026-12-03: when the record itself may not be seen, does what a person typed in its task stay? true: it does.
  v_typed_stays constant boolean := false;
BEGIN
  PERFORM public.crm_timeline_lock(p_connection_id);
  IF p_remote_ids IS NOT NULL THEN
    WITH done AS (
      UPDATE public.crm_timeline_items i SET shown = false, ask = p_ask, asked_at = CASE WHEN NOT p_ask THEN i.asked_at END, tries = CASE WHEN p_ask OR i.shown THEN 0 ELSE i.tries END, kept = i.kept AND p_keep, updated_at = now()
       WHERE i.connection_id = p_connection_id AND i.object = p_object AND i.remote_id = ANY (p_remote_ids)
         AND (i.shown OR i.ask <> p_ask OR (p_ask AND i.tries > 0) OR (i.kept AND NOT p_keep))
      RETURNING i.object, i.remote_id
    )
    SELECT array_agg(d.object), array_agg(d.remote_id) INTO v_objects, v_ids FROM done d;
  ELSIF p_named IS NOT NULL THEN
    WITH done AS (
      UPDATE public.crm_timeline_items i SET shown = false, ask = p_ask, asked_at = CASE WHEN NOT p_ask THEN i.asked_at END, tries = CASE WHEN p_ask OR i.shown THEN 0 ELSE i.tries END, kept = i.kept AND p_keep, updated_at = now()
        FROM (SELECT DISTINCT m.object, m.remote_id FROM public.crm_timeline_names m
               WHERE m.connection_id = p_connection_id AND m.named = ANY (p_named)) n
       WHERE i.connection_id = p_connection_id AND i.object = n.object AND i.remote_id = n.remote_id
         AND (i.shown OR i.ask <> p_ask OR (p_ask AND i.tries > 0) OR (i.kept AND NOT p_keep))
      RETURNING i.object, i.remote_id
    )
    SELECT array_agg(d.object), array_agg(d.remote_id) INTO v_objects, v_ids FROM done d;
  ELSE
    WITH done AS (
      UPDATE public.crm_timeline_items i SET shown = false, ask = p_ask, asked_at = CASE WHEN NOT p_ask THEN i.asked_at END, tries = CASE WHEN p_ask OR i.shown THEN 0 ELSE i.tries END, kept = i.kept AND p_keep, updated_at = now()
       WHERE i.connection_id = p_connection_id
         AND (i.shown OR i.ask <> p_ask OR (p_ask AND i.tries > 0) OR (i.kept AND NOT p_keep))
      RETURNING i.object, i.remote_id
    )
    SELECT array_agg(d.object), array_agg(d.remote_id) INTO v_objects, v_ids FROM done d;
  END IF;
  IF v_ids IS NULL THEN
    RETURN 0;
  END IF;
  SELECT c.organization_id, left('Activity in ' || COALESCE(p.display_name, 'the CRM'), 255) INTO v_org, v_title
    FROM public.crm_connections c LEFT JOIN public.crm_providers p ON p.provider = c.provider WHERE c.id = p_connection_id;
  PERFORM set_config('app.crm_suppress_notifications', 'true', true);
  WITH ids AS MATERIALIZED (
    SELECT v_org AS organization_id, t.object, t.remote_id,
           public.crm_timeline_id(p_connection_id, t.object, t.remote_id, 'deal') AS deal,
           public.crm_timeline_id(p_connection_id, t.object, t.remote_id, 'person') AS person,
           public.crm_timeline_id(p_connection_id, t.object, t.remote_id, 'company') AS company,
           public.crm_timeline_id(p_connection_id, t.object, t.remote_id, 'task') AS task
      FROM unnest(v_objects, v_ids) AS t(object, remote_id)
  ), x1 AS (DELETE FROM public.deal_activities a USING ids q WHERE a.id = q.deal AND a.organization_id = q.organization_id
  ), x2 AS (DELETE FROM public.contact_activities a USING ids q WHERE a.id = q.person AND a.organization_id = q.organization_id
  ), x3 AS (DELETE FROM public.company_activities a USING ids q WHERE a.id = q.company AND a.organization_id = q.organization_id
  ), was AS (
    SELECT k.id, q.remote_id, k.status IN ('pending', 'in_progress', 'scheduled', 'in_review') AS is_open,
           NOT v_typed_stays OR i.synced IS NULL OR i.synced->>'title' = w.now->>'title' AS title_goes,
           NOT v_typed_stays OR i.synced IS NULL OR i.synced->>'description' = w.now->>'description' AS description_goes,
           NOT v_typed_stays OR i.synced IS NULL OR i.synced->>'due_date' = w.now->>'due_date' AS due_goes,
           (i.synced IS DISTINCT FROM w.now                                                           -- edited, or not known
            OR (k.status NOT IN ('pending', 'in_progress', 'scheduled', 'in_review') AND COALESCE(k.metadata->>'closed_by_sync', '') <> 'true')) AS persons
      FROM ids q JOIN public.tasks k ON k.id = q.task AND k.organization_id = q.organization_id AND q.object = 'activity'
      JOIN public.crm_timeline_items i ON i.connection_id = p_connection_id AND i.object = q.object AND i.remote_id = q.remote_id
     CROSS JOIN LATERAL (SELECT public.crm_task_words(k.title, k.description, k.due_date) AS now) w
  ), x4 AS (
    UPDATE public.tasks k
       SET status = CASE WHEN o.is_open THEN 'cancelled'::public.task_status ELSE k.status END,
           title = CASE WHEN o.title_goes THEN v_title ELSE k.title END,
           description = CASE WHEN o.description_goes THEN NULL ELSE k.description END,
           due_date = CASE WHEN o.due_goes THEN NULL ELSE k.due_date END,
           contact_id = NULL, company_id = NULL, updated_at = now(),
           metadata = (k.metadata - ARRAY['crm_deal_id', 'owner', 'url', 'due_date', 'kind', 'remote_kind'])
                      || CASE WHEN o.is_open THEN '{"closed_by_sync": true}'::jsonb ELSE '{}'::jsonb END
      FROM was o
     WHERE k.id = o.id AND NOT (p_keep AND o.persons)
  ), x6 AS (
    UPDATE public.crm_timeline_items i
       SET kept = p_keep AND o.persons,
           words_off = i.words_off OR NOT (p_keep AND o.persons),
           synced = CASE WHEN p_keep AND o.persons THEN i.synced ELSE jsonb_build_object(
                      'title', CASE WHEN o.title_goes THEN e.now ELSE i.synced END->>'title',
                      'description', CASE WHEN o.description_goes THEN e.now ELSE i.synced END->>'description',
                      'due_date', CASE WHEN o.due_goes THEN e.now ELSE i.synced END->>'due_date') END
      FROM was o CROSS JOIN (SELECT public.crm_task_words(v_title, NULL, NULL) AS now) e
     WHERE i.connection_id = p_connection_id AND i.object = 'activity' AND i.remote_id = o.remote_id
  ), x5 AS (
    UPDATE public.crm_external_ids x SET field_hash = NULL
      FROM ids q WHERE x.connection_id = p_connection_id AND x.object = q.object AND x.remote_id = q.remote_id
       AND x.last_pulled_at IS NOT NULL AND x.field_hash IS NOT NULL
  )
  SELECT count(*) INTO v_count FROM ids;
  PERFORM set_config('app.crm_suppress_notifications', COALESCE(v_old_suppress, ''), true);
  RETURN v_count;
END;
$$;

CREATE OR REPLACE FUNCTION public.crm_timeline_catch_up(p_connection_id uuid)
RETURNS integer
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = public, pg_temp
AS $$
DECLARE
  v_named text[];
BEGIN
  PERFORM public.crm_timeline_lock(p_connection_id);
  WITH gone AS (DELETE FROM public.crm_timeline_due d WHERE d.connection_id = p_connection_id RETURNING d.named)
  SELECT array_agg(g.named) INTO v_named FROM gone g;
  IF v_named IS NULL THEN
    RETURN 0;
  END IF;
  RETURN public.crm_timeline_take_off(p_connection_id, v_named, NULL, NULL, true);   -- read once more: it may be another record's now
END;
$$;

-- The queue of every connection (pg_cron, every minute), in the order of their ids; one that fails or is held keeps its part.
CREATE OR REPLACE FUNCTION public.crm_timeline_run_due()
RETURNS integer
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = public, pg_temp
SET lock_timeout = '5s'
AS $$
DECLARE
  v_id uuid;
  v_count integer := 0;
BEGIN
  FOR v_id IN SELECT DISTINCT q.connection_id FROM public.crm_timeline_due q ORDER BY 1 LOOP
    BEGIN
      v_count := v_count + public.crm_timeline_catch_up(v_id);
    EXCEPTION WHEN OTHERS THEN
      RAISE WARNING 'crm_timeline_run_due: connection % not caught up: %', v_id, SQLSTATE;
    END;
  END LOOP;
  RETURN v_count;
END;
$$;

-- To be read again by id, at most p_limit, the longest waiting first; each until it was answered five times. A question is taken until it
-- is answered or put back; one that was not within half an hour (its worker died) is asked again, and that was a try.
CREATE OR REPLACE FUNCTION public.crm_timeline_asked(
  p_organization_id text,
  p_connection_id   uuid,
  p_object          text,
  p_limit           integer
) RETURNS SETOF text
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = public, pg_temp
AS $$
BEGIN
  PERFORM public.crm_connection_of(p_organization_id, p_connection_id);
  PERFORM public.crm_timeline_catch_up(p_connection_id);
  UPDATE public.crm_timeline_items i SET tries = i.tries + 1, asked_at = NULL
   WHERE i.connection_id = p_connection_id AND i.object = p_object AND i.ask AND i.asked_at < clock_timestamp() - interval '30 minutes';
  RETURN QUERY
  WITH next AS (
    SELECT q.object, q.remote_id, q.updated_at FROM public.crm_timeline_items q
     WHERE q.connection_id = p_connection_id AND q.organization_id = p_organization_id AND q.object = p_object AND q.ask AND q.tries < 5
       AND q.asked_at IS NULL
     ORDER BY q.updated_at, q.remote_id LIMIT LEAST(GREATEST(COALESCE(p_limit, 200), 1), 1000)
  ), taken AS (
    UPDATE public.crm_timeline_items i SET asked_at = clock_timestamp() FROM next n
     WHERE i.connection_id = p_connection_id AND i.object = n.object AND i.remote_id = n.remote_id
  )
  SELECT n.remote_id FROM next n ORDER BY n.updated_at, n.remote_id;
END;
$$;

-- What became of the question: p_answered were read or refused for good (one try each), p_failed met a fault of the remote (no try, but
-- they come after the others); p_back was not asked and is put back where it was.
CREATE OR REPLACE FUNCTION public.crm_timeline_answered(
  p_organization_id text,
  p_connection_id   uuid,
  p_object          text,
  p_answered        text[],
  p_failed          text[],
  p_back            text[] DEFAULT '{}'
) RETURNS integer
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = public, pg_temp
AS $$
DECLARE
  v_count integer;
BEGIN
  PERFORM public.crm_connection_of(p_organization_id, p_connection_id);
  IF COALESCE(cardinality(p_answered), 0) + COALESCE(cardinality(p_failed), 0) + COALESCE(cardinality(p_back), 0) > 1000 THEN
    RAISE EXCEPTION 'crm_timeline_answered: at most 1000 ids' USING ERRCODE = '22023';
  END IF;
  UPDATE public.crm_timeline_items i
     SET tries = i.tries + CASE WHEN i.remote_id = ANY (p_answered) THEN 1 ELSE 0 END, asked_at = NULL,
         updated_at = CASE WHEN i.remote_id = ANY (p_back) THEN i.updated_at ELSE clock_timestamp() END
   WHERE i.connection_id = p_connection_id AND i.object = p_object AND i.remote_id = ANY (p_answered || p_failed || p_back);
  GET DIAGNOSTICS v_count = ROW_COUNT;
  RETURN v_count;
END;
$$;

-- p_rows [{key (the remote id), names (every record it names: `deal:<remote id>`, ...), deal_id, contact_id, company_id (the places it has a row at), title, content, at, author_user_id,
-- meta, remove, task}]: one row per place, written again at every call and taken away where the place is not named any more;
-- `remove` takes all of them away and cancels an open task: with `names` it is kept as one that may not be shown
-- now (`ask`: read it again by id; `waits`: when all it names may be seen by now), without it is gone there. `cause` (record: it is private there or
-- names other records; choice: only what is chosen): whether a person's task stays (crm_timeline_take_off). A row is written only while every record in `names` is linked and may be
-- seen, whatever the caller thought, and while the settings say the same as those it was judged under (p_choice: of them the
-- three crm_timeline_choice names): else it is taken off (skip_reason parent_not_pulled). `task` {title, description, due_at, assigned_to_user_id, contact_id,
-- company_id, deal_id, done, done_at}: a task of the type crm_task is made when it is open, changed while it is open, completed
-- when it is done there, never opened again; null leaves a task there is as it is. One the sync cancelled (nobody kept it, the
-- setting was off, it was gone there) is opened again when it is to be there again; one a person cancelled is not.
--
-- On purpose: a deal's row never moves its last activity and names no person (457 counts a note's person to the deal), a
-- person's row is in contact_activities and not in contact_notes, and a task names its deal in its metadata only: the follow-up
-- writer, the routing of replies, the deal's clock and its health read none of it (D36, D33). Nothing is sent, nobody is notified.
CREATE OR REPLACE FUNCTION public.crm_sync_timeline(
  p_organization_id text,
  p_connection_id   uuid,
  p_object          text,
  p_rows            jsonb,
  p_choice          jsonb
) RETURNS TABLE (key text, sellton_id uuid, task_id uuid, written integer, skip_reason text)
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = public, pg_temp
AS $$
#variable_conflict use_column
DECLARE
  v_conn public.crm_connections := public.crm_connection_of(p_organization_id, p_connection_id);
  v_old_suppress text := current_setting('app.crm_suppress_notifications', true);
  r jsonb;
  t jsonb;
  v_names text[]; v_all boolean; v_other boolean; v_keep boolean; v_synced jsonb; v_words jsonb; v_off boolean;
  v_key text; v_deal uuid; v_contact uuid; v_company uuid; v_task uuid; v_first uuid; v_count integer; v_n integer;
  v_at timestamptz; v_title text; v_content text; v_author text; v_keeper text; v_meta jsonb; v_removed boolean; v_done boolean;
  v_state text; v_detail text;
BEGIN
  IF p_object IS NULL OR p_object NOT IN ('note', 'activity') THEN
    RAISE EXCEPTION 'crm_sync_timeline: note or activity' USING ERRCODE = '22023';
  END IF;
  IF p_rows IS NULL OR jsonb_typeof(p_rows) <> 'array' OR jsonb_array_length(p_rows) > 500 THEN
    RAISE EXCEPTION 'crm_sync_timeline: rows must be an array of at most 500' USING ERRCODE = '22023', DETAIL = 'bad_rows';
  END IF;
  IF v_conn.status = 'disconnected' OR NOT public.crm_provider_is_crm(v_conn.provider) THEN
    RAISE EXCEPTION 'crm_sync_timeline: not an open connection to a CRM' USING ERRCODE = 'P0002', DETAIL = 'connection_not_found';
  END IF;
  -- the connection and what the rows are about is held first, a company before its people and deals: whoever deletes one of them or
  -- closes the connection is waited for here, with nothing in the hand, or waits for the end of this
  PERFORM 1 FROM public.crm_connections c WHERE c.id = p_connection_id FOR KEY SHARE;
  PERFORM 1 FROM public.companies c WHERE c.organization_id = p_organization_id AND c.id IN (
    SELECT CASE WHEN v ~ '^[0-9a-fA-F]{8}(-[0-9a-fA-F]{4}){3}-[0-9a-fA-F]{12}$' THEN v::uuid END FROM jsonb_array_elements(p_rows) e, unnest(ARRAY[e->>'company_id', e->'task'->>'company_id']) v)
    ORDER BY c.id FOR KEY SHARE;
  PERFORM 1 FROM public.contacts c WHERE c.organization_id = p_organization_id AND c.id IN (
    SELECT CASE WHEN v ~ '^[0-9a-fA-F]{8}(-[0-9a-fA-F]{4}){3}-[0-9a-fA-F]{12}$' THEN v::uuid END FROM jsonb_array_elements(p_rows) e, unnest(ARRAY[e->>'contact_id', e->'task'->>'contact_id']) v)
    ORDER BY c.id FOR KEY SHARE;
  PERFORM 1 FROM public.deals c WHERE c.organization_id = p_organization_id AND c.id IN (
    SELECT CASE WHEN v ~ '^[0-9a-fA-F]{8}(-[0-9a-fA-F]{4}){3}-[0-9a-fA-F]{12}$' THEN v::uuid END FROM jsonb_array_elements(p_rows) e, unnest(ARRAY[e->>'deal_id']) v)
    ORDER BY c.id FOR KEY SHARE;
  PERFORM public.crm_timeline_catch_up(p_connection_id);
  SELECT * INTO v_conn FROM public.crm_connections c WHERE c.id = p_connection_id;
  v_other := v_conn.status = 'disconnected'
             OR public.crm_timeline_choice(v_conn.settings) IS DISTINCT FROM public.crm_timeline_choice(COALESCE(p_choice, '{}'::jsonb));
  PERFORM set_config('app.crm_suppress_notifications', 'true', true);
  FOR r IN SELECT value FROM jsonb_array_elements(p_rows) LOOP
    v_key := r->>'key'; v_first := NULL; v_task := NULL; v_count := 0;
    BEGIN
      IF NULLIF(v_key, '') IS NULL THEN
        RAISE EXCEPTION 'no key' USING ERRCODE = '22023';
      END IF;
      v_removed := COALESCE((r->>'remove')::boolean, false);
      v_synced := NULL; v_off := NULL; v_words := NULL;
      SELECT i.synced, i.words_off INTO v_synced, v_off FROM public.crm_timeline_items i
       WHERE i.connection_id = p_connection_id AND i.object = p_object AND i.remote_id = v_key;
      v_names := CASE WHEN jsonb_typeof(r->'names') = 'array' THEN ARRAY(SELECT DISTINCT jsonb_array_elements_text(r->'names')) END;
      IF NOT v_removed AND COALESCE(cardinality(v_names), 0) = 0 THEN
        RAISE EXCEPTION 'no names' USING ERRCODE = '22023', DETAIL = 'no_names';
      END IF;
      -- the record itself, or a choice? Without a word of the caller: what was off already, and names what it named, is as it was
      v_keep := v_names IS NOT NULL AND CASE WHEN r->>'cause' = 'record' THEN false WHEN r->>'cause' = 'choice' THEN true
        ELSE EXISTS (SELECT 1 FROM public.crm_timeline_items i WHERE i.connection_id = p_connection_id AND i.object = p_object
                        AND i.remote_id = v_key AND NOT i.shown)
             AND v_names @> ARRAY(SELECT n.named FROM public.crm_timeline_names n WHERE n.connection_id = p_connection_id AND n.object = p_object AND n.remote_id = v_key)
             AND v_names <@ ARRAY(SELECT n.named FROM public.crm_timeline_names n WHERE n.connection_id = p_connection_id AND n.object = p_object AND n.remote_id = v_key)
        END;
      IF v_removed THEN
        PERFORM public.crm_timeline_take_off(p_connection_id, NULL, p_object, ARRAY[v_key], false, v_keep);
      END IF;
      IF v_names IS NULL THEN
        DELETE FROM public.crm_timeline_items i WHERE i.connection_id = p_connection_id AND i.object = p_object AND i.remote_id = v_key;
      ELSE
        SELECT count(*) = cardinality(v_names) INTO v_all
          FROM unnest(v_names) m
          JOIN public.crm_external_ids x ON x.connection_id = p_connection_id AND x.organization_id = p_organization_id
           AND x.object = split_part(m, ':', 1) AND x.remote_id = substr(m, length(split_part(m, ':', 1)) + 2)
         WHERE x.private_remote_at IS NULL AND x.remote_deleted_at IS NULL AND x.tombstoned_at IS NULL;
        INSERT INTO public.crm_timeline_items AS i (connection_id, object, remote_id, organization_id, ask)
        VALUES (p_connection_id, p_object, v_key, p_organization_id,
                v_removed AND (COALESCE((r->>'ask')::boolean, false) OR (v_all AND COALESCE((r->>'waits')::boolean, false))))
        ON CONFLICT (connection_id, object, remote_id) DO UPDATE
           SET ask = EXCLUDED.ask, missed_run_id = NULL, updated_at = now();
        DELETE FROM public.crm_timeline_names n
         WHERE n.connection_id = p_connection_id AND n.object = p_object AND n.remote_id = v_key AND n.named <> ALL (v_names);
        INSERT INTO public.crm_timeline_names (connection_id, object, remote_id, named)
        SELECT p_connection_id, p_object, v_key, m FROM unnest(v_names) m ON CONFLICT DO NOTHING;
        IF NOT v_removed AND (v_other OR NOT v_all) THEN
          PERFORM public.crm_timeline_take_off(p_connection_id, NULL, p_object, ARRAY[v_key], false, v_other OR v_keep);
          key := v_key; sellton_id := NULL; task_id := NULL; written := 0; skip_reason := 'parent_not_pulled';
          RETURN NEXT; CONTINUE;
        END IF;
      END IF;
      v_deal := CASE WHEN NOT v_removed THEN NULLIF(r->>'deal_id', '')::uuid END;
      v_contact := CASE WHEN NOT v_removed THEN NULLIF(r->>'contact_id', '')::uuid END;
      v_company := CASE WHEN NOT v_removed THEN NULLIF(r->>'company_id', '')::uuid END;
      v_at := LEAST(COALESCE(NULLIF(r->>'at', '')::timestamptz, now()), now());
      v_title := left(COALESCE(NULLIF(btrim(r->>'title'), ''), 'Note'), 300);
      v_content := left(COALESCE(r->>'content', ''), 20000);
      v_author := public.crm_member_or_null(p_organization_id, r->>'author_user_id');
      v_meta := COALESCE(CASE WHEN jsonb_typeof(r->'meta') = 'object' THEN r->'meta' END, '{}'::jsonb)
                || jsonb_build_object('source', 'crm_connect', 'crm_connection_id', p_connection_id, 'crm_object', p_object,
                                      'crm_remote_id', v_key);

      IF v_deal IS NOT NULL THEN
        INSERT INTO public.deal_activities AS a (id, deal_id, organization_id, activity_type, actor, actor_user_id, contact_id, title,
                                                 metadata, bumps_last_activity, created_at)
        SELECT public.crm_timeline_id(p_connection_id, p_object, v_key, 'deal'), d.id, p_organization_id, 'note', 'system', v_author,
               NULL, v_title, v_meta || jsonb_build_object('content', v_content), false, v_at
          FROM public.deals d WHERE d.id = v_deal AND d.organization_id = p_organization_id
        ON CONFLICT (id) DO UPDATE SET deal_id = EXCLUDED.deal_id, actor_user_id = EXCLUDED.actor_user_id, title = EXCLUDED.title,
               metadata = EXCLUDED.metadata, created_at = EXCLUDED.created_at
         WHERE a.organization_id = p_organization_id;
        GET DIAGNOSTICS v_n = ROW_COUNT;
        v_count := v_count + v_n;
        IF v_n > 0 THEN
          v_first := public.crm_timeline_id(p_connection_id, p_object, v_key, 'deal');
        END IF;
      ELSE
        DELETE FROM public.deal_activities a
         WHERE a.id = public.crm_timeline_id(p_connection_id, p_object, v_key, 'deal') AND a.organization_id = p_organization_id;
      END IF;

      IF v_contact IS NOT NULL THEN
        INSERT INTO public.contact_activities AS a (id, contact_id, organization_id, user_id, activity_type, title, description,
                                                    metadata, occurred_at, created_at)
        SELECT public.crm_timeline_id(p_connection_id, p_object, v_key, 'person'), c.id, p_organization_id, v_author, 'note', v_title,
               v_content, v_meta, v_at, v_at
          FROM public.contacts c WHERE c.id = v_contact AND c.organization_id = p_organization_id
        ON CONFLICT (id) DO UPDATE SET contact_id = EXCLUDED.contact_id, user_id = EXCLUDED.user_id, title = EXCLUDED.title,
               description = EXCLUDED.description, metadata = EXCLUDED.metadata, occurred_at = EXCLUDED.occurred_at,
               created_at = EXCLUDED.created_at, updated_at = now()
         WHERE a.organization_id = p_organization_id;
        GET DIAGNOSTICS v_n = ROW_COUNT;
        v_count := v_count + v_n;
        IF v_n > 0 THEN
          v_first := COALESCE(v_first, public.crm_timeline_id(p_connection_id, p_object, v_key, 'person'));
        END IF;
      ELSE
        DELETE FROM public.contact_activities a
         WHERE a.id = public.crm_timeline_id(p_connection_id, p_object, v_key, 'person') AND a.organization_id = p_organization_id;
      END IF;

      IF v_company IS NOT NULL THEN
        INSERT INTO public.company_activities AS a (id, organization_id, company_id, activity_type, title, description,
                                                    created_by_user_id, metadata, created_at)
        SELECT public.crm_timeline_id(p_connection_id, p_object, v_key, 'company'), p_organization_id, c.id, 'note_added', v_title,
               v_content, 'system', v_meta, v_at
          FROM public.companies c WHERE c.id = v_company AND c.organization_id = p_organization_id
        ON CONFLICT (id) DO UPDATE SET company_id = EXCLUDED.company_id, title = EXCLUDED.title,
               description = EXCLUDED.description, metadata = EXCLUDED.metadata, created_at = EXCLUDED.created_at, updated_at = now()
         WHERE a.organization_id = p_organization_id;
        GET DIAGNOSTICS v_n = ROW_COUNT;
        v_count := v_count + v_n;
        IF v_n > 0 THEN
          v_first := COALESCE(v_first, public.crm_timeline_id(p_connection_id, p_object, v_key, 'company'));
        END IF;
      ELSE
        DELETE FROM public.company_activities a
         WHERE a.id = public.crm_timeline_id(p_connection_id, p_object, v_key, 'company') AND a.organization_id = p_organization_id;
      END IF;

      IF p_object = 'activity' THEN
        v_task := public.crm_timeline_id(p_connection_id, p_object, v_key, 'task');
        t := CASE WHEN jsonb_typeof(r->'task') = 'object' THEN r->'task' END;
        v_done := COALESCE((t->>'done')::boolean, false);
        v_keeper := public.crm_member_or_null(p_organization_id, t->>'assigned_to_user_id');
        IF v_removed AND v_names IS NULL THEN
          UPDATE public.tasks k SET status = 'cancelled', metadata = k.metadata || jsonb_build_object('closed_by_sync', true), updated_at = now()
           WHERE k.id = v_task AND k.organization_id = p_organization_id
             AND k.status IN ('pending', 'in_progress', 'scheduled', 'in_review');
        ELSIF v_removed THEN
          NULL;
        ELSIF t IS NOT NULL AND NOT v_done AND v_keeper IS NOT NULL THEN
          INSERT INTO public.tasks AS k (id, organization_id, title, description, status, task_type, due_date, contact_id, company_id,
                                         assigned_to_user_id, metadata, created_at)
          VALUES (v_task, p_organization_id, left(COALESCE(NULLIF(btrim(t->>'title'), ''), 'Task'), 255),
                  left(t->>'description', 20000), 'pending', 'crm_task', NULLIF(t->>'due_at', '')::timestamptz,
                  (SELECT c.id FROM public.contacts c WHERE c.id = NULLIF(t->>'contact_id', '')::uuid AND c.organization_id = p_organization_id),
                  (SELECT c.id FROM public.companies c WHERE c.id = NULLIF(t->>'company_id', '')::uuid AND c.organization_id = p_organization_id),
                  v_keeper,
                  v_meta || jsonb_build_object('no_draft', true, 'remote_done', false)
                         || CASE WHEN NULLIF(t->>'deal_id', '') IS NULL THEN '{}'::jsonb ELSE jsonb_build_object('crm_deal_id', t->>'deal_id') END,
                  now())
          -- what a person typed there stays
          ON CONFLICT (id) DO UPDATE SET
                 title = CASE WHEN v_synced IS NULL OR v_synced->>'title' = md5(COALESCE(k.title, '')) THEN EXCLUDED.title ELSE k.title END,
                 description = CASE WHEN v_synced IS NULL OR v_synced->>'description' = md5(COALESCE(k.description, ''))
                                    THEN EXCLUDED.description ELSE k.description END,
                 due_date = CASE WHEN v_synced IS NULL OR v_synced->>'due_date' = public.crm_task_words(NULL, NULL, k.due_date)->>'due_date'
                                 THEN EXCLUDED.due_date ELSE k.due_date END,
                 contact_id = EXCLUDED.contact_id, company_id = EXCLUDED.company_id,
                 assigned_to_user_id = EXCLUDED.assigned_to_user_id, metadata = EXCLUDED.metadata, updated_at = now(),
                 status = CASE WHEN k.status = 'cancelled' THEN 'pending'::public.task_status ELSE k.status END
           WHERE k.organization_id = p_organization_id AND (k.status IN ('pending', 'in_progress', 'scheduled', 'in_review')
                 OR (k.status = 'cancelled' AND k.metadata->>'closed_by_sync' = 'true'));
          GET DIAGNOSTICS v_n = ROW_COUNT;
          IF v_n > 0 THEN
            v_off := false;
            v_words := public.crm_task_words(left(COALESCE(NULLIF(btrim(t->>'title'), ''), 'Task'), 255), left(t->>'description', 20000),
                                             NULLIF(t->>'due_at', '')::timestamptz);
          END IF;
        ELSIF t IS NOT NULL THEN
          -- done there, or nobody here keeps it any more
          UPDATE public.tasks k
             SET status = CASE WHEN v_done THEN 'completed'::public.task_status ELSE 'cancelled'::public.task_status END,
                 completed_at = CASE WHEN v_done THEN LEAST(COALESCE(NULLIF(t->>'done_at', '')::timestamptz, now()), now()) END,
                 metadata = k.metadata || jsonb_build_object('closed_by_sync', true), updated_at = now()
           WHERE k.id = v_task AND k.organization_id = p_organization_id
             AND k.status IN ('pending', 'in_progress', 'scheduled', 'in_review');
        END IF;
        -- one that was finished and then taken off has the words of the sync again
        IF NOT v_removed AND v_off AND NULLIF(btrim(t->>'title'), '') IS NOT NULL THEN
          UPDATE public.tasks k
             SET title = CASE WHEN v_synced->>'title' = md5(COALESCE(k.title, '')) THEN left(btrim(t->>'title'), 255) ELSE k.title END,
                 description = CASE WHEN v_synced->>'description' = md5(COALESCE(k.description, '')) THEN left(t->>'description', 20000) ELSE k.description END,
                 due_date = CASE WHEN v_synced->>'due_date' = public.crm_task_words(NULL, NULL, k.due_date)->>'due_date'
                                 THEN NULLIF(t->>'due_at', '')::timestamptz ELSE k.due_date END,
                 contact_id = (SELECT c.id FROM public.contacts c WHERE c.id = NULLIF(t->>'contact_id', '')::uuid AND c.organization_id = p_organization_id),
                 company_id = (SELECT c.id FROM public.companies c WHERE c.id = NULLIF(t->>'company_id', '')::uuid AND c.organization_id = p_organization_id),
                 metadata = k.metadata || CASE WHEN NULLIF(t->>'deal_id', '') IS NULL THEN '{}'::jsonb ELSE jsonb_build_object('crm_deal_id', t->>'deal_id') END,
                 updated_at = now()
           WHERE k.id = v_task AND k.organization_id = p_organization_id;
          v_off := false;
          v_words := public.crm_task_words(left(btrim(t->>'title'), 255), left(t->>'description', 20000), NULLIF(t->>'due_at', '')::timestamptz);
        END IF;
        IF v_done THEN   -- also one a person completed here: it is known there
          UPDATE public.tasks k SET metadata = k.metadata || jsonb_build_object('remote_done', true)
           WHERE k.id = v_task AND k.organization_id = p_organization_id AND COALESCE(k.metadata->>'remote_done', '') <> 'true';
        END IF;
        SELECT k.id INTO v_task FROM public.tasks k WHERE k.id = v_task AND k.organization_id = p_organization_id;
      END IF;

      key := v_key; sellton_id := COALESCE(v_task, v_first); task_id := v_task; written := v_count;
      skip_reason := CASE WHEN NOT v_removed AND COALESCE(v_task, v_first) IS NULL THEN 'not_stored' END;
      IF NOT v_removed THEN
        UPDATE public.crm_timeline_items i SET shown = skip_reason IS NULL, kept = i.kept AND skip_reason IS NOT NULL,
               synced = COALESCE(v_words, i.synced), words_off = COALESCE(v_off, i.words_off), tries = CASE WHEN skip_reason IS NULL THEN 0 ELSE i.tries END,
               ask = skip_reason IS NOT NULL
         WHERE i.connection_id = p_connection_id AND i.object = p_object AND i.remote_id = v_key;
      END IF;
      RETURN NEXT;
    EXCEPTION
    WHEN deadlock_detected OR serialization_failure OR query_canceled THEN
      RAISE;
    WHEN OTHERS THEN
      GET STACKED DIAGNOSTICS v_state = RETURNED_SQLSTATE, v_detail = PG_EXCEPTION_DETAIL;
      UPDATE public.crm_timeline_items i SET ask = true
       WHERE i.connection_id = p_connection_id AND i.object = p_object AND i.remote_id = v_key;
      key := v_key; sellton_id := NULL; task_id := NULL; written := 0;
      -- the detail of a constraint quotes the row: only a code of our own is told
      skip_reason := left('refused:' || v_state || CASE WHEN v_detail ~ '^[a-z_]{1,60}$' THEN ':' || v_detail ELSE '' END, 120);
      RETURN NEXT;
    END;
  END LOOP;
  PERFORM set_config('app.crm_suppress_notifications', COALESCE(v_old_suppress, ''), true);
END;
$$;

-- Pulled tasks a person completed in Sellton and the remote does not know yet: one push each, once (a remote that opens it
-- again keeps it open there).
CREATE OR REPLACE FUNCTION public.crm_task_sweep(
  p_organization_id text,
  p_connection_id   uuid,
  p_limit           integer DEFAULT 500
) RETURNS integer
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = public, pg_temp
AS $$
DECLARE
  v_conn public.crm_connections := public.crm_connection_of(p_organization_id, p_connection_id);
  v_rows jsonb;
BEGIN
  IF v_conn.status <> 'active' OR NOT public.crm_provider_is_crm(v_conn.provider) THEN
    RETURN 0;
  END IF;
  WITH mine AS (   -- one somebody is saving is taken the next time
    SELECT k.id
      FROM public.tasks k
     WHERE k.organization_id = p_organization_id
       AND k.id IN (SELECT x.sellton_id FROM public.crm_external_ids x
                     WHERE x.connection_id = p_connection_id AND x.organization_id = p_organization_id AND x.object = 'activity'
                       AND x.remote_deleted_at IS NULL AND x.tombstoned_at IS NULL)
       AND k.task_type::text = 'crm_task' AND k.status::text = 'completed'
       AND COALESCE(k.metadata->>'remote_done', '') <> 'true' AND NOT k.metadata ? 'done_sent'
     LIMIT LEAST(GREATEST(COALESCE(p_limit, 500), 1), 1000)
       FOR UPDATE OF k SKIP LOCKED
  ), sent AS (
    UPDATE public.tasks k SET metadata = k.metadata || jsonb_build_object('done_sent', now())
      FROM mine m WHERE k.id = m.id
    RETURNING k.id
  )
  SELECT jsonb_agg(jsonb_build_object('object', 'activity', 'sellton_id', s.id, 'operation', 'update', 'fields', jsonb_build_array('done')))
    INTO v_rows FROM sent s;
  IF v_rows IS NULL THEN
    RETURN 0;
  END IF;
  PERFORM public.crm_outbox_add(p_organization_id, p_connection_id, v_rows);
  RETURN jsonb_array_length(v_rows);
END;
$$;

-- 4. What Sellton has no place for, and what is private there now ----------------------------------------------------------

ALTER TABLE public.crm_external_ids
  ADD COLUMN IF NOT EXISTS remote_fields jsonb,
  ADD COLUMN IF NOT EXISTS private_remote_at timestamptz;
ALTER TABLE public.crm_external_ids DROP CONSTRAINT IF EXISTS crm_external_ids_remote_fields_check;
ALTER TABLE public.crm_external_ids ADD CONSTRAINT crm_external_ids_remote_fields_check
  CHECK (remote_fields IS NULL OR (jsonb_typeof(remote_fields) = 'object' AND octet_length(remote_fields::text) <= 8192)) NOT VALID;
ALTER TABLE public.crm_external_ids VALIDATE CONSTRAINT crm_external_ids_remote_fields_check;
COMMENT ON COLUMN public.crm_external_ids.remote_fields IS
  '511 (F5, H2): the remote''s fields Sellton has no place for, key and value as the remote says them, at most 8 KB. May hold personal data: read by no screen, prompt, push or export; gone with the record.';
COMMENT ON COLUMN public.crm_external_ids.private_remote_at IS
  '511 (D39, D3): since when Sellton may take nothing new of this record: it is private in the remote, or in a pipeline nobody chose. What there is stays as it is.';
CREATE INDEX IF NOT EXISTS idx_crm_external_ids_remote_fields
  ON public.crm_external_ids (connection_id) WHERE remote_fields IS NOT NULL;

-- A record that may not be seen any more takes off what names it; one that is linked or seen again has what names it asked for;
-- one that is another record of Sellton now has it written there. At the commit, by what is true then.
CREATE OR REPLACE FUNCTION public.crm_timeline_follow_link()
RETURNS trigger
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = public, pg_temp
AS $$
DECLARE
  x record;
  v_moved boolean;
  l public.crm_external_ids;
BEGIN
  IF TG_OP = 'DELETE' THEN x := OLD; ELSE x := NEW; END IF;
  v_moved := TG_OP = 'UPDATE' AND NEW.sellton_id IS DISTINCT FROM OLD.sellton_id;
  IF TG_OP = 'DELETE' OR ((v_moved OR (TG_OP = 'UPDATE' AND NEW.tombstoned_at IS DISTINCT FROM OLD.tombstoned_at))
                          AND NOT (NEW.private_remote_at IS NOT NULL AND OLD.private_remote_at IS NULL)
                          AND NOT (NEW.remote_deleted_at IS NOT NULL AND OLD.remote_deleted_at IS NULL)) THEN
    -- a person's delete or merge in Sellton: it holds what others may wait for, so it never waits here. One that is newly private or
    -- deleted there always does.
    IF NOT pg_try_advisory_xact_lock(hashtextextended('crm_timeline:' || x.connection_id::text, 511)) THEN
      INSERT INTO public.crm_timeline_due (connection_id, named)
      SELECT c.id, x.object || ':' || x.remote_id FROM public.crm_connections c WHERE c.id = x.connection_id
      ON CONFLICT DO NOTHING;
      RETURN NULL;
    END IF;
  ELSE
    PERFORM public.crm_timeline_lock(x.connection_id);
  END IF;
  IF NOT EXISTS (SELECT 1 FROM public.crm_timeline_names n WHERE n.connection_id = x.connection_id
                    AND n.named = x.object || ':' || x.remote_id) THEN
    RETURN NULL;
  END IF;
  SELECT * INTO l FROM public.crm_external_ids q WHERE q.connection_id = x.connection_id AND q.object = x.object AND q.remote_id = x.remote_id;
  IF l.id IS NULL OR l.private_remote_at IS NOT NULL OR l.remote_deleted_at IS NOT NULL OR l.tombstoned_at IS NOT NULL THEN
    -- deleted or merged there: what named it may name another record now, so it is read once more; marked by a choice
    -- (crm_timeline_follow_connection): a person's tasks stay
    PERFORM public.crm_timeline_take_off(x.connection_id, ARRAY[x.object || ':' || x.remote_id], NULL, NULL,
      l.remote_deleted_at IS NOT NULL AND l.tombstoned_at IS NULL AND l.private_remote_at IS NULL,
      l.remote_deleted_at IS NULL AND l.tombstoned_at IS NULL AND EXISTS (
        SELECT 1 FROM public.crm_connections c WHERE c.id = x.connection_id AND c.timeline_choice_at = l.private_remote_at));
    RETURN NULL;
  END IF;
  IF v_moved THEN
    PERFORM public.crm_timeline_take_off(x.connection_id, ARRAY[x.object || ':' || x.remote_id], NULL, NULL, true);
  END IF;
  UPDATE public.crm_timeline_items i SET ask = true, tries = 0, asked_at = NULL, updated_at = now()
    FROM public.crm_timeline_names n
   WHERE n.connection_id = x.connection_id AND n.named = x.object || ':' || x.remote_id
     AND i.connection_id = n.connection_id AND i.object = n.object AND i.remote_id = n.remote_id AND NOT i.shown
     AND NOT (i.ask AND i.tries = 0);
  RETURN NULL;
END;
$$;
DROP TRIGGER IF EXISTS trg_crm_timeline_follow_link ON public.crm_external_ids;
CREATE CONSTRAINT TRIGGER trg_crm_timeline_follow_link
  AFTER INSERT OR UPDATE OF private_remote_at, remote_deleted_at, tombstoned_at, sellton_id ON public.crm_external_ids
  DEFERRABLE INITIALLY DEFERRED
  FOR EACH ROW WHEN (NEW.object IN ('deal', 'person', 'company'))
  EXECUTE FUNCTION public.crm_timeline_follow_link();
DROP TRIGGER IF EXISTS trg_crm_timeline_follow_link_gone ON public.crm_external_ids;
CREATE CONSTRAINT TRIGGER trg_crm_timeline_follow_link_gone
  AFTER DELETE ON public.crm_external_ids
  DEFERRABLE INITIALLY DEFERRED
  FOR EACH ROW WHEN (OLD.object IN ('deal', 'person', 'company'))
  EXECUTE FUNCTION public.crm_timeline_follow_link();

-- Another choice of what is pulled, private records turned off or on, the end of the connection: all of it is taken off at once and
-- the deals of a pipeline that is not chosen any more are marked, at the commit, links first. The stamp is a part of what the lists of
-- deals, notes and activities were read under (Modal pull_scope.py): they are read in full again, also when the choice is changed back.
ALTER TABLE public.crm_connections ADD COLUMN IF NOT EXISTS timeline_choice_at timestamptz;
COMMENT ON COLUMN public.crm_connections.timeline_choice_at IS 'When what may be seen of the remote was last changed (a choice, private records, the end or the reopening).';
CREATE OR REPLACE FUNCTION public.crm_timeline_stamp_choice()
RETURNS trigger
LANGUAGE plpgsql
SET search_path = public, pg_temp
AS $$
BEGIN
  NEW.timeline_choice_at := clock_timestamp();
  RETURN NEW;
END;
$$;
DROP TRIGGER IF EXISTS trg_crm_timeline_stamp_choice ON public.crm_connections;
CREATE TRIGGER trg_crm_timeline_stamp_choice
  BEFORE UPDATE OF settings, status ON public.crm_connections
  FOR EACH ROW
  WHEN ((NEW.settings->'pull_pipeline_remote_ids') IS DISTINCT FROM (OLD.settings->'pull_pipeline_remote_ids')
        OR (NEW.settings->'pull_filter_remote_id') IS DISTINCT FROM (OLD.settings->'pull_filter_remote_id')
        OR (NEW.settings->'pull_private_records') IS DISTINCT FROM (OLD.settings->'pull_private_records')
        OR (NEW.status = 'disconnected') <> (OLD.status = 'disconnected'))
  EXECUTE FUNCTION public.crm_timeline_stamp_choice();
CREATE OR REPLACE FUNCTION public.crm_timeline_follow_connection()
RETURNS trigger
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = public, pg_temp
AS $$
DECLARE
  v_chosen jsonb;
  v_stamp timestamptz;
BEGIN
  SELECT c.settings->'pull_pipeline_remote_ids', c.timeline_choice_at INTO v_chosen, v_stamp FROM public.crm_connections c WHERE c.id = NEW.id;
  IF jsonb_typeof(v_chosen) = 'array' AND jsonb_array_length(v_chosen) > 0 THEN
    UPDATE public.crm_external_ids x SET private_remote_at = v_stamp, remote_fields = NULL
      FROM public.deals d
      JOIN public.crm_external_ids p ON p.connection_id = NEW.id AND p.object = 'pipeline' AND p.sellton_id = d.pipeline_id
     WHERE x.connection_id = NEW.id AND x.object = 'deal' AND x.sellton_id = d.id AND d.organization_id = NEW.organization_id
       AND x.private_remote_at IS NULL AND x.tombstoned_at IS NULL
       AND NOT EXISTS (SELECT 1 FROM jsonb_array_elements_text(v_chosen) c WHERE btrim(c) = p.remote_id);
  END IF;
  PERFORM public.crm_timeline_take_off(NEW.id, NULL, NULL, NULL, false, true);
  RETURN NULL;
END;
$$;
-- A commit has no statement timeout: a large connection has the time it needs, whatever the role's own limit is.
DROP TRIGGER IF EXISTS trg_crm_timeline_follow_connection ON public.crm_connections;
CREATE CONSTRAINT TRIGGER trg_crm_timeline_follow_connection
  AFTER UPDATE OF settings, status ON public.crm_connections
  DEFERRABLE INITIALLY DEFERRED
  FOR EACH ROW
  WHEN ((NEW.settings->'pull_pipeline_remote_ids') IS DISTINCT FROM (OLD.settings->'pull_pipeline_remote_ids')
        OR (NEW.settings->'pull_filter_remote_id') IS DISTINCT FROM (OLD.settings->'pull_filter_remote_id')
        OR (NEW.settings->'pull_private_records') IS DISTINCT FROM (OLD.settings->'pull_private_records')
        OR (NEW.status = 'disconnected') <> (OLD.status = 'disconnected'))
  EXECUTE FUNCTION public.crm_timeline_follow_connection();

-- Records that were read and may be seen: p_rows [{remote_id, fields?}], at most 1000. With `fields` the kept ones are replaced
-- (an empty object clears them; too large: none are kept); without it they stay. Either way the record is not private there.
-- Moves no time of the link.
CREATE OR REPLACE FUNCTION public.crm_note_records(
  p_organization_id text,
  p_connection_id   uuid,
  p_object          text,
  p_rows            jsonb
) RETURNS integer
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = public, pg_temp
AS $$
DECLARE
  v_conn public.crm_connections := public.crm_connection_of(p_organization_id, p_connection_id);
  v_count integer;
BEGIN
  IF p_rows IS NULL OR jsonb_typeof(p_rows) <> 'array' OR jsonb_array_length(p_rows) > 1000 THEN
    RAISE EXCEPTION 'crm_note_records: rows must be an array of at most 1000' USING ERRCODE = '22023';
  END IF;
  IF v_conn.status = 'disconnected' OR NOT public.crm_provider_is_crm(v_conn.provider) THEN
    RETURN 0;
  END IF;
  WITH input AS (
    SELECT DISTINCT ON (e.value->>'remote_id') e.value->>'remote_id' AS remote_id, e.value ? 'fields' AS told,
           CASE WHEN jsonb_typeof(e.value->'fields') = 'object' AND e.value->'fields' <> '{}'::jsonb
                 AND octet_length((e.value->'fields')::text) <= 8192 THEN e.value->'fields' END AS fields
      FROM jsonb_array_elements(p_rows) WITH ORDINALITY AS e(value, n)
     ORDER BY e.value->>'remote_id', e.n DESC
  )
  UPDATE public.crm_external_ids x
     SET remote_fields = CASE WHEN i.told THEN i.fields ELSE x.remote_fields END, private_remote_at = NULL
    FROM input i
   WHERE x.connection_id = p_connection_id AND x.organization_id = p_organization_id AND x.object = p_object
     AND x.remote_id = i.remote_id AND x.tombstoned_at IS NULL AND x.remote_deleted_at IS NULL
     AND (x.private_remote_at IS NOT NULL OR (i.told AND x.remote_fields IS DISTINCT FROM i.fields));
  GET DIAGNOSTICS v_count = ROW_COUNT;
  RETURN v_count;
END;
$$;

-- Linked records that were read and are private there (p_private), or in a pipeline nobody chose: marked, and nothing of theirs is
-- kept. The mark a choice made becomes the record's own when it is private there.
CREATE OR REPLACE FUNCTION public.crm_leave_out_links(
  p_organization_id text,
  p_connection_id   uuid,
  p_object          text,
  p_remote_ids      text[],
  p_private         boolean DEFAULT true
) RETURNS integer
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = public, pg_temp
AS $$
DECLARE
  v_count integer;
  v_choice timestamptz := (public.crm_connection_of(p_organization_id, p_connection_id)).timeline_choice_at;
BEGIN
  UPDATE public.crm_external_ids x
     SET private_remote_at = CASE WHEN p_private AND x.private_remote_at = v_choice THEN now() ELSE COALESCE(x.private_remote_at, now()) END,
         remote_fields = NULL
   WHERE x.connection_id = p_connection_id AND x.organization_id = p_organization_id AND x.object = p_object
     AND x.remote_id = ANY (p_remote_ids) AND x.tombstoned_at IS NULL
     AND (x.private_remote_at IS NULL OR x.remote_fields IS NOT NULL OR (p_private AND x.private_remote_at = v_choice));
  GET DIAGNOSTICS v_count = ROW_COUNT;
  RETURN v_count;
END;
$$;

-- deleted with the record, in Sellton (the tombstone) or there (deleted, merged away), and never another record's
CREATE OR REPLACE FUNCTION public.crm_drop_remote_fields()
RETURNS trigger
LANGUAGE plpgsql
SET search_path = public, pg_temp
AS $$
BEGIN
  NEW.remote_fields := NULL;
  RETURN NEW;
END;
$$;
DROP TRIGGER IF EXISTS trg_crm_drop_remote_fields ON public.crm_external_ids;
CREATE TRIGGER trg_crm_drop_remote_fields
  BEFORE UPDATE ON public.crm_external_ids
  FOR EACH ROW
  WHEN (NEW.remote_fields IS NOT NULL AND (NEW.tombstoned_at IS NOT NULL OR NEW.remote_deleted_at IS NOT NULL
                                           OR NEW.merged_into_remote_id IS NOT NULL
                                           OR NEW.sellton_id IS DISTINCT FROM OLD.sellton_id))
  EXECUTE FUNCTION public.crm_drop_remote_fields();

-- The staged copy of a record keeps them only until it is resolved or put away; that of a note or an activity keeps no word of it:
-- what may be shown stands on a timeline by then, what may not is kept nowhere.
CREATE OR REPLACE FUNCTION public.crm_cut_staged_fields()
RETURNS trigger
LANGUAGE plpgsql
SET search_path = public, pg_temp
AS $$
BEGIN
  NEW.payload := NEW.payload - 'other_fields';
  IF NEW.object IN ('note', 'activity') THEN
    NEW.payload := NEW.payload - ARRAY['body_text', 'body_html', 'subject', 'url', 'extra'];
  END IF;
  RETURN NEW;
END;
$$;
DROP TRIGGER IF EXISTS trg_crm_cut_staged_fields ON public.crm_sync_records;
CREATE TRIGGER trg_crm_cut_staged_fields
  BEFORE UPDATE ON public.crm_sync_records
  FOR EACH ROW
  WHEN (NEW.resolved_at IS NOT NULL AND (NEW.payload ? 'other_fields' OR NEW.object IN ('note', 'activity')))
  EXECUTE FUNCTION public.crm_cut_staged_fields();

-- Nothing of them 30 days after the connection was ended (a sign-in in between keeps them): from the 29th day, a batch every ten
-- minutes, so a million records are gone within that day. A row somebody holds is left for the next call.
CREATE OR REPLACE FUNCTION public.purge_crm_remote_fields(p_now timestamptz DEFAULT now(), p_batch integer DEFAULT 20000)
RETURNS integer
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = public, pg_temp
AS $$
DECLARE
  v_count integer;
BEGIN
  UPDATE public.crm_external_ids x SET remote_fields = NULL
   WHERE x.id IN (
     SELECT y.id FROM public.crm_external_ids y
      WHERE y.remote_fields IS NOT NULL
        AND y.connection_id IN (SELECT c.id FROM public.crm_connections c
                                 WHERE c.status = 'disconnected' AND c.disconnected_at <= p_now - interval '29 days')
      LIMIT LEAST(GREATEST(COALESCE(p_batch, 20000), 1), 100000)
        FOR UPDATE SKIP LOCKED);
  GET DIAGNOSTICS v_count = ROW_COUNT;
  -- the id lists of reconciles that never came to their end
  DELETE FROM public.crm_reconcile_seen n WHERE n.ctid = ANY (ARRAY(
    SELECT q.ctid FROM public.crm_sync_runs w JOIN public.crm_reconcile_seen q ON q.run_id = w.id
     WHERE w.mode = 'reconcile' AND w.status <> 'running' AND w.finished_at < p_now - interval '1 day'
     LIMIT LEAST(GREATEST(COALESCE(p_batch, 20000), 1), 100000)));
  RETURN v_count;
END;
$$;

-- 508's list and pulled tasks (D19); absent is off
CREATE OR REPLACE FUNCTION public.crm_connection_admin_keys()
RETURNS text[]
LANGUAGE sql
IMMUTABLE
AS $$ SELECT ARRAY['mostly_private_ok', 'pull_activity_tasks', 'pull_filter_remote_id', 'pull_pipeline_remote_ids', 'pull_private_records', 'push_pipeline_id', 'watch_signals']::text[] $$;

-- 5. Who may call, and the purge's schedule --------------------------------------------------------------------------------------

DO $$
DECLARE
  f text;
BEGIN
  FOREACH f IN ARRAY ARRAY[
    'public.crm_poll_slot(uuid, timestamptz)',
    'public.crm_reconcile_slot(uuid, timestamptz)',
    'public.crm_schedule_due(timestamptz, integer, integer)',
    'public.crm_reconcile_page(text, uuid, uuid, text, text[])',
    'public.crm_reconcile_end(text, uuid, uuid, text, numeric, integer, integer)',
    'public.crm_timeline_id(uuid, text, text, text)',
    'public.crm_sync_timeline(text, uuid, text, jsonb, jsonb)',
    'public.crm_timeline_lock(uuid)',
    'public.crm_task_words(text, text, timestamptz)',
    'public.crm_timeline_choice(jsonb)',
    'public.crm_timeline_take_off(uuid, text[], text, text[], boolean, boolean)',
    'public.crm_timeline_asked(text, uuid, text, integer)',
    'public.crm_timeline_answered(text, uuid, text, text[], text[], text[])',
    'public.crm_timeline_catch_up(uuid)',
    'public.crm_timeline_run_due()',
    'public.crm_timeline_stamp_choice()',
    'public.crm_timeline_follow_link()',
    'public.crm_timeline_follow_connection()',
    'public.crm_task_sweep(text, uuid, integer)',
    'public.crm_note_records(text, uuid, text, jsonb)',
    'public.crm_leave_out_links(text, uuid, text, text[], boolean)',
    'public.crm_drop_remote_fields()',
    'public.crm_cut_staged_fields()',
    'public.purge_crm_remote_fields(timestamptz, integer)',
    'public.crm_connection_admin_keys()']
  LOOP
    EXECUTE format('REVOKE ALL ON FUNCTION %s FROM PUBLIC, anon, authenticated', f);
    EXECUTE format('GRANT EXECUTE ON FUNCTION %s TO service_role', f);
  END LOOP;
END;
$$;

DO $do$
BEGIN
  -- the cron of crm_schedule_due is 514's, once the code that can run its jobs is deployed
  IF to_regnamespace('cron') IS NULL THEN
    RAISE NOTICE '511: pg_cron is not installed here; the purge of kept fields and the queue of the timelines are not scheduled';
    RETURN;
  END IF;
  IF EXISTS (SELECT 1 FROM cron.job WHERE jobname = 'sellton-crm-remote-fields-purge') THEN
    PERFORM cron.unschedule('sellton-crm-remote-fields-purge');
  END IF;
  PERFORM cron.schedule('sellton-crm-remote-fields-purge', '4-59/10 * * * *', $cron$SELECT public.purge_crm_remote_fields();$cron$);
  IF EXISTS (SELECT 1 FROM cron.job WHERE jobname = 'sellton-crm-timeline-due') THEN
    PERFORM cron.unschedule('sellton-crm-timeline-due');
  END IF;
  PERFORM cron.schedule('sellton-crm-timeline-due', '* * * * *', $cron$SELECT public.crm_timeline_run_due();$cron$);
END;
$do$;

NOTIFY pgrst, 'reload schema';
