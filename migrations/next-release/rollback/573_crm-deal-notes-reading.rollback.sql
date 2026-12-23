-- ============================================================
-- Rollback: 573_crm-deal-notes-reading
-- Order:    first CRM_NOTES_READING_ENABLED=0 on the Modal server, then the Modal release before the notes, then this file. The Modal of
--           the notes asks these tables and functions; without them it takes every deal for unread and writes no follow-up. Forward it
--           is the other way round: 573 before Modal.
-- Drops the readings and the lines (the notes themselves stay), and puts back 535's add_crm_deal_note, 511's crm_sync_timeline and
-- 477's counter kinds. Texts already longer than the old limits stay as they are. Jobs and counters of the reading are deleted.
-- ============================================================

SET LOCAL lock_timeout = '10s';

DO $$
DECLARE
  t text;
BEGIN
  FOREACH t IN ARRAY ARRAY['deal_activities', 'contact_notes', 'contact_activities', 'company_activities', 'deal_files', 'deal_people'] LOOP
    EXECUTE format('DROP TRIGGER IF EXISTS trg_crm_note_sources_insert ON public.%I', t);
    EXECUTE format('DROP TRIGGER IF EXISTS trg_crm_note_sources_update ON public.%I', t);
    EXECUTE format('DROP TRIGGER IF EXISTS trg_crm_note_sources_delete ON public.%I', t);
  END LOOP;
END;
$$;
DROP TRIGGER IF EXISTS trg_crm_note_deal_reopened ON public.deals;

DROP FUNCTION IF EXISTS public.crm_last_contact(text, uuid[]);
DROP FUNCTION IF EXISTS public.crm_set_note_line_task(text, uuid, uuid);
DROP FUNCTION IF EXISTS public.crm_edit_deal_note_line(text, uuid, uuid, text, text, text, date, boolean);
DROP FUNCTION IF EXISTS public.crm_fail_note_reading(text, uuid, text);
DROP FUNCTION IF EXISTS public.crm_save_note_reading(text, uuid, timestamptz, jsonb, jsonb);
DROP FUNCTION IF EXISTS public.crm_note_lines_seen(uuid);
DROP FUNCTION IF EXISTS public.crm_note_source_there(uuid, text, uuid);
DROP FUNCTION IF EXISTS public.crm_claim_note_readings(text, timestamptz, integer);
DROP FUNCTION IF EXISTS public.crm_due_note_readings(timestamptz, integer);
DROP FUNCTION IF EXISTS public.crm_note_deal_reopened();
DROP FUNCTION IF EXISTS public.crm_note_sources_changed();
DROP FUNCTION IF EXISTS public.crm_note_row_changed();
DROP FUNCTION IF EXISTS public.crm_deal_notes_newest(uuid[]);
DROP FUNCTION IF EXISTS public.crm_mark_note_page(uuid, text, jsonb, jsonb);
DROP FUNCTION IF EXISTS public.crm_note_page(uuid, text, jsonb);
DROP FUNCTION IF EXISTS public.crm_mark_note_readings(uuid[], timestamptz[]);
DROP FUNCTION IF EXISTS public.crm_note_readable(jsonb);
DROP TABLE IF EXISTS public.deal_note_lines;
DROP TABLE IF EXISTS public.deal_note_readings;

-- 535
CREATE OR REPLACE FUNCTION public.add_crm_deal_note(
  p_deal_id UUID,
  p_organization_id TEXT,
  p_actor_user_id TEXT,
  p_content TEXT,
  p_contact_id UUID DEFAULT NULL
)
RETURNS public.deal_activities
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = public, pg_temp
AS $$
DECLARE
  v_primary_contact_id UUID;
  v_contact_note_id UUID;
  v_activity public.deal_activities;
