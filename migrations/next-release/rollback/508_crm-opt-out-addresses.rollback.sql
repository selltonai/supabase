-- Reverses 508: the functions go and 501's, 506's and 507's bodies come back. What was remembered (crm_opt_out_addresses,
-- crm_opt_out_records and the secrets that make it readable to 508) stays: it is what people said, and a drop could not be undone;
-- nothing reads it any more and 508 applied again takes it up. To forget it, drop the three tables by hand.
SET LOCAL lock_timeout = '10s';

CREATE OR REPLACE FUNCTION public.crm_note_opt_out()
RETURNS trigger
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = public, pg_temp
AS $$
BEGIN
  IF current_setting('app.crm_opt_out_carry', true) = 'on' OR NOT EXISTS (
    SELECT 1 FROM public.crm_external_ids m
     WHERE m.organization_id = NEW.organization_id AND m.object = 'person' AND m.sellton_id = NEW.id
       AND (m.merged_into_remote_id IS NOT NULL OR EXISTS (
             SELECT 1 FROM public.crm_external_ids o
              WHERE o.connection_id = m.connection_id AND o.object = 'person' AND o.merged_into_remote_id = m.remote_id))) THEN
    RETURN NULL;
  END IF;
  INSERT INTO public.crm_opt_out_notes (organization_id, contact_id, flag)
  SELECT NEW.organization_id, NEW.id, f.flag
    FROM (VALUES ('do_not_contact', COALESCE(NEW.do_not_contact, false) AND NOT COALESCE(OLD.do_not_contact, false)),
                 ('unsubscribed_at', NEW.unsubscribed_at IS NOT NULL AND OLD.unsubscribed_at IS NULL)) AS f(flag, was_set)
   WHERE f.was_set;
  RETURN NULL;
EXCEPTION WHEN query_canceled OR OTHERS THEN   -- the person's own write stands, whatever becomes of the note
  RAISE WARNING 'crm_note_opt_out: contact % not noted: %', NEW.id, SQLSTATE;
  RETURN NULL;
END;
$$;

CREATE OR REPLACE FUNCTION public.crm_carry_opt_out_note(
  p_id      bigint,
  p_until   timestamptz DEFAULT clock_timestamp() + interval '400 milliseconds',
  p_wait_ms integer DEFAULT 100
)
RETURNS text
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = public, pg_temp
SET lock_timeout = '100ms'
SET app.crm_opt_out_carry = 'on'
AS $$
DECLARE
  v public.crm_opt_out_notes;
  v_contact record;
  v_flags text[];
  v_all uuid[];
  v_want uuid[];
  v_live uuid[];
  v_missed uuid[];
  v_failed uuid[] := '{}'::uuid[];
  v_rest uuid[] := '{}'::uuid[];
  v_one uuid;
  v_wait integer := LEAST(GREATEST(COALESCE(p_wait_ms, 100), 5), 100);
  v_error text;
  v_result text;
