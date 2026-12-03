-- Rollback of 511_crm-schedule-timeline-fields. The rows of pulled notes and activities and the tasks of the type crm_task stay
-- as they are (the enum value cannot be taken back); the kept fields of the remote and the schedule are gone.
-- remote_read_at is 506's and stays.
SET LOCAL lock_timeout = '10s';
DO $do$
BEGIN
  IF to_regnamespace('cron') IS NOT NULL THEN
    PERFORM cron.unschedule(j.jobid) FROM cron.job j
     WHERE j.jobname IN ('sellton-crm-sync-schedule', 'sellton-crm-remote-fields-purge');
  END IF;
END;
$do$;
DROP TRIGGER IF EXISTS trg_crm_drop_remote_fields ON public.crm_external_ids;
DROP TRIGGER IF EXISTS trg_crm_cut_staged_fields ON public.crm_sync_records;
DROP FUNCTION IF EXISTS public.crm_drop_remote_fields();
DROP FUNCTION IF EXISTS public.crm_cut_staged_fields();
DROP FUNCTION IF EXISTS public.purge_crm_remote_fields(timestamptz, integer);
DROP FUNCTION IF EXISTS public.crm_leave_out_links(text, uuid, text, text[]);
DROP FUNCTION IF EXISTS public.crm_note_records(text, uuid, text, jsonb);
DROP FUNCTION IF EXISTS public.crm_task_sweep(text, uuid, integer);
DROP FUNCTION IF EXISTS public.crm_sync_timeline(text, uuid, text, jsonb);
DROP FUNCTION IF EXISTS public.crm_timeline_id(uuid, text, text, text);
DROP FUNCTION IF EXISTS public.crm_schedule_due(timestamptz, integer, integer);
DROP FUNCTION IF EXISTS public.crm_reconcile_page(text, uuid, uuid, text, text[]);
DROP FUNCTION IF EXISTS public.crm_poll_slot(uuid, timestamptz);
DROP FUNCTION IF EXISTS public.crm_reconcile_slot(uuid, timestamptz);
DROP INDEX IF EXISTS public.idx_crm_external_ids_remote_fields;
ALTER TABLE public.crm_external_ids DROP CONSTRAINT IF EXISTS crm_external_ids_remote_fields_check;
ALTER TABLE public.crm_external_ids DROP COLUMN IF EXISTS remote_fields, DROP COLUMN IF EXISTS private_remote_at;

-- 508's function
CREATE OR REPLACE FUNCTION public.crm_connection_admin_keys()
RETURNS text[]
LANGUAGE sql
IMMUTABLE
AS $$ SELECT ARRAY['mostly_private_ok', 'pull_filter_remote_id', 'pull_pipeline_remote_ids', 'pull_private_records', 'push_pipeline_id', 'watch_signals']::text[] $$;

-- 502's function
CREATE OR REPLACE FUNCTION public.crm_reconcile_finish(
  p_organization_id text,
  p_connection_id   uuid,
  p_run_id          uuid,
  p_object          text,
  p_max_ratio       numeric DEFAULT 0.02
) RETURNS jsonb
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = public, pg_temp
AS $$
DECLARE
  v_run public.crm_sync_runs;
  v_linked integer;
  v_missing integer;
  v_marked integer := 0;
BEGIN
  PERFORM public.crm_connection_of(p_organization_id, p_connection_id);
  SELECT * INTO v_run FROM public.crm_sync_runs s
   WHERE s.id = p_run_id AND s.connection_id = p_connection_id AND s.organization_id = p_organization_id;
  IF v_run.id IS NULL OR v_run.mode <> 'reconcile' THEN
    RAISE EXCEPTION 'crm_reconcile_finish: not a reconcile run of this connection'
      USING ERRCODE = 'P0002', DETAIL = 'run_not_found';
  END IF;

  CREATE TEMP TABLE IF NOT EXISTS pg_temp.crm_reconcile_missing (link_id bigint, sellton_id uuid, remote_id text)
    ON COMMIT DROP;
  TRUNCATE pg_temp.crm_reconcile_missing;

  SELECT count(*) INTO v_linked FROM public.crm_external_ids x
   WHERE x.connection_id = p_connection_id AND x.organization_id = p_organization_id AND x.object = p_object
     AND x.remote_deleted_at IS NULL AND x.tombstoned_at IS NULL AND x.created_at < v_run.started_at;

  INSERT INTO pg_temp.crm_reconcile_missing
  SELECT x.id, x.sellton_id, x.remote_id FROM public.crm_external_ids x
   WHERE x.connection_id = p_connection_id AND x.organization_id = p_organization_id AND x.object = p_object
     AND x.remote_deleted_at IS NULL AND x.tombstoned_at IS NULL AND x.created_at < v_run.started_at
     AND NOT EXISTS (SELECT 1 FROM public.crm_sync_records s
                      WHERE s.connection_id = p_connection_id AND s.object = p_object
                        AND s.remote_id = x.remote_id AND s.run_id = p_run_id);
  GET DIAGNOSTICS v_missing = ROW_COUNT;

  IF v_missing = 0 THEN
    RETURN jsonb_build_object('linked', v_linked, 'missing', 0, 'marked', 0, 'stopped', false);
  END IF;
  IF v_missing > v_linked * COALESCE(p_max_ratio, 0.02) THEN
    INSERT INTO public.crm_sync_issues (organization_id, connection_id, run_id, object, kind, reason)
    VALUES (p_organization_id, p_connection_id, p_run_id, p_object, 'reconcile_stopped',
            format('missing=%s linked=%s', v_missing, v_linked));
    RETURN jsonb_build_object('linked', v_linked, 'missing', v_missing, 'marked', 0, 'stopped', true);
  END IF;

  UPDATE public.crm_external_ids x SET remote_deleted_at = now(), updated_at = now()
    FROM pg_temp.crm_reconcile_missing m WHERE x.id = m.link_id;
  GET DIAGNOSTICS v_marked = ROW_COUNT;
  INSERT INTO public.crm_sync_issues (organization_id, connection_id, run_id, object, remote_id, kind, sellton_id)
  SELECT p_organization_id, p_connection_id, p_run_id, p_object, m.remote_id, 'remote_deleted', m.sellton_id
    FROM pg_temp.crm_reconcile_missing m;
  RETURN jsonb_build_object('linked', v_linked, 'missing', v_missing, 'marked', v_marked, 'stopped', false);
END;
$$;
REVOKE ALL ON FUNCTION public.crm_reconcile_finish(text, uuid, uuid, text, numeric) FROM PUBLIC, anon, authenticated;
GRANT EXECUTE ON FUNCTION public.crm_reconcile_finish(text, uuid, uuid, text, numeric) TO service_role;

DROP TABLE IF EXISTS public.crm_reconcile_seen;
DROP TABLE IF EXISTS public.crm_sync_schedule;
DROP INDEX IF EXISTS public.idx_crm_sync_runs_first_import_done;
NOTIFY pgrst, 'reload schema';