BEGIN
  IF NULLIF(BTRIM(p_content), '') IS NULL OR LENGTH(BTRIM(p_content)) > 5000 THEN
    RAISE EXCEPTION 'Deal note must contain between 1 and 5000 characters'
      USING ERRCODE = '22023';
  END IF;

  SELECT d.primary_contact_id
  INTO v_primary_contact_id
  FROM public.deals d
  WHERE d.id = p_deal_id
    AND d.organization_id = p_organization_id
  FOR UPDATE;

  IF NOT FOUND THEN
    RAISE EXCEPTION 'Deal not found' USING ERRCODE = 'P0002';
  END IF;

  IF p_actor_user_id IS NOT NULL AND NOT EXISTS (
    SELECT 1
    FROM public.user_organizations uo
    WHERE uo.organization_id = p_organization_id
      AND uo.user_id = p_actor_user_id
  ) THEN
    RAISE EXCEPTION 'Deal actor is not an organization member'
      USING ERRCODE = '23514';
  END IF;

  -- E5: the named person must be on the deal (a person who left may still be written about)
  IF p_contact_id IS NOT NULL AND NOT (
       p_contact_id = v_primary_contact_id
       OR EXISTS (SELECT 1 FROM public.deal_people dp WHERE dp.deal_id = p_deal_id AND dp.contact_id = p_contact_id)) THEN
    RAISE EXCEPTION 'The note''s person is not on the deal'
      USING ERRCODE = '22023', DETAIL = 'contact_not_on_deal';
  END IF;

  -- E5: copied onto the named person only; with no person nothing is copied onto the main person
  IF p_contact_id IS NOT NULL THEN
    INSERT INTO public.contact_notes (
      contact_id, organization_id, user_id, content, note_type, is_pinned
    ) VALUES (
      p_contact_id, p_organization_id, p_actor_user_id,
      BTRIM(p_content), 'deal', FALSE
    )
    RETURNING id INTO v_contact_note_id;
  END IF;

  INSERT INTO public.deal_activities (
    deal_id, organization_id, activity_type, actor, actor_user_id, contact_id,
    title, metadata, bumps_last_activity
  ) VALUES (
    p_deal_id, p_organization_id, 'note', 'user', p_actor_user_id,
    p_contact_id, 'Note added',
    JSONB_STRIP_NULLS(JSONB_BUILD_OBJECT('content', BTRIM(p_content), 'contact_note_id', v_contact_note_id,
                                         'contact_id', p_contact_id)),
    FALSE
  )
  RETURNING * INTO v_activity;

  RETURN v_activity;
END;
$$;

-- 511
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

DELETE FROM public.crm_jobs WHERE kind = 'deal_notes_reading';
DO $$
DECLARE
  v_kinds text[];
BEGIN
  SELECT array_agg(m.t[1] ORDER BY m.n) INTO v_kinds
    FROM pg_constraint c, regexp_matches(pg_get_constraintdef(c.oid), '''([a-z_0-9]+)''', 'g') WITH ORDINALITY AS m(t, n)
   WHERE c.conrelid = 'public.crm_jobs'::regclass AND c.conname = 'crm_jobs_kind_check'
     AND m.t[1] <> 'deal_notes_reading';
  ALTER TABLE public.crm_jobs DROP CONSTRAINT crm_jobs_kind_check;
  EXECUTE format('ALTER TABLE public.crm_jobs ADD CONSTRAINT crm_jobs_kind_check CHECK (kind IN (%s))',
                 (SELECT string_agg(quote_literal(t), ', ' ORDER BY n) FROM unnest(v_kinds) WITH ORDINALITY AS u(t, n)));
END;
$$;

DELETE FROM public.crm_usage_counters WHERE kind = 'notes_reading';
ALTER TABLE public.crm_usage_counters DROP CONSTRAINT IF EXISTS crm_usage_counters_kind_check;
ALTER TABLE public.crm_usage_counters ADD CONSTRAINT crm_usage_counters_kind_check
  CHECK (kind IN ('followup_draft', 'record_summary', 'export_hour'));

-- 477
CREATE OR REPLACE FUNCTION public.crm_usage_window(p_kind TEXT, p_at TIMESTAMPTZ)
RETURNS TIMESTAMPTZ
LANGUAGE plpgsql
IMMUTABLE
SET search_path = public, pg_temp
AS $$
BEGIN
  IF p_at IS NULL THEN
    RAISE EXCEPTION 'p_at is required' USING ERRCODE = '22023', DETAIL = 'input_invalid', HINT = '{"field": "p_at"}';
  END IF;
  IF p_kind IN ('followup_draft', 'record_summary') THEN
    RETURN DATE_TRUNC('day', p_at AT TIME ZONE 'UTC') AT TIME ZONE 'UTC';
  ELSIF p_kind = 'export_hour' THEN
    RETURN DATE_TRUNC('hour', p_at AT TIME ZONE 'UTC') AT TIME ZONE 'UTC';
  END IF;
  RAISE EXCEPTION 'Unknown usage kind %', p_kind USING ERRCODE = '22023', DETAIL = 'input_invalid', HINT = '{"field": "p_kind"}';
END;
$$;
