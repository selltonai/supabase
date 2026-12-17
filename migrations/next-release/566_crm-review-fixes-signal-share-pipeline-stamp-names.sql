-- ============================================================
-- Migration: 566_crm-review-fixes-signal-share-pipeline-stamp-names
-- Date:      2026-12-17
-- Purpose:   Review of the CRM two-way sync as built (reads/REVIEW_CRM2_TWO_WAY_BUILT_2026_12_17.md), three should-fix:
--            S1 (D94): a signal note's outbox row carries the field `signal`, as an outreach note carries `touch` (560), so
--               the push counts it in the shared third of the day budget: past the third it waits for the next day and
--               the normal sync keeps its two thirds. crm_signal_notes_queue (557) and crm_signal_note_now (562) are
--               replaced as they are with the one field added.
--            S2 (D96): crm_save_connection_maps stamps the switch push_pipeline (crm_set_connection_switch, the one
--               writer of a switch) in the same transaction when the saved push pipeline differs from the one stored, so
--               a pipeline is never saved without its `from` (a failed stamp refuses the whole save). The app's own
--               second call stays and stamps again a moment later, which changes nothing that matters.
--            S4: crm_take_names gives a one-word person name to the first name and no last name (before: the same word
--               in both), and takes the CRM's own first and last name as they are when the newest staged record carries
--               them and together they make the name taken. Replaced as 562 wrote it otherwise.
--            One layer: no vendor name in this file.
-- Rollback:  rollback/566_crm-review-fixes-signal-share-pipeline-stamp-names.rollback.sql (the 557, 562 and 510 bodies).
-- ============================================================
SET LOCAL lock_timeout = '10s';

-- 1. S1: the signal notes wait for the shared third (D94) --------------------------------------------------------------------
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
    SELECT jsonb_agg(jsonb_build_object('object', 'note', 'sellton_id', ins.id, 'operation', 'create',
                              'fields', jsonb_build_array('signal'))) INTO v_rows FROM ins;
    IF v_rows IS NOT NULL THEN
      PERFORM public.crm_outbox_add(p_organization_id, c.id, v_rows);
      v_total := v_total + jsonb_array_length(v_rows);
    END IF;
  END LOOP;
  RETURN v_total;
END;
$$;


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
                                                                     'operation', 'create',
                                                                     'fields', jsonb_build_array('signal'))));
  INSERT INTO public.crm_sync_audit (organization_id, connection_id, run_id, object, sellton_id, remote_id, field,
                                     before_value, after_value, direction, actor_user_id)
  VALUES (p_organization_id, v.id, NULL, 'connection', v.id, NULL, 'signal_note_now', NULL,
          p_brain_signal_id::text, 'admin', left(p_actor_user_id, 200));
  RETURN jsonb_build_object('queued', true, 'note_id', v_note, 'company_id', v_company);
END;
$$;

-- 2. S2: the push pipeline is saved with its `from` or not at all (D96) --------------------------------------------------
-- p_maps [{kind, rows}]: each kind once, its rows as crm_set_field_maps takes them. A refusal of one leaves everything as it
-- was, the settings too. A push pipeline other than the stored one turns the switch push_pipeline on from now (off when
-- none), in this same transaction.
CREATE OR REPLACE FUNCTION public.crm_save_connection_maps(
  p_organization_id text,
  p_connection_id   uuid,
  p_settings        jsonb,
  p_maps            jsonb,
  p_actor_user_id   text
) RETURNS jsonb
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = public, pg_temp
AS $$
DECLARE
  v_conn public.crm_connections := public.crm_connection_of(p_organization_id, p_connection_id);
  v_map jsonb;
  v_settings jsonb;
  v_before text;
  v_after text;
BEGIN
  IF p_maps IS NULL OR jsonb_typeof(p_maps) <> 'array' OR jsonb_array_length(p_maps) > 20
     OR EXISTS (SELECT 1 FROM jsonb_array_elements(p_maps) m WHERE jsonb_typeof(m) <> 'object' OR m->>'kind' IS NULL)
     OR (SELECT count(DISTINCT m->>'kind') <> count(*) FROM jsonb_array_elements(p_maps) m) THEN
    RAISE EXCEPTION 'crm_save_connection_maps: an array of {kind, rows}, each kind once, is required' USING ERRCODE = '22023';
  END IF;
  PERFORM 1 FROM public.crm_connections c WHERE c.id = p_connection_id AND c.organization_id = p_organization_id FOR UPDATE;
  SELECT NULLIF(c.settings->>'push_pipeline_id', '') INTO v_before FROM public.crm_connections c WHERE c.id = p_connection_id;
  v_settings := public.crm_set_connection_settings(p_organization_id, p_connection_id, p_settings);
  FOR v_map IN SELECT m FROM jsonb_array_elements(p_maps) m LOOP
    PERFORM public.crm_set_field_maps(p_organization_id, p_connection_id, v_map->>'kind', v_map->'rows', p_actor_user_id);
  END LOOP;
  SELECT NULLIF(c.settings->>'push_pipeline_id', '') INTO v_after FROM public.crm_connections c WHERE c.id = p_connection_id;
  IF v_after IS DISTINCT FROM v_before AND v_conn.provider <> 'csv' AND public.crm_provider_is_crm(v_conn.provider)
     AND v_conn.status <> 'disconnected' THEN
    v_settings := public.crm_set_connection_switch(p_organization_id, p_connection_id, 'push_pipeline', v_after IS NOT NULL,
                                                   p_actor_user_id, NULL);
  END IF;
  RETURN v_settings;
