-- Reverses 560: the touch note functions go and 557's crm_set_connection_switch comes back (push_touches takes no start
-- in the past again). Roll back the app first, then Modal, then this. Not recoverable, and not needed: the rows of
-- crm_system_notes with kind touch stay (557's table, read by nothing after this; the notes written stay in the CRM).
-- Waiting outbox rows of those notes end as done with no text at the next push (Modal of before reads no touch source).
SET LOCAL lock_timeout = '10s';

DROP FUNCTION IF EXISTS public.crm_touch_notes_estimate(text, uuid, integer);
DROP FUNCTION IF EXISTS public.crm_touch_note_source(text, uuid);
DROP FUNCTION IF EXISTS public.crm_touch_notes_queue(text, timestamptz);
DROP FUNCTION IF EXISTS public.crm_touch_note_candidates(text, uuid, timestamptz);

-- 557's writer of a switch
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
REVOKE ALL ON FUNCTION public.crm_set_connection_switch(text, uuid, text, boolean, text, timestamptz) FROM PUBLIC, anon, authenticated;
GRANT EXECUTE ON FUNCTION public.crm_set_connection_switch(text, uuid, text, boolean, text, timestamptz) TO service_role;