BEGIN
  SELECT * INTO v FROM public.crm_opt_out_notes n WHERE n.id = p_id AND n.done_at IS NULL FOR UPDATE SKIP LOCKED;
  IF v.id IS NULL THEN
    RETURN 'not_open';
  END IF;
  SELECT COALESCE(ct.do_not_contact, false) AS stop, ct.unsubscribed_at AS left_at INTO v_contact
    FROM public.contacts ct WHERE ct.id = v.contact_id AND ct.organization_id = v.organization_id;
  IF NOT FOUND THEN
    v_result := 'contact_gone';
  ELSE
    v_all := public.crm_opt_out_group(v.organization_id, v.contact_id, true);
    v_live := public.crm_opt_out_group(v.organization_id, v.contact_id, false);
    -- a look: what was not there at the merge and what no note of this person has brought since
    SELECT COALESCE(array_agg(f.flag), '{}'::text[]) INTO v_flags
      FROM (VALUES ('do_not_contact', v_contact.stop), ('unsubscribed_at', v_contact.left_at IS NOT NULL)) AS f(flag, holds)
     WHERE f.holds AND (f.flag = v.flag OR (v.flag = 'check' AND NOT f.flag = ANY (v.seen) AND NOT EXISTS (
             SELECT 1 FROM public.crm_opt_out_notes n
              WHERE n.contact_id = ANY (v.contact_id || COALESCE(v_all, '{}'::uuid[])) AND n.flag = f.flag AND n.id > v.id)));
    v_want := ARRAY(SELECT u.t FROM unnest(COALESCE(v.targets, v_all)) WITH ORDINALITY u(t, n) WHERE u.t = ANY (v_all)
                     ORDER BY CASE WHEN v.tries > 0 THEN u.n END, u.t);   -- tried before: those that failed are its last
    v_missed := ARRAY(SELECT t FROM unnest(v_want) t WHERE NOT COALESCE(t = ANY (v_live), false));
    IF cardinality(v_flags) = 0 THEN
      v_result := CASE v.flag WHEN 'check' THEN 'nothing' ELSE 'superseded' END;
      v_missed := '{}'::uuid[];
    ELSIF cardinality(v_want) = 0 THEN
      v_result := 'not_merged';
    ELSE
      FOR i IN 1..cardinality(v_want) LOOP
        v_one := v_want[i];
        CONTINUE WHEN v_one = ANY (v_missed);
        BEGIN
          PERFORM set_config('lock_timeout', GREATEST(LEAST(v_wait, ceil(extract(epoch FROM p_until - clock_timestamp()) * 1000)), 5) || 'ms', true);
          UPDATE public.contacts ct
             SET do_not_contact = ct.do_not_contact OR 'do_not_contact' = ANY (v_flags),
                 unsubscribed_at = COALESCE(ct.unsubscribed_at, CASE WHEN 'unsubscribed_at' = ANY (v_flags) THEN v_contact.left_at END),
                 updated_at = now()
           WHERE ct.id = v_one AND ct.organization_id = v.organization_id
             AND (('do_not_contact' = ANY (v_flags) AND ct.do_not_contact IS DISTINCT FROM true)
                  OR ('unsubscribed_at' = ANY (v_flags) AND ct.unsubscribed_at IS NULL));
        EXCEPTION WHEN query_canceled OR OTHERS THEN   -- the others are carried; the note waits for this one
          v_failed := v_failed || v_one;
          v_error := SQLSTATE;
          v_wait := CASE WHEN SQLSTATE = '55P03' THEN 5 ELSE v_wait END;
        END;
        IF clock_timestamp() >= p_until THEN
          v_rest := ARRAY(SELECT t FROM unnest(v_want[i + 1:]) t WHERE NOT t = ANY (v_missed));
          EXIT;
        END IF;
      END LOOP;
      v_result := CASE WHEN cardinality(v_failed || v_rest) > 0 THEN NULL
                       WHEN cardinality(v_missed) = cardinality(v_want) THEN 'disconnected' ELSE 'carried' END;
    END IF;
  END IF;
  UPDATE public.crm_opt_out_notes n
     SET done_at = CASE WHEN v_result IS NOT NULL THEN now() END, result = v_result,
         targets = CASE WHEN v_result IS NULL THEN v_rest || v_failed ELSE n.targets END,
         missed = NULLIF(ARRAY(SELECT DISTINCT t FROM unnest(COALESCE(n.missed, '{}'::uuid[]) || COALESCE(v_missed, '{}'::uuid[])) t),
                         '{}'::uuid[])
   WHERE n.id = v.id;
  IF cardinality(v_failed) > 0 THEN
    PERFORM public.crm_opt_out_note_failed(v.id, v_error);
  END IF;
  RETURN COALESCE(v_result, CASE WHEN cardinality(v_failed) > 0 THEN 'waits' ELSE 'goes_on' END);
END;
$$;

CREATE OR REPLACE FUNCTION public.crm_carry_opt_outs(p_limit integer DEFAULT 100, p_seconds numeric DEFAULT 0.4)
RETURNS integer
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = public, pg_temp
SET lock_timeout = '100ms'
AS $$
DECLARE
  v_until timestamptz;
  v_id bigint := 0;
  v_wait integer := 100;
  v_count integer := 0;
BEGIN
  IF NOT pg_try_advisory_xact_lock(hashtextextended('crm_carry_opt_outs', 0)) THEN
    RETURN 0;
  END IF;
  BEGIN
    DELETE FROM public.crm_opt_out_notes d WHERE d.id IN (
      SELECT n.id FROM public.crm_opt_out_notes n
       WHERE n.done_at < now() - interval '30 days' AND (n.missed IS NULL OR n.done_at < now() - interval '1 year') LIMIT 1000);
  EXCEPTION WHEN query_canceled OR OTHERS THEN   -- the next call tries again
    RAISE WARNING 'crm_carry_opt_outs: the old notes stay: %', SQLSTATE;
  END;
  v_until := clock_timestamp() + make_interval(secs => LEAST(GREATEST(COALESCE(p_seconds, 0.4), 0.01), 0.4));
  FOR i IN 1..LEAST(GREATEST(COALESCE(p_limit, 100), 1), 100) LOOP
    SELECT n.id INTO v_id FROM public.crm_opt_out_notes n
     WHERE n.done_at IS NULL AND n.run_after <= clock_timestamp() AND n.id > v_id ORDER BY n.id LIMIT 1;
    EXIT WHEN v_id IS NULL;
    v_count := v_count + 1;
    BEGIN
      IF public.crm_carry_opt_out_note(v_id, v_until, v_wait) = 'waits' THEN
        v_wait := 5;
      END IF;
    EXCEPTION WHEN query_canceled OR OTHERS THEN
      RAISE WARNING 'crm_carry_opt_outs: note % not carried: %', v_id, SQLSTATE;
      BEGIN
        PERFORM public.crm_opt_out_note_failed(v_id, SQLSTATE);
      EXCEPTION WHEN query_canceled OR OTHERS THEN   -- it stays open and due
        RAISE WARNING 'crm_carry_opt_outs: note % not put back: %', v_id, SQLSTATE;
      END;
    END;
    EXIT WHEN clock_timestamp() >= v_until;
  END LOOP;
  RETURN v_count;