END;
$$;

COMMENT ON FUNCTION public.crm_save_connection_maps(text, uuid, jsonb, jsonb, text) IS
  '510, 566 (D96): saves the settings and every kind of map whole or not at all; a changed push pipeline is stamped (switch push_pipeline) in the same transaction.';

-- 3. S4: Take names (switch 13) ---------------------------------------------------------------------------------------------
-- An admin takes the listed names (at most 1000 a press): companies through crm_update_companies and people through
-- crm_update_contacts, both with follow_names (556: never blank, a company name another company holds is refused and its
-- issue stays open). A person: the CRM's own first and last name when they make the name, else the first word and the
-- rest (a one-word name: no last name). The links are stamped as pulled, so the sweep does not send the name back. The
-- issues taken are resolved; one audit row and one done job row (apply_names) say who and how many. Taken whatever the
-- switch says: an admin asked for it (D97).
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
  -- 566 (S4): the CRM's own first and last name when its newest staged record carries them and together they make the
  -- name taken; else the first word is the first name and the rest the last name. A one-word name gives no last name
  -- (a blank clears nothing, D51), never the same word twice.
  SELECT jsonb_agg(jsonb_build_object('id', n.sellton_id, 'name', n.name, 'follow_names', true,
                                      'firstname', CASE WHEN p.whole THEN p.first_name
                                                        ELSE split_part(btrim(n.name), ' ', 1) END,
                                      'lastname', CASE WHEN p.whole THEN p.last_name
                                                       WHEN position(' ' IN btrim(n.name)) > 0
                                                       THEN NULLIF(btrim(substring(btrim(n.name)
                                                                                   FROM position(' ' IN btrim(n.name)) + 1)), '')
                                                  END))
    INTO v_people
    FROM pg_temp.crm_names_now n
    LEFT JOIN LATERAL (
      SELECT NULLIF(btrim(s.payload->>'first_name'), '') AS first_name,
             NULLIF(btrim(s.payload->>'last_name'), '') AS last_name, true AS whole
        FROM public.crm_external_ids x
        JOIN LATERAL (SELECT r.payload FROM public.crm_sync_records r
                       WHERE r.connection_id = v.id AND r.object = 'person' AND r.remote_id = x.remote_id
                         AND NOT COALESCE(r.payload ? 'not_read', false)
                       ORDER BY r.id DESC LIMIT 1) s ON true
       WHERE x.connection_id = v.id AND x.organization_id = p_organization_id AND x.object = 'person'
         AND x.sellton_id = n.sellton_id AND x.tombstoned_at IS NULL AND x.remote_deleted_at IS NULL
         AND COALESCE(NULLIF(btrim(s.payload->>'first_name'), ''), NULLIF(btrim(s.payload->>'last_name'), '')) IS NOT NULL
         AND lower(regexp_replace(btrim(concat_ws(' ', NULLIF(btrim(s.payload->>'first_name'), ''),
                                                       NULLIF(btrim(s.payload->>'last_name'), ''))), '\s+', ' ', 'g'))
             = lower(regexp_replace(btrim(n.name), '\s+', ' ', 'g'))
       ORDER BY x.updated_at DESC
       LIMIT 1) p ON true
   WHERE n.object = 'person';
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

-- Who may call (as before: service role only) ------------------------------------------------------------------------------
REVOKE ALL ON FUNCTION public.crm_signal_notes_queue(text, timestamptz) FROM PUBLIC, anon, authenticated;
REVOKE ALL ON FUNCTION public.crm_signal_note_now(text, uuid, bigint, text) FROM PUBLIC, anon, authenticated;
REVOKE ALL ON FUNCTION public.crm_save_connection_maps(text, uuid, jsonb, jsonb, text) FROM PUBLIC, anon, authenticated;
REVOKE ALL ON FUNCTION public.crm_take_names(text, uuid, text) FROM PUBLIC, anon, authenticated;
GRANT EXECUTE ON FUNCTION public.crm_signal_notes_queue(text, timestamptz) TO service_role;
GRANT EXECUTE ON FUNCTION public.crm_signal_note_now(text, uuid, bigint, text) TO service_role;
GRANT EXECUTE ON FUNCTION public.crm_save_connection_maps(text, uuid, jsonb, jsonb, text) TO service_role;
GRANT EXECUTE ON FUNCTION public.crm_take_names(text, uuid, text) TO service_role;

-- Verify:
-- select fields from crm_sync_outbox where object = 'note' order by id desc limit 5;   -> {signal} on a new signal note
-- select settings->'switches'->'push_pipeline' from crm_connections where id = '<connection>';   -> from = the save's time
