-- ============================================================
-- Migration: 570_crm-push-final-refusal
-- Date:      2026-12-18
-- Purpose:   CRM two-way wave 5, found by the stage proof of 2026-12-18: a record made in Sellton that the CRM refuses for
--            good (its own rules want a field Sellton does not send, e.g. a required custom deal field) was tried again
--            and again (attempts 3 and climbing). crm_outbox_finish (557's body) takes two more keys of a push answer:
--            `final` true ends the row at once as failed, whatever its attempts, so the sweep does not take the record
--            again until it changes (its rule for a failed row, unchanged); `issue_reason` is the reason of the ONE
--            push_failed issue the failure writes (before: the error code), so the admin reads which fields are wanted.
--            A push that sends neither key is handled exactly as before. No new table, column or issue kind.
--            One layer: no vendor name in this file.
-- Rollback:  rollback/570_crm-push-final-refusal.rollback.sql (557's body).
-- ============================================================
SET LOCAL lock_timeout = '10s';

-- 557's crm_outbox_finish; the only changes: `final` and `issue_reason` (570).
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
  v_final boolean;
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
      -- 570: a refusal the push knows is final (the remote's own rules want a field Sellton does not send) ends now
      v_final := COALESCE(r->>'final', '') = 'true';
      SELECT w.id INTO v_twin FROM public.crm_sync_outbox w
       WHERE w.connection_id = o.connection_id AND w.object = o.object AND w.sellton_id = o.sellton_id
         AND w.status = 'waiting';
      IF v_final OR (v_try = 1 AND o.attempts + 1 > 3) THEN
        UPDATE public.crm_sync_outbox x
           SET status = 'failed', attempts = o.attempts + v_try, error_code = left(r->>'error_code', 100),
               error_text = left(r->>'error_text', 300), in_flight_until = NULL, finished_at = now(), updated_at = now()
         WHERE x.id = o.id;
        INSERT INTO public.crm_sync_issues (organization_id, connection_id, object, remote_id, kind, reason, sellton_id)
        VALUES (p_organization_id, p_connection_id, o.object, o.remote_id, 'push_failed',
                left(COALESCE(NULLIF(r->>'issue_reason', ''), r->>'error_code', 'failed'), 300), o.sellton_id);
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
