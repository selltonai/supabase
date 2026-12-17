-- ============================================================
-- Migration: 560_crm-touch-notes
-- Date:      2026-12-17
-- Purpose:   PLAN_CRM_TWO_WAY_SIGNALS_AND_SYNC_2026_12_16.md, build 5 "outreach logged in the CRM" (lane D, confirmed by
--            Borce 2026-12-17 on the defaults): D62 to D72 and switch 4 (push_touches) of section 19. One layer: no vendor
--            name in this file; every branch asks crm_provider_is_crm.
--            1. crm_set_connection_switch (557's body, one change): push_touches takes a start in the past too (the
--               backfill choice of switch 4: the last 30 days, the last 90 days or everything).
--            2. crm_touch_note_candidates: the touches of one connection, by the table of D62 (step 0, read only, in
--               NOTES_LANE_CRM2_D_2026_12_17.md): an email Sellton sent (tasks.send_status sent_success, at sent_at), a
--               LinkedIn invitation or message Sellton sent (a completed LinkedIn task with its dispatch mark, at
--               completed_at), a reply by email (contacts.last_incoming_email_at) and a reply on LinkedIn (an inbound
--               linkedin_messages row of the person's thread); a reply is one per person, channel and UTC day. Only for a
--               person with a live link on that connection (D65, D72), from the switch's `from` on (D70), not written yet.
--            3. crm_touch_notes_queue: for every open CRM connection with push_touches on, a crm_system_notes row (kind
--               touch, object person) and one outbox row (note, create, fields {touch}) per touch, oldest first; at most
--               500 touch rows wait per connection, so a long backfill never floods the outbox (D68 keeps the day's share
--               in the push). Runs twice = the second run adds nothing.
--            4. crm_touch_note_source: what the note says (D64: date, channel, step, subject, sender; no body, no text of
--               anybody else) and the deal the send names (D65). The text itself is built by Modal at push time.
--            5. crm_touch_notes_estimate: the count before the backfill choice (D92 for switch 4).
-- Projects:  selltonai-database/supabase (owner); selltonai-modal (crm_connect push, store) and selltonai (the CRM
--            settings routes) call the functions.
-- Contract:  Additive. No signature of an existing function changes; no stored row changes. Safe to run twice.
-- Depends:   502, 507, 526, 557.
-- Rollback:  rollback/560_crm-touch-notes.rollback.sql
-- ============================================================

SET LOCAL lock_timeout = '10s';

-- 1. The writer of a switch: 557's body; push_touches may start in the past (switch 4's backfill) ----------------------
-- The one writer of a switch. p_on NULL is refused. p_from: only for a backfill choice (D92), never later than now;
-- push_signals goes back at most 30 days (signals are fresh for 30 days), push_touches as far as the member chooses (560). The same state again with no p_from changes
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
                             OR p_name NOT IN ('push_signals', 'push_pipeline', 'push_touches')) THEN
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
  '557 (D87 to D95), 560: turns one switch of a CRM connection on or off, stamps at, by and from (now, or the backfill start of D92: push_signals at most 30 days back, push_touches any time back), and writes who and when to crm_sync_audit (direction admin). Turning off stops only; nothing is deleted.';