END;
$$;

CREATE OR REPLACE FUNCTION public.crm_reopen_opt_out_notes()
RETURNS trigger
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = public, pg_temp
AS $$
BEGIN
  UPDATE public.crm_opt_out_notes n
     SET done_at = CASE WHEN o.still THEN NULL ELSE n.done_at END, result = CASE WHEN o.still THEN NULL ELSE 'superseded' END,
         tries = 0, run_after = now(), targets = n.missed, missed = NULL
    FROM (SELECT w.id, COALESCE(CASE w.flag WHEN 'do_not_contact' THEN ct.do_not_contact
                                            WHEN 'unsubscribed_at' THEN ct.unsubscribed_at IS NOT NULL ELSE true END, false) AS still
            FROM public.crm_opt_out_notes w
            LEFT JOIN public.contacts ct ON ct.id = w.contact_id AND ct.organization_id = w.organization_id
           WHERE w.organization_id = NEW.organization_id AND w.missed IS NOT NULL AND w.done_at IS NOT NULL) o
   WHERE n.id = o.id;
  RETURN NULL;
EXCEPTION WHEN OTHERS THEN   -- the sign-in stands
  RAISE WARNING 'crm_reopen_opt_out_notes: %: %', NEW.id, SQLSTATE;
  RETURN NULL;
END;
$$;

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
                          AND o.status IN ('waiting', 'in_flight', 'failed'))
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

CREATE OR REPLACE FUNCTION public.crm_connection_admin_keys()
RETURNS text[]
LANGUAGE sql
IMMUTABLE
AS $$ SELECT ARRAY['pull_filter_remote_id', 'pull_pipeline_remote_ids', 'push_pipeline_id', 'watch_signals']::text[] $$;

DROP TRIGGER IF EXISTS trg_crm_reopen_opt_out_notes ON public.crm_connections;
CREATE TRIGGER trg_crm_reopen_opt_out_notes
  AFTER UPDATE OF status ON public.crm_connections
  FOR EACH ROW
  WHEN (OLD.status = 'disconnected' AND NEW.status <> 'disconnected')
  EXECUTE FUNCTION public.crm_reopen_opt_out_notes();

REVOKE ALL ON FUNCTION public.crm_reopen_opt_out_notes() FROM PUBLIC, anon, authenticated;
GRANT EXECUTE ON FUNCTION public.crm_reopen_opt_out_notes() TO service_role;

DROP FUNCTION IF EXISTS public.crm_look_for_opt_outs(timestamptz);
DROP FUNCTION IF EXISTS public.crm_take_opt_outs(text, uuid, jsonb, text[], text[], text);
DROP FUNCTION IF EXISTS public.crm_opt_out_erase_address(text, text);
DROP FUNCTION IF EXISTS public.crm_opt_out_erase_workspace(text);
DROP FUNCTION IF EXISTS public.crm_opt_out_hash(bytea, text, text);
DROP FUNCTION IF EXISTS public.crm_opt_out_address(text);
DROP FUNCTION IF EXISTS public.crm_opt_out_secret(text);
DELETE FROM public.crm_sync_issues WHERE object = 'connection';
ALTER TABLE public.crm_sync_issues DROP CONSTRAINT IF EXISTS crm_sync_issues_object_check;
ALTER TABLE public.crm_sync_issues ADD CONSTRAINT crm_sync_issues_object_check CHECK (object IN (
  'user', 'company', 'person', 'pipeline', 'stage', 'offer', 'deal', 'deal_line', 'note', 'activity', 'label', 'close_reason'));
ALTER TABLE public.crm_opt_out_notes DROP COLUMN IF EXISTS left_at, DROP COLUMN IF EXISTS reached;

NOTIFY pgrst, 'reload schema';