-- 2. The touches of one connection (D62 to D66, D70, D72) -----------------------------------------------------------------
-- source_key: tasks:<task id> for a send; reply:email:<person>:<day> and reply:linkedin:<person>:<day> for a reply (one a
-- person, channel and UTC day: a burst of messages is one line). deal_id: the deal the send names (tasks.deal_id), for the
-- note's second parent (D65). plpgsql on purpose: the tables are read when it runs, not when it is made.
CREATE OR REPLACE FUNCTION public.crm_touch_note_candidates(
  p_organization_id text,
  p_connection_id   uuid,
  p_since           timestamptz
)
RETURNS TABLE (source_key text, contact_id uuid, deal_id uuid, occurred_at timestamptz)
LANGUAGE plpgsql
STABLE
SET search_path = public, pg_temp
AS $$
BEGIN
  IF p_since IS NULL THEN
    RETURN;
  END IF;
  RETURN QUERY
  WITH sent_email AS (
    SELECT 'tasks:' || t.id::text AS source_key, t.contact_id, t.deal_id, t.sent_at AS occurred_at
      FROM public.tasks t
     WHERE t.organization_id = p_organization_id
       AND t.send_status = 'sent_success' AND t.sent_at IS NOT NULL AND t.sent_at >= p_since AND t.sent_at <= now()
       AND t.contact_id IS NOT NULL
       AND COALESCE(t.metadata ->> 'channel', '') <> 'linkedin' AND NOT COALESCE(t.metadata ? 'linkedin_action_type', false)
  ), sent_linkedin AS (
    SELECT 'tasks:' || t.id::text, t.contact_id, t.deal_id, t.completed_at
      FROM public.tasks t
     WHERE t.organization_id = p_organization_id
       AND t.status = 'completed' AND t.completed_at IS NOT NULL AND t.completed_at >= p_since
       AND t.contact_id IS NOT NULL
       AND (t.metadata ->> 'channel' = 'linkedin' OR COALESCE(t.metadata ? 'linkedin_action_type', false))
       AND (NULLIF(t.metadata #>> '{last_dispatch,dispatched_at}', '') IS NOT NULL
            OR NULLIF(t.metadata ->> 'provider_action_id', '') IS NOT NULL
            OR NULLIF(t.metadata ->> 'provider_message_id', '') IS NOT NULL
            OR t.metadata ->> 'li_reaped' = 'sent_before_crash')
  ), reply_email AS (
    SELECT 'reply:email:' || c.id::text || ':' || to_char(c.last_incoming_email_at AT TIME ZONE 'UTC', 'YYYY-MM-DD'),
           c.id, NULL::uuid, c.last_incoming_email_at
      FROM public.contacts c
     WHERE c.organization_id = p_organization_id
       AND c.last_incoming_email_at IS NOT NULL AND c.last_incoming_email_at >= p_since
  ), reply_linkedin AS (
    SELECT DISTINCT ON (th.contact_id, to_char(m.occurred_at AT TIME ZONE 'UTC', 'YYYY-MM-DD'))
           'reply:linkedin:' || th.contact_id::text || ':' || to_char(m.occurred_at AT TIME ZONE 'UTC', 'YYYY-MM-DD'),
           th.contact_id, NULL::uuid, m.occurred_at
      FROM public.linkedin_messages m
      JOIN public.linkedin_threads th ON th.organization_id = p_organization_id AND th.unipile_chat_id = m.unipile_chat_id
     WHERE m.organization_id = p_organization_id AND m.direction = 'inbound'
       AND m.occurred_at IS NOT NULL AND m.occurred_at >= p_since AND th.contact_id IS NOT NULL
     ORDER BY th.contact_id, to_char(m.occurred_at AT TIME ZONE 'UTC', 'YYYY-MM-DD'), m.occurred_at
  ), touches AS (
    SELECT * FROM sent_email
    UNION ALL SELECT * FROM sent_linkedin
    UNION ALL SELECT * FROM reply_email
    UNION ALL SELECT * FROM reply_linkedin
  )
  SELECT x.source_key, x.contact_id, x.deal_id, x.occurred_at
    FROM touches x
   WHERE EXISTS (SELECT 1 FROM public.crm_external_ids l
                  WHERE l.connection_id = p_connection_id AND l.organization_id = p_organization_id
                    AND l.object = 'person' AND l.sellton_id = x.contact_id
                    AND l.remote_deleted_at IS NULL AND l.tombstoned_at IS NULL)
     AND NOT EXISTS (SELECT 1 FROM public.crm_system_notes n
                      WHERE n.connection_id = p_connection_id AND n.kind = 'touch' AND n.object = 'person'
                        AND n.source_key = x.source_key);
END;
$$;

-- 3. The queue (D63, D67): for every open CRM connection of the workspace with push_touches on, one crm_system_notes row
-- and one outbox row per touch, oldest first. At most 500 touch rows wait per connection (the push writes at most a third
-- of a day budget, D68): the rest is read again at the next sweep. p_now only stamps the rows for a test.
CREATE OR REPLACE FUNCTION public.crm_touch_notes_queue(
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
  v_room integer;
  v_rows jsonb;
  v_total integer := 0;
BEGIN
  FOR c IN SELECT * FROM public.crm_connections x
            WHERE x.organization_id = p_organization_id AND x.status <> 'disconnected'
              AND public.crm_provider_is_crm(x.provider) AND public.crm_switch_on(x.settings, 'push_touches')
            ORDER BY x.id LOOP
    v_since := public.crm_switch_from(c.settings, 'push_touches');
    CONTINUE WHEN v_since IS NULL;   -- on only by a stamp: a switch never set is off (D70)
    PERFORM pg_advisory_xact_lock(hashtext('crm_touch_notes:' || c.id::text));
    SELECT 500 - count(*) INTO v_room FROM public.crm_sync_outbox o
     WHERE o.connection_id = c.id AND o.object = 'note' AND o.status IN ('waiting', 'in_flight') AND 'touch' = ANY (o.fields);
    CONTINUE WHEN v_room <= 0;
    WITH pick AS (
      SELECT k.source_key, k.contact_id, k.occurred_at
        FROM public.crm_touch_note_candidates(p_organization_id, c.id, v_since) k
       ORDER BY k.occurred_at, k.source_key
       LIMIT v_room
    ), ins AS (
      INSERT INTO public.crm_system_notes (organization_id, connection_id, kind, object, record_id, source_key, created_at)
      SELECT p_organization_id, c.id, 'touch', 'person', p.contact_id, p.source_key, COALESCE(p_now, now())
        FROM pick p
      ON CONFLICT (connection_id, kind, source_key, object) DO NOTHING
      RETURNING id
    )
    SELECT jsonb_agg(jsonb_build_object('object', 'note', 'sellton_id', ins.id, 'operation', 'create',
                                        'fields', jsonb_build_array('touch')))
      INTO v_rows FROM ins;
    IF v_rows IS NOT NULL THEN
      PERFORM public.crm_outbox_add(p_organization_id, c.id, v_rows);
      v_total := v_total + jsonb_array_length(v_rows);
    END IF;
  END LOOP;
  RETURN v_total;
END;
$$;

COMMENT ON FUNCTION public.crm_touch_notes_queue(text, timestamptz) IS
  '560 (build 5, D62 to D72): queues one note per touch (an email or a LinkedIn invitation or message Sellton sent, a reply) onto the linked CRM person, for each connection whose switch push_touches is on, from the switch''s from time. Never creates a CRM record; never carries a message body.';

-- 4. What one touch note says (D64, D65) --------------------------------------------------------------------------------
-- action: email_sent, linkedin_invitation, linkedin_message, email_reply, linkedin_reply. subject only for an email Sellton
-- sent (the rep's own subject line); step only when the play numbers its emails; sender: the member who sent it, by
-- crm_member_display_name. No body, no reply text, no class (D66). NULL: not a touch note of this workspace, or its source
-- is gone (the push then writes nothing).
CREATE OR REPLACE FUNCTION public.crm_touch_note_source(
  p_organization_id text,
  p_note_id         uuid
) RETURNS jsonb
LANGUAGE plpgsql
STABLE
SECURITY DEFINER
SET search_path = public, pg_temp
AS $$
DECLARE
  n public.crm_system_notes;
  v_key text;
  v_task_id uuid;
  t record;
  v_linkedin boolean;
  v_sender text;
  v_step text;
BEGIN
  SELECT * INTO n FROM public.crm_system_notes s
   WHERE s.id = p_note_id AND s.organization_id = p_organization_id AND s.kind = 'touch';
  IF NOT FOUND THEN
    RETURN NULL;
  END IF;
  v_key := n.source_key;
  IF v_key LIKE 'reply:email:%' THEN
    RETURN jsonb_build_object('action', 'email_reply', 'occurred_at', split_part(v_key, ':', 4));
  ELSIF v_key LIKE 'reply:linkedin:%' THEN
    RETURN jsonb_build_object('action', 'linkedin_reply', 'occurred_at', split_part(v_key, ':', 4));
  ELSIF v_key !~ '^tasks:[0-9a-f]{8}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{12}$' THEN
    RETURN NULL;
  END IF;
  v_task_id := substr(v_key, 7)::uuid;
  SELECT tk.id, tk.subject, tk.metadata, tk.deal_id, tk.sent_at, tk.completed_at, tk.assigned_to_user_id,
         tk.completed_by_user_id
    INTO t FROM public.tasks tk WHERE tk.id = v_task_id AND tk.organization_id = p_organization_id;
  IF NOT FOUND THEN
    RETURN NULL;
  END IF;
  v_linkedin := COALESCE(t.metadata ->> 'channel', '') = 'linkedin' OR COALESCE(t.metadata ? 'linkedin_action_type', false);
  v_sender := public.crm_member_display_name(p_organization_id,
                COALESCE(NULLIF(t.metadata #>> '{last_dispatch,approved_by_user_id}', ''), t.completed_by_user_id,
                         t.assigned_to_user_id));
  v_step := CASE WHEN NOT v_linkedin AND COALESCE(t.metadata ->> 'email_number', '') ~ '^[1-9][0-9]?$'
                 THEN t.metadata ->> 'email_number' END;
  RETURN jsonb_strip_nulls(jsonb_build_object(
    'action', CASE WHEN NOT v_linkedin THEN 'email_sent'
                   WHEN t.metadata ->> 'linkedin_action_type' = 'invitation' THEN 'linkedin_invitation'
                   ELSE 'linkedin_message' END,
    'occurred_at', CASE WHEN v_linkedin THEN t.completed_at ELSE t.sent_at END,
    'subject', CASE WHEN NOT v_linkedin THEN NULLIF(btrim(t.subject), '') END,
    'step', v_step,
    'sender', NULLIF(btrim(v_sender), ''),
    'deal_id', t.deal_id));
END;
$$;

-- 5. The count before the backfill choice of switch 4 -------------------------------------------------------------------
-- p_days NULL: everything. Answers the touches and the people they are on; the app shows the count before the save.
CREATE OR REPLACE FUNCTION public.crm_touch_notes_estimate(
  p_organization_id text,
  p_connection_id   uuid,
  p_days            integer DEFAULT 30
) RETURNS jsonb
LANGUAGE sql
STABLE
SECURITY DEFINER
SET search_path = public, pg_temp
AS $$
  SELECT jsonb_build_object('touches', count(*), 'people', count(DISTINCT k.contact_id))
    FROM public.crm_touch_note_candidates(p_organization_id, p_connection_id,
           CASE WHEN p_days IS NULL THEN '-infinity'::timestamptz
                ELSE now() - make_interval(days => LEAST(GREATEST(p_days, 0), 3650)) END) k
$$;

-- 6. Who may call -------------------------------------------------------------------------------------------------------
REVOKE ALL ON FUNCTION public.crm_set_connection_switch(text, uuid, text, boolean, text, timestamptz) FROM PUBLIC, anon, authenticated;
REVOKE ALL ON FUNCTION public.crm_touch_note_candidates(text, uuid, timestamptz) FROM PUBLIC, anon, authenticated;
REVOKE ALL ON FUNCTION public.crm_touch_notes_queue(text, timestamptz) FROM PUBLIC, anon, authenticated;
REVOKE ALL ON FUNCTION public.crm_touch_note_source(text, uuid) FROM PUBLIC, anon, authenticated;
REVOKE ALL ON FUNCTION public.crm_touch_notes_estimate(text, uuid, integer) FROM PUBLIC, anon, authenticated;
GRANT EXECUTE ON FUNCTION public.crm_set_connection_switch(text, uuid, text, boolean, text, timestamptz) TO service_role;
GRANT EXECUTE ON FUNCTION public.crm_touch_note_candidates(text, uuid, timestamptz) TO service_role;
GRANT EXECUTE ON FUNCTION public.crm_touch_notes_queue(text, timestamptz) TO service_role;
GRANT EXECUTE ON FUNCTION public.crm_touch_note_source(text, uuid) TO service_role;
GRANT EXECUTE ON FUNCTION public.crm_touch_notes_estimate(text, uuid, integer) TO service_role;

-- Verify:
-- select count(*) from public.crm_touch_notes_queue('<org>');   -> 0 while no connection has push_touches on
-- select public.crm_touch_notes_estimate('<org>', '<connection>', 30);
