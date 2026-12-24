-- ============================================================
-- Migration: 573_crm-deal-notes-reading
-- Date:      2026-12-23
-- Purpose:   CONTRACT_CRM_DEAL_NOTES_2026_12_23.md section 1 (PLAN_CRM_NOTES_TO_NURTURE_2026_12_23.md, N1 to N24): the notes of a
--            deal are read once by a model into short lines, each with its source.
--              1. deal_note_readings: one row per deal with anything to read; dirty_at says it is to be read (again).
--              2. deal_note_lines: the lines, with the quote and the source they stand on.
--              3. Triggers that mark a deal: a note of the deal, of its people or its company (typed or from a CRM), a file of the
--                 kind notes, a person who joins or leaves the deal, a reopened deal. Only open deals, ordered by deal id. A CRM
--                 activity that is open there is not read (contract section 2), so it marks nothing until it is done.
--                 A source that is deleted takes its lines with it in the same step (a CRM record that turned private there leaves
--                 no word here, 511); lines_gone keeps for the next save that the lines changed.
--              4. The functions of the reading, of the owner's corrections and of the last CRM contact (service role only).
--              5. add_crm_deal_note takes 100,000 characters (535: 5,000); crm_sync_timeline keeps 100,000 of a text (511: 20,000).
--              6. crm_jobs kind deal_notes_reading; usage kind notes_reading, counted per UTC day.
--              7. The open deals that have notes today are marked, read when their next follow-up is due.
-- Projects:  selltonai-database/supabase (owner); selltonai-modal crm_core/deal_notes.py and the follow-up writer; selltonai (the
--            deal's "What we know").
-- Contract:  Additive, but for the longer texts of 5. The signatures of the replaced functions are unchanged.
-- Depends:   350, 367, 459, 477, 480, 486, 511, 535, 540.
-- Order:     this first, then selltonai-modal, then selltonai. Back: see the rollback file.
-- Rollback:  rollback/573_crm-deal-notes-reading.rollback.sql
-- ============================================================

SET LOCAL lock_timeout = '10s';

-- 1. The two tables ----------------------------------------------------------------------------------------------------------
-- organization_id has no foreign key: a trigger may write a row while the workspace itself is being deleted, and a refused key
-- would then stop that delete. The rows go with their deal, and the deal goes with its workspace.
CREATE TABLE IF NOT EXISTS public.deal_note_readings (
  deal_id          uuid PRIMARY KEY REFERENCES public.deals(id) ON DELETE CASCADE,
  organization_id  text NOT NULL,
  dirty_at         timestamptz,
  read_after       timestamptz,
  read_at          timestamptz,
  model            text,
  sources_read     integer,
  sources_left_out integer,
  attempts         integer NOT NULL DEFAULT 0,
  error_code       text,
  lines_gone       boolean NOT NULL DEFAULT false,
  updated_at       timestamptz NOT NULL DEFAULT now()
) WITH (fillfactor = 70);   -- an import marks the same deals again and again: dirty_at stands in no index, so that it is changed in place
CREATE INDEX IF NOT EXISTS idx_deal_note_readings_due
  ON public.deal_note_readings (read_after) WHERE read_after IS NOT NULL;
CREATE INDEX IF NOT EXISTS idx_deal_note_readings_org ON public.deal_note_readings (organization_id);

CREATE TABLE IF NOT EXISTS public.deal_note_lines (
  id                 uuid PRIMARY KEY DEFAULT gen_random_uuid(),
  deal_id            uuid NOT NULL REFERENCES public.deals(id) ON DELETE CASCADE,
  organization_id    text NOT NULL,
  line_key           text NOT NULL,
  kind               text NOT NULL,
  text               text NOT NULL,
  quote              text NOT NULL,
  source_kind        text NOT NULL,
  source_id          uuid NOT NULL,
  source_at          timestamptz NOT NULL,
  source_author      text,
  about_contact_id   uuid REFERENCES public.contacts(id) ON DELETE SET NULL,
  said_by            text NOT NULL,
  said_by_contact_id uuid REFERENCES public.contacts(id) ON DELETE SET NULL,
  due_on             date,
  channel            text,
  stops_writing      boolean NOT NULL DEFAULT false,
  stopped_before     boolean NOT NULL DEFAULT false,
  answers_question   boolean NOT NULL DEFAULT false,
  state              text NOT NULL DEFAULT 'active',
  edited_by          text,
  edited_at          timestamptz,
  task_id            uuid,
  created_at         timestamptz NOT NULL DEFAULT now(),
  updated_at         timestamptz NOT NULL DEFAULT now(),
  CONSTRAINT deal_note_lines_deal_key UNIQUE (deal_id, line_key),
  CONSTRAINT deal_note_lines_kind_check CHECK (kind IN (
    'fact', 'our_step', 'their_step', 'our_promise', 'their_promise', 'timing', 'internal')),
  CONSTRAINT deal_note_lines_text_check CHECK (length(text) BETWEEN 1 AND 400),
  CONSTRAINT deal_note_lines_quote_check CHECK (length(quote) BETWEEN 1 AND 600),
  CONSTRAINT deal_note_lines_source_check CHECK (source_kind IN (
    'deal_note', 'person_note', 'crm_person_note', 'company_note', 'deal_file')),
  CONSTRAINT deal_note_lines_said_by_check CHECK (said_by IN ('us', 'contact', 'other')),
  CONSTRAINT deal_note_lines_channel_check CHECK (
    channel IS NULL OR (kind = 'our_step' AND channel IN ('email', 'linkedin', 'call', 'none'))),
  CONSTRAINT deal_note_lines_stops_writing_check CHECK (NOT stops_writing OR (kind = 'timing' AND due_on IS NULL)),
  CONSTRAINT deal_note_lines_answers_question_check CHECK (NOT answers_question OR kind = 'our_step'),
  CONSTRAINT deal_note_lines_state_check CHECK (state IN ('active', 'edited', 'removed', 'done'))
);
CREATE INDEX IF NOT EXISTS idx_deal_note_lines_source ON public.deal_note_lines (source_id);
CREATE INDEX IF NOT EXISTS idx_deal_note_lines_org_deal ON public.deal_note_lines (organization_id, deal_id);
CREATE INDEX IF NOT EXISTS idx_deal_note_lines_task ON public.deal_note_lines (task_id) WHERE task_id IS NOT NULL;
CREATE INDEX IF NOT EXISTS idx_deal_note_lines_about_contact_id_fk
  ON public.deal_note_lines (about_contact_id) WHERE about_contact_id IS NOT NULL;
CREATE INDEX IF NOT EXISTS idx_deal_note_lines_said_by_contact_id_fk
  ON public.deal_note_lines (said_by_contact_id) WHERE said_by_contact_id IS NOT NULL;

COMMENT ON TABLE public.deal_note_readings IS
  '573: one row per deal with notes to read. dirty_at set = to be read (again), read_after NULL then = when its next follow-up is due; written by the triggers and the functions of 573 only.';
COMMENT ON TABLE public.deal_note_lines IS
  '573: what the notes of a deal say, one short line each, with the quote and the source it stands on. internal is never said to a customer.';
COMMENT ON COLUMN public.deal_note_readings.lines_gone IS
  'Lines were deleted with their source since the last reading; the next save answers changed.';
COMMENT ON COLUMN public.deal_note_lines.stops_writing IS
  'A timing line without a day: this person wants no more messages, or is no longer the one to talk to for the deal. A day set on it takes it off, and taking the day off again brings it back.';
COMMENT ON COLUMN public.deal_note_lines.stopped_before IS
  'The owner set a day on a line that stopped the writing; written by crm_edit_deal_note_line only.';
COMMENT ON COLUMN public.deal_note_lines.answers_question IS
  'A step of ours that gives them an answer they asked for; its draft must not invent the answer.';
COMMENT ON COLUMN public.deal_note_lines.line_key IS
  'The line''s name inside its deal; the reading keeps it when it finds the same line again.';

DO $$
DECLARE
  t text;
BEGIN
  FOREACH t IN ARRAY ARRAY['deal_note_readings', 'deal_note_lines'] LOOP
    EXECUTE format('ALTER TABLE public.%I ENABLE ROW LEVEL SECURITY', t);
    EXECUTE format('REVOKE ALL ON TABLE public.%I FROM PUBLIC, anon, authenticated', t);
    EXECUTE format('GRANT ALL ON TABLE public.%I TO service_role', t);
  END LOOP;
END;
$$;

-- 2. What marks a deal -------------------------------------------------------------------------------------------------------
-- A row of a timeline that may be read: not a CRM activity that is still open there.
CREATE OR REPLACE FUNCTION public.crm_note_readable(p_metadata jsonb)
RETURNS boolean
LANGUAGE sql
IMMUTABLE
AS $$ SELECT p_metadata->>'crm_object' IS DISTINCT FROM 'activity' OR COALESCE(p_metadata->>'done', '') = 'true' $$;

-- The deals p_deal_ids[i] have something new, dated p_dates[i]. Within 2 days: read 10 minutes from now, so a burst of notes is
-- read once; older (an import): when the next follow-up is due. A typed note that somebody
-- changes is dated now, however old it is. A deal marked in this transaction already is left as it is.
CREATE OR REPLACE FUNCTION public.crm_mark_note_readings(
  p_deal_ids uuid[],
  p_dates    timestamptz[]
) RETURNS void
LANGUAGE sql
SECURITY DEFINER
SET search_path = public, pg_temp
AS $$
  INSERT INTO public.deal_note_readings AS r (deal_id, organization_id, dirty_at, read_after, attempts, updated_at)
  SELECT d.id, d.organization_id, now(),
         CASE WHEN bool_or(u.at > now() - interval '2 days') THEN now() + interval '10 minutes' END, 0, now()
    FROM unnest(p_deal_ids, p_dates) AS u(deal_id, at)
    JOIN public.deals d ON d.id = u.deal_id AND d.closed_at IS NULL
   GROUP BY d.id, d.organization_id
   ORDER BY d.id
  ON CONFLICT (deal_id) DO UPDATE
     SET dirty_at = EXCLUDED.dirty_at,
         read_after = COALESCE(EXCLUDED.read_after, CASE WHEN r.dirty_at IS NOT NULL THEN r.read_after END),
         attempts = 0, error_code = NULL, updated_at = now()
   WHERE r.dirty_at IS DISTINCT FROM EXCLUDED.dirty_at
      OR (EXCLUDED.read_after IS NOT NULL AND r.read_after IS DISTINCT FROM EXCLUDED.read_after);
$$;

-- The newest thing to read of each deal, NULL when there is nothing.
CREATE OR REPLACE FUNCTION public.crm_deal_notes_newest(p_deal_ids uuid[])
RETURNS TABLE (deal_id uuid, newest timestamptz)
LANGUAGE sql
STABLE
SECURITY DEFINER
SET search_path = public, pg_temp
AS $$
  SELECT d.id, GREATEST(
      (SELECT max(a.created_at) FROM public.deal_activities a
        WHERE a.deal_id = d.id AND a.activity_type = 'note' AND public.crm_note_readable(a.metadata)),
      (SELECT max(f.created_at) FROM public.deal_files f WHERE f.deal_id = d.id AND f.kind = 'notes' AND f.text_status = 'read'),
      (SELECT max(c.created_at) FROM public.company_activities c
        WHERE c.company_id = d.company_id AND c.organization_id = d.organization_id AND c.activity_type::text = 'note_added'
          AND public.crm_note_readable(c.metadata)),
      p.newest)
    FROM public.deals d
    LEFT JOIN LATERAL (
      SELECT max(GREATEST(
               (SELECT max(n.created_at) FROM public.contact_notes n
                 WHERE n.contact_id = w.contact_id AND n.organization_id = d.organization_id AND n.note_type IS DISTINCT FROM 'deal'),
               (SELECT max(a.occurred_at) FROM public.contact_activities a
                 WHERE a.contact_id = w.contact_id AND a.organization_id = d.organization_id AND a.activity_type::text = 'note'
                   AND a.metadata->>'source' = 'crm_connect' AND public.crm_note_readable(a.metadata)))) AS newest
        FROM (SELECT d.primary_contact_id AS contact_id WHERE d.primary_contact_id IS NOT NULL
              UNION SELECT dp.contact_id FROM public.deal_people dp WHERE dp.deal_id = d.id) w
    ) p ON true
   WHERE d.id = ANY (p_deal_ids)
$$;

-- One function for the five tables a note stands in and for deal_people. Its own faults are a warning, never the end of the save;
-- only a deadlock over rows a CRM sync writes is given back to it, because the sync runs the page again (jobs.py in_the_way).
CREATE OR REPLACE FUNCTION public.crm_note_sources_changed()
RETURNS trigger
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = public, pg_temp
AS $$
DECLARE
  v_deals  uuid[];          -- deals known by the row itself
  v_people uuid[];          -- else the people or the companies of the rows
  v_firms  uuid[];
  v_dates  timestamptz[];
  v_gone   uuid[];
  v_crm    boolean := false;
  v_state  text;
BEGIN
  IF TG_TABLE_NAME = 'deal_activities' THEN       -- these three: deletes only, the rest is crm_note_row_changed
    SELECT array_agg(o.deal_id), array_agg(o.created_at), array_agg(o.id), bool_or(o.metadata->>'source' = 'crm_connect')
      INTO v_deals, v_dates, v_gone, v_crm FROM old_rows o WHERE o.activity_type = 'note';
  ELSIF TG_TABLE_NAME = 'contact_activities' THEN
    SELECT array_agg(o.contact_id), array_agg(o.occurred_at), array_agg(o.id) INTO v_people, v_dates, v_gone FROM old_rows o
     WHERE o.activity_type::text = 'note' AND o.metadata->>'source' = 'crm_connect';
    v_crm := true;
  ELSIF TG_TABLE_NAME = 'company_activities' THEN
    SELECT array_agg(o.company_id), array_agg(o.created_at), array_agg(o.id), bool_or(o.metadata->>'source' = 'crm_connect')
      INTO v_firms, v_dates, v_gone, v_crm FROM old_rows o WHERE o.activity_type::text = 'note_added';
  ELSIF TG_TABLE_NAME = 'contact_notes' THEN      -- note_type deal: the copy of a deal's note or a task's instruction, never read here
    IF TG_OP = 'INSERT' THEN
      SELECT array_agg(n.contact_id), array_agg(n.created_at) INTO v_people, v_dates FROM new_rows n
       WHERE n.note_type IS DISTINCT FROM 'deal';
    ELSIF TG_OP = 'DELETE' THEN
      SELECT array_agg(o.contact_id), array_agg(o.created_at), array_agg(o.id) INTO v_people, v_dates, v_gone FROM old_rows o
       WHERE o.note_type IS DISTINCT FROM 'deal';
    ELSE
      SELECT array_agg(x.contact_id), array_agg(CASE WHEN n.content IS DISTINCT FROM o.content THEN now() ELSE n.created_at END)
        INTO v_people, v_dates
        FROM new_rows n JOIN old_rows o ON o.id = n.id CROSS JOIN LATERAL (VALUES (n.contact_id), (o.contact_id)) x(contact_id)
       WHERE (n.content IS DISTINCT FROM o.content OR n.contact_id <> o.contact_id) AND n.note_type IS DISTINCT FROM 'deal';
    END IF;
  ELSIF TG_TABLE_NAME = 'deal_files' THEN
    IF TG_OP = 'INSERT' THEN
      SELECT array_agg(n.deal_id), array_agg(n.created_at) INTO v_deals, v_dates
        FROM new_rows n WHERE n.kind = 'notes' AND n.text_status = 'read';
    ELSIF TG_OP = 'DELETE' THEN
      SELECT array_agg(o.deal_id), array_agg(o.created_at), array_agg(o.id) INTO v_deals, v_dates, v_gone
        FROM old_rows o WHERE o.kind = 'notes';
    ELSE
      SELECT array_agg(n.deal_id), array_agg(n.created_at), array_agg(n.id) FILTER (WHERE n.kind <> 'notes')
        INTO v_deals, v_dates, v_gone
        FROM new_rows n JOIN old_rows o ON o.id = n.id
       WHERE (n.kind = 'notes' AND n.text_status = 'read'
              AND (o.kind <> 'notes' OR o.text_status <> 'read' OR n.read_at IS DISTINCT FROM o.read_at))
          OR (o.kind = 'notes' AND n.kind <> 'notes');
    END IF;
  ELSIF TG_TABLE_NAME = 'deal_people' THEN
    IF TG_OP = 'INSERT' THEN
      SELECT array_agg(DISTINCT n.deal_id) INTO v_deals FROM new_rows n;
    ELSE
      SELECT array_agg(DISTINCT o.deal_id) INTO v_deals FROM old_rows o;
    END IF;
  END IF;
  IF v_deals IS NULL AND v_people IS NULL AND v_firms IS NULL THEN
    RETURN NULL;
  END IF;

  BEGIN
    IF v_gone IS NOT NULL THEN
      -- the lines go with their source at once, also those of a closed deal
      WITH dropped AS (
        DELETE FROM public.deal_note_lines l WHERE l.source_id = ANY (v_gone) RETURNING l.deal_id
      ), held AS (
        SELECT r.deal_id FROM public.deal_note_readings r WHERE r.deal_id IN (SELECT x.deal_id FROM dropped x)
         ORDER BY r.deal_id FOR UPDATE
      )
      UPDATE public.deal_note_readings r SET lines_gone = true, updated_at = now() FROM held h WHERE r.deal_id = h.deal_id;
    END IF;
    IF TG_TABLE_NAME = 'deal_people' THEN
      SELECT array_agg(w.deal_id), array_agg(w.newest) INTO v_deals, v_dates FROM public.crm_deal_notes_newest(v_deals) w
       WHERE w.newest IS NOT NULL OR EXISTS (SELECT 1 FROM public.deal_note_lines l WHERE l.deal_id = w.deal_id);
    ELSIF v_people IS NOT NULL THEN
      SELECT array_agg(q.deal_id), array_agg(u.at) INTO v_deals, v_dates
        FROM unnest(v_people, v_dates) u(contact_id, at)
        CROSS JOIN LATERAL (
          SELECT dp.deal_id FROM public.deal_people dp WHERE dp.contact_id = u.contact_id
          UNION SELECT d.id FROM public.deals d WHERE d.primary_contact_id = u.contact_id) q;
    ELSIF v_firms IS NOT NULL THEN
      SELECT array_agg(d.id), array_agg(u.at) INTO v_deals, v_dates
        FROM unnest(v_firms, v_dates) u(company_id, at)
        JOIN public.deals d ON d.company_id = u.company_id AND d.closed_at IS NULL;
    END IF;
    IF v_deals IS NOT NULL THEN
      PERFORM public.crm_mark_note_readings(v_deals, v_dates);
    END IF;
  EXCEPTION WHEN OTHERS THEN
    GET STACKED DIAGNOSTICS v_state = RETURNED_SQLSTATE;
    IF v_state IN ('40P01', '40001') AND COALESCE(v_crm, false) THEN
      RAISE;
    END IF;
    RAISE WARNING '573: marking the notes of % failed (%)', TG_TABLE_NAME, v_state;
  END;
  RETURN NULL;
END;
$$;

-- A note written or changed on one of the three timelines. Per row and with a condition, so that the many rows there that are no note,
-- and the pages of a sync, cost nothing.
CREATE OR REPLACE FUNCTION public.crm_note_row_changed()
RETURNS trigger
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = public, pg_temp
AS $$
DECLARE
  n jsonb := to_jsonb(NEW);
  o jsonb := CASE WHEN TG_OP = 'UPDATE' THEN to_jsonb(OLD) END;
  v_parent text := CASE TG_TABLE_NAME WHEN 'deal_activities' THEN 'deal_id' WHEN 'contact_activities' THEN 'contact_id' ELSE 'company_id' END;
  v_at timestamptz := (CASE TG_TABLE_NAME WHEN 'contact_activities' THEN n->>'occurred_at' ELSE n->>'created_at' END)::timestamptz;
  v_parents uuid[];
  v_deals uuid[];
  v_state text;
BEGIN
  IF o IS NULL THEN
    IF NOT public.crm_note_readable(NEW.metadata) THEN
      RETURN NULL;
    END IF;
  ELSIF (CASE TG_TABLE_NAME WHEN 'deal_activities' THEN n->'metadata'->>'content' IS NOT DISTINCT FROM o->'metadata'->>'content'
                                                      AND n->'contact_id' IS NOT DISTINCT FROM o->'contact_id'
                           ELSE n->'description' IS NOT DISTINCT FROM o->'description' END)   -- in brackets: plpgsql ends at the first THEN
        AND n->v_parent IS NOT DISTINCT FROM o->v_parent
        AND public.crm_note_readable(NEW.metadata) = public.crm_note_readable(OLD.metadata) THEN
    RETURN NULL;
  ELSIF n->'metadata'->>'source' IS DISTINCT FROM 'crm_connect' THEN   -- typed here, changed by somebody now
    v_at := now();
  END IF;
  v_parents := ARRAY[(n->>v_parent)::uuid, (o->>v_parent)::uuid];
  IF TG_TABLE_NAME = 'deal_activities' THEN
    v_deals := v_parents;
  ELSIF TG_TABLE_NAME = 'contact_activities' THEN
    v_deals := ARRAY(SELECT dp.deal_id FROM public.deal_people dp WHERE dp.contact_id = ANY (v_parents)
                     UNION SELECT d.id FROM public.deals d WHERE d.primary_contact_id = ANY (v_parents));
  ELSE
    v_deals := ARRAY(SELECT d.id FROM public.deals d WHERE d.company_id = ANY (v_parents) AND d.closed_at IS NULL);
  END IF;
  PERFORM public.crm_mark_note_readings(v_deals, array_fill(v_at, ARRAY[GREATEST(cardinality(v_deals), 1)]));
  RETURN NULL;
EXCEPTION WHEN OTHERS THEN
  GET STACKED DIAGNOSTICS v_state = RETURNED_SQLSTATE;
  IF v_state IN ('40P01', '40001') AND n->'metadata'->>'source' = 'crm_connect' THEN
    RAISE;
  END IF;
  RAISE WARNING '573: marking the notes of % failed (%)', TG_TABLE_NAME, v_state;
  RETURN NULL;
END;
$$;

-- crm_sync_timeline writes a page of 500 records row by row; the insert and update triggers are switched off for it (their WHEN, below),
-- and the page is compared as a whole: what it showed before (this function), and what it shows after (crm_mark_note_page).
CREATE OR REPLACE FUNCTION public.crm_note_page(p_connection_id uuid, p_object text, p_rows jsonb)
RETURNS TABLE (id uuid, place text, parent uuid, at timestamptz, words text)
LANGUAGE sql
STABLE
SECURITY DEFINER
SET search_path = public, pg_temp
AS $$
  WITH keys AS MATERIALIZED (   -- a record never seen shows nothing
    SELECT DISTINCT e->>'key' AS k FROM jsonb_array_elements(p_rows) e
      JOIN public.crm_timeline_items i ON i.connection_id = p_connection_id AND i.object = p_object AND i.remote_id = e->>'key'
  )
  SELECT a.id, 'deal', a.deal_id, a.created_at, md5(a.metadata->>'content')
    FROM keys JOIN public.deal_activities a ON a.id = public.crm_timeline_id(p_connection_id, p_object, keys.k, 'deal')
   WHERE public.crm_note_readable(a.metadata)
  UNION ALL
  SELECT a.id, 'person', a.contact_id, a.occurred_at, md5(a.description)
    FROM keys JOIN public.contact_activities a ON a.id = public.crm_timeline_id(p_connection_id, p_object, keys.k, 'person')
   WHERE public.crm_note_readable(a.metadata)
  UNION ALL
  SELECT a.id, 'company', a.company_id, a.created_at, md5(a.description)
    FROM keys JOIN public.company_activities a ON a.id = public.crm_timeline_id(p_connection_id, p_object, keys.k, 'company')
   WHERE public.crm_note_readable(a.metadata)
$$;

CREATE OR REPLACE FUNCTION public.crm_mark_note_page(p_connection_id uuid, p_object text, p_rows jsonb, p_was jsonb)
RETURNS void
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = public, pg_temp
AS $$
DECLARE
  v_deals uuid[]; v_dates timestamptz[]; v_state text;
BEGIN
  WITH was AS (
    SELECT w.* FROM jsonb_to_recordset(COALESCE(p_was, '[]'::jsonb)) w(id uuid, place text, parent uuid, at timestamptz, words text)
  ), shown AS (
    SELECT * FROM public.crm_note_page(p_connection_id, p_object, p_rows)
  ), changed AS (
    SELECT s.place, s.parent, s.at FROM shown s LEFT JOIN was w ON w.id = s.id
     WHERE w.id IS NULL OR w.words IS DISTINCT FROM s.words OR w.parent IS DISTINCT FROM s.parent
    UNION ALL
    SELECT w.place, w.parent, w.at FROM was w LEFT JOIN shown s ON s.id = w.id WHERE s.id IS NULL OR s.parent IS DISTINCT FROM w.parent
  ), parents AS MATERIALIZED (
    SELECT c.place, c.parent, max(c.at) AS at FROM changed c GROUP BY c.place, c.parent
  ), found AS (
    SELECT p.parent AS deal_id, p.at FROM parents p WHERE p.place = 'deal'
    UNION ALL SELECT dp.deal_id, p.at FROM parents p JOIN public.deal_people dp ON dp.contact_id = p.parent WHERE p.place = 'person'
    UNION ALL SELECT d.id, p.at FROM parents p JOIN public.deals d ON d.primary_contact_id = p.parent WHERE p.place = 'person'
    UNION ALL SELECT d.id, p.at FROM parents p JOIN public.deals d ON d.company_id = p.parent WHERE p.place = 'company'
  )
  SELECT array_agg(f.deal_id), array_agg(f.at) INTO v_deals, v_dates
    FROM (SELECT x.deal_id, max(x.at) AS at FROM found x GROUP BY x.deal_id) f;
  IF v_deals IS NOT NULL THEN
    PERFORM public.crm_mark_note_readings(v_deals, v_dates);
  END IF;
EXCEPTION WHEN deadlock_detected OR serialization_failure OR query_canceled THEN
  RAISE;
WHEN OTHERS THEN
  GET STACKED DIAGNOSTICS v_state = RETURNED_SQLSTATE;
  RAISE WARNING '573: marking the notes of a page failed (%)', v_state;
END;
$$;

-- A reopened deal: read again when it has anything to read.
CREATE OR REPLACE FUNCTION public.crm_note_deal_reopened()
RETURNS trigger
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = public, pg_temp
AS $$
DECLARE
  v_state text;
BEGIN
  PERFORM public.crm_mark_note_readings(ARRAY[w.deal_id], ARRAY[w.newest])
     FROM public.crm_deal_notes_newest(ARRAY[NEW.id]) w WHERE w.newest IS NOT NULL;
  RETURN NULL;
EXCEPTION WHEN OTHERS THEN
  GET STACKED DIAGNOSTICS v_state = RETURNED_SQLSTATE;
  RAISE WARNING '573: marking the notes of a reopened deal failed (%)', v_state;
  RETURN NULL;
END;
$$;

DO $$
DECLARE
  t text;
  v_note text;
BEGIN
  FOREACH t IN ARRAY ARRAY['deal_activities', 'contact_notes', 'contact_activities', 'company_activities', 'deal_files', 'deal_people'] LOOP
    EXECUTE format('DROP TRIGGER IF EXISTS trg_crm_note_sources_insert ON public.%I', t);
    EXECUTE format('DROP TRIGGER IF EXISTS trg_crm_note_sources_update ON public.%I', t);
    EXECUTE format('DROP TRIGGER IF EXISTS trg_crm_note_sources_delete ON public.%I', t);
    EXECUTE format('CREATE TRIGGER trg_crm_note_sources_delete AFTER DELETE ON public.%I REFERENCING OLD TABLE AS old_rows '
                   'FOR EACH STATEMENT EXECUTE FUNCTION public.crm_note_sources_changed()', t);
    IF t LIKE '%activities' THEN
      v_note := 'current_setting(''app.crm_note_page'', true) IS DISTINCT FROM ''on'' AND NEW.activity_type = '
                || CASE t WHEN 'company_activities' THEN '''note_added''' ELSE '''note''' END
                || CASE t WHEN 'contact_activities' THEN ' AND NEW.metadata->>''source'' = ''crm_connect''' ELSE '' END;
      EXECUTE format('CREATE TRIGGER trg_crm_note_sources_insert AFTER INSERT ON public.%I '
                     'FOR EACH ROW WHEN (%s) EXECUTE FUNCTION public.crm_note_row_changed()', t, v_note);
      EXECUTE format('CREATE TRIGGER trg_crm_note_sources_update AFTER UPDATE ON public.%I '
                     'FOR EACH ROW WHEN (%s) EXECUTE FUNCTION public.crm_note_row_changed()', t, v_note);
    ELSE
      EXECUTE format('CREATE TRIGGER trg_crm_note_sources_insert AFTER INSERT ON public.%I REFERENCING NEW TABLE AS new_rows '
                     'FOR EACH STATEMENT EXECUTE FUNCTION public.crm_note_sources_changed()', t);
      IF t <> 'deal_people' THEN
        EXECUTE format('CREATE TRIGGER trg_crm_note_sources_update AFTER UPDATE ON public.%I REFERENCING OLD TABLE AS old_rows '
                       'NEW TABLE AS new_rows FOR EACH STATEMENT EXECUTE FUNCTION public.crm_note_sources_changed()', t);
      END IF;
    END IF;
  END LOOP;
END;
$$;
-- a transition table cannot be asked for with a column or a condition, and a deal is updated often: this one is per row
DROP TRIGGER IF EXISTS trg_crm_note_deal_reopened ON public.deals;
CREATE TRIGGER trg_crm_note_deal_reopened AFTER UPDATE OF closed_at ON public.deals
  FOR EACH ROW WHEN (OLD.closed_at IS NOT NULL AND NEW.closed_at IS NULL) EXECUTE FUNCTION public.crm_note_deal_reopened();

-- 3. The reading -------------------------------------------------------------------------------------------------------------
-- The workspaces with a deal to read now (spans workspaces: the dispatcher).
CREATE OR REPLACE FUNCTION public.crm_due_note_readings(p_now timestamptz, p_limit integer)
RETURNS TABLE (organization_id text, deal_count bigint)
LANGUAGE sql
STABLE
SECURITY DEFINER
SET search_path = public, pg_temp
AS $$
  SELECT r.organization_id, count(*)
    FROM public.deal_note_readings r
    JOIN public.deals d ON d.id = r.deal_id AND d.closed_at IS NULL
   WHERE r.dirty_at IS NOT NULL AND r.read_after <= p_now
   GROUP BY r.organization_id
   ORDER BY min(r.read_after)
   LIMIT GREATEST(COALESCE(p_limit, 100), 0)
$$;

-- Deals to read now, for one reader; one that does not come back is due again 15 minutes later.
CREATE OR REPLACE FUNCTION public.crm_claim_note_readings(p_organization_id text, p_now timestamptz, p_limit integer)
RETURNS TABLE (deal_id uuid, dirty_at timestamptz)
LANGUAGE sql
SECURITY DEFINER
SET search_path = public, pg_temp
AS $$
  WITH due AS (
    SELECT r.deal_id FROM public.deal_note_readings r
      JOIN public.deals d ON d.id = r.deal_id AND d.closed_at IS NULL
     WHERE r.organization_id = p_organization_id AND r.dirty_at IS NOT NULL AND r.read_after <= p_now
     ORDER BY r.read_after, r.deal_id
     LIMIT GREATEST(COALESCE(p_limit, 1), 0)
       FOR UPDATE OF r SKIP LOCKED
  )
  UPDATE public.deal_note_readings r SET read_after = p_now + interval '15 minutes', updated_at = now()
    FROM due WHERE r.deal_id = due.deal_id
  RETURNING r.deal_id, r.dirty_at
$$;

CREATE OR REPLACE FUNCTION public.crm_note_source_there(p_deal_id uuid, p_source_kind text, p_source_id uuid)
RETURNS boolean
LANGUAGE sql
STABLE
SECURITY DEFINER
SET search_path = public, pg_temp
AS $$
  SELECT CASE p_source_kind
    WHEN 'deal_note' THEN EXISTS (SELECT 1 FROM public.deal_activities a WHERE a.id = p_source_id AND a.deal_id = p_deal_id)
    WHEN 'person_note' THEN EXISTS (SELECT 1 FROM public.contact_notes n WHERE n.id = p_source_id)
    WHEN 'crm_person_note' THEN EXISTS (SELECT 1 FROM public.contact_activities a WHERE a.id = p_source_id)
    WHEN 'company_note' THEN EXISTS (SELECT 1 FROM public.company_activities a WHERE a.id = p_source_id)
    WHEN 'deal_file' THEN EXISTS (SELECT 1 FROM public.deal_files f WHERE f.id = p_source_id AND f.deal_id = p_deal_id AND f.kind = 'notes')
    ELSE false END
$$;

-- The lines a reader of the notes sees, as one value to compare.
CREATE OR REPLACE FUNCTION public.crm_note_lines_seen(p_deal_id uuid)
RETURNS jsonb
LANGUAGE sql
STABLE
SECURITY DEFINER
SET search_path = public, pg_temp
AS $$
  SELECT COALESCE(jsonb_agg(jsonb_build_array(l.line_key, l.kind, l.text, l.due_on, l.channel, l.about_contact_id, l.said_by,
                                              l.said_by_contact_id, l.stops_writing, l.answers_question) ORDER BY l.line_key), '[]'::jsonb)
    FROM public.deal_note_lines l WHERE l.deal_id = p_deal_id AND l.state IN ('active', 'edited')
$$;

-- What a reading found, in one step. p_seen_dirty_at is the dirty_at the reader began with. A reading that ended after another one
-- cleared the mark is thrown away (it may have begun before the last note); one that ended after a newer note is kept and the deal
-- stays marked. Answers {saved, changed, lines}.
CREATE OR REPLACE FUNCTION public.crm_save_note_reading(
  p_organization_id text,
  p_deal_id         uuid,
  p_seen_dirty_at   timestamptz,
  p_lines           jsonb,
  p_meta            jsonb
) RETURNS jsonb
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = public, pg_temp
AS $$
DECLARE
  v_row    public.deal_note_readings;
  v_before jsonb;
  v_after  jsonb;
  v_keys   text[];
BEGIN
  IF p_seen_dirty_at IS NULL OR p_lines IS NULL OR jsonb_typeof(p_lines) <> 'array' OR jsonb_array_length(p_lines) > 100 THEN
    RAISE EXCEPTION 'crm_save_note_reading: the mark and an array of at most 100 lines' USING ERRCODE = '22023', DETAIL = 'input_invalid';
  END IF;
  SELECT * INTO v_row FROM public.deal_note_readings r
   WHERE r.deal_id = p_deal_id AND r.organization_id = p_organization_id FOR UPDATE;
  IF NOT FOUND OR v_row.dirty_at IS NULL THEN
    RETURN jsonb_build_object('saved', false, 'changed', false,
                              'lines', jsonb_array_length(public.crm_note_lines_seen(p_deal_id)));
  END IF;
  v_before := public.crm_note_lines_seen(p_deal_id);

  DELETE FROM public.deal_note_lines l
   WHERE l.deal_id = p_deal_id AND NOT public.crm_note_source_there(p_deal_id, l.source_kind, l.source_id);
  SELECT COALESCE(array_agg(e->>'line_key'), '{}') INTO v_keys FROM jsonb_array_elements(p_lines) e;
  DELETE FROM public.deal_note_lines l WHERE l.deal_id = p_deal_id AND l.state = 'active' AND l.line_key <> ALL (v_keys);

  INSERT INTO public.deal_note_lines AS l (deal_id, organization_id, line_key, kind, text, quote, source_kind, source_id, source_at,
                                           source_author, about_contact_id, said_by, said_by_contact_id, due_on, channel, stops_writing, answers_question)
  SELECT p_deal_id, p_organization_id, e->>'line_key', e->>'kind', e->>'text', e->>'quote', e->>'source_kind',
         (e->>'source_id')::uuid, (e->>'source_at')::timestamptz, NULLIF(e->>'source_author', ''),
         (SELECT c.id FROM public.contacts c WHERE c.id = NULLIF(e->>'about_contact_id', '')::uuid AND c.organization_id = p_organization_id),
         e->>'said_by',
         (SELECT c.id FROM public.contacts c WHERE c.id = NULLIF(e->>'said_by_contact_id', '')::uuid AND c.organization_id = p_organization_id),
         NULLIF(e->>'due_on', '')::date, NULLIF(e->>'channel', ''),
         COALESCE((e->>'stops_writing')::boolean, false), COALESCE((e->>'answers_question')::boolean, false)
    FROM (SELECT DISTINCT ON (x->>'line_key') x AS e FROM jsonb_array_elements(p_lines) x ORDER BY x->>'line_key') u
   WHERE public.crm_note_source_there(p_deal_id, e->>'source_kind', (e->>'source_id')::uuid)
  ON CONFLICT (deal_id, line_key) DO UPDATE
     SET kind = EXCLUDED.kind, text = EXCLUDED.text, quote = EXCLUDED.quote, source_kind = EXCLUDED.source_kind,
         source_id = EXCLUDED.source_id, source_at = EXCLUDED.source_at, source_author = EXCLUDED.source_author,
         about_contact_id = EXCLUDED.about_contact_id, said_by = EXCLUDED.said_by,
         said_by_contact_id = EXCLUDED.said_by_contact_id, due_on = EXCLUDED.due_on, channel = EXCLUDED.channel,
         stops_writing = EXCLUDED.stops_writing, answers_question = EXCLUDED.answers_question, updated_at = now()
   WHERE l.state = 'active';

  v_after := public.crm_note_lines_seen(p_deal_id);
  UPDATE public.deal_note_readings r
     SET dirty_at = CASE WHEN r.dirty_at = p_seen_dirty_at THEN NULL ELSE r.dirty_at END,
         read_after = CASE WHEN r.dirty_at = p_seen_dirty_at THEN NULL ELSE r.read_after END,
         read_at = now(), model = NULLIF(p_meta->>'model', ''), sources_read = (p_meta->>'sources_read')::integer,
         sources_left_out = (p_meta->>'sources_left_out')::integer, attempts = 0, error_code = NULL, lines_gone = false,
         updated_at = now()
   WHERE r.deal_id = p_deal_id;
  RETURN jsonb_build_object('saved', true, 'changed', v_row.lines_gone OR v_before <> v_after, 'lines', jsonb_array_length(v_after));
END;
$$;

-- A reading that failed: in an hour again, from the fifth time on the next day. The deal stays marked.
CREATE OR REPLACE FUNCTION public.crm_fail_note_reading(p_organization_id text, p_deal_id uuid, p_error_code text)
RETURNS void
LANGUAGE sql
SECURITY DEFINER
SET search_path = public, pg_temp
AS $$
  UPDATE public.deal_note_readings r
     SET attempts = r.attempts + 1, error_code = left(COALESCE(NULLIF(btrim(p_error_code), ''), 'failed'), 60),
         read_after = now() + CASE WHEN r.attempts + 1 >= 5 THEN interval '1 day' ELSE interval '1 hour' END, updated_at = now()
   WHERE r.deal_id = p_deal_id AND r.organization_id = p_organization_id AND r.dirty_at IS NOT NULL
$$;

-- 4. The owner's corrections and the step's task ------------------------------------------------------------------------------
-- edit: the owner's text and date (one that is NULL stays as it is; p_clear_due_on takes the date off; a date on a line that stops the
-- writing makes it a wait until that day, and a stop again once the date is off); remove, done; restore:
-- active again, or edited when the text is the owner's.
CREATE OR REPLACE FUNCTION public.crm_edit_deal_note_line(
  p_organization_id text,
  p_deal_id         uuid,
  p_line_id         uuid,
  p_actor_user_id   text,
  p_action          text,
  p_text            text DEFAULT NULL,
  p_due_on          date DEFAULT NULL,
  p_clear_due_on    boolean DEFAULT false
) RETURNS SETOF public.deal_note_lines
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = public, pg_temp
AS $$
DECLARE
  v_text  text := NULLIF(btrim(p_text), '');
  v_clear boolean := COALESCE(p_clear_due_on, false);
BEGIN
  IF p_action IS NULL OR p_action NOT IN ('edit', 'remove', 'done', 'restore') THEN
    RAISE EXCEPTION 'crm_edit_deal_note_line: edit, remove, done or restore' USING ERRCODE = '22023', DETAIL = 'input_invalid';
  END IF;
  IF p_action = 'edit' AND ((v_text IS NULL AND (p_text IS NOT NULL OR (p_due_on IS NULL AND NOT v_clear))) OR length(v_text) > 400) THEN
    RAISE EXCEPTION 'crm_edit_deal_note_line: a text of 1 to 400 characters' USING ERRCODE = '22023', DETAIL = 'input_invalid';
  END IF;
  IF v_clear AND (p_action <> 'edit' OR p_due_on IS NOT NULL) THEN
    RAISE EXCEPTION 'crm_edit_deal_note_line: a date, or no date' USING ERRCODE = '22023', DETAIL = 'input_invalid';
  END IF;
  RETURN QUERY
  UPDATE public.deal_note_lines l
     SET state = CASE p_action WHEN 'edit' THEN 'edited' WHEN 'remove' THEN 'removed' WHEN 'done' THEN 'done'
                               ELSE CASE WHEN l.edited_at IS NOT NULL THEN 'edited' ELSE 'active' END END,
         text = CASE WHEN p_action = 'edit' THEN COALESCE(v_text, l.text) ELSE l.text END,
         due_on = CASE WHEN v_clear THEN NULL WHEN p_action = 'edit' THEN COALESCE(p_due_on, l.due_on) ELSE l.due_on END,
         stops_writing = CASE WHEN v_clear THEN l.stops_writing OR l.stopped_before ELSE l.stops_writing AND NOT (p_action = 'edit' AND p_due_on IS NOT NULL) END,
         stopped_before = NOT v_clear AND (l.stopped_before OR (p_action = 'edit' AND p_due_on IS NOT NULL AND l.stops_writing)),
         edited_by = CASE WHEN p_action = 'edit' THEN p_actor_user_id ELSE l.edited_by END,
         edited_at = CASE WHEN p_action = 'edit' THEN now() ELSE l.edited_at END,
         updated_at = now()
   WHERE l.id = p_line_id AND l.deal_id = p_deal_id AND l.organization_id = p_organization_id
  RETURNING l.*;
  IF NOT FOUND THEN
    RAISE EXCEPTION 'crm_edit_deal_note_line: no such line' USING ERRCODE = 'P0002', DETAIL = 'line_not_found';
  END IF;
END;
$$;

-- The task of a step, set by the first who asks (true). NULL takes it back, for a task that could not be written.
CREATE OR REPLACE FUNCTION public.crm_set_note_line_task(p_organization_id text, p_line_id uuid, p_task_id uuid)
RETURNS boolean
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = public, pg_temp
AS $$
BEGIN
  UPDATE public.deal_note_lines l SET task_id = p_task_id, updated_at = now()
   WHERE l.id = p_line_id AND l.organization_id = p_organization_id
     AND CASE WHEN p_task_id IS NULL THEN l.task_id IS NOT NULL ELSE l.task_id IS NULL AND l.state IN ('active', 'edited') END;
  RETURN FOUND;
END;
$$;

-- The newest past note, call, meeting or email of a CRM on each person, and the newest call or meeting that stands on a deal and names
-- the person (a connection may show a record at its first place only). An activity that is open there, a task, and one dated in the
-- future do not count.
CREATE OR REPLACE FUNCTION public.crm_last_contact(p_organization_id text, p_contact_ids uuid[])
RETURNS TABLE (contact_id uuid, kind text, at timestamptz, provider text)
LANGUAGE plpgsql
STABLE
SECURITY DEFINER
SET search_path = public, pg_temp
AS $$
#variable_conflict use_column
BEGIN
  IF COALESCE(cardinality(p_contact_ids), 0) > 1000 THEN
    RAISE EXCEPTION 'crm_last_contact: at most 1000 people' USING ERRCODE = '22023', DETAIL = 'input_invalid';
  END IF;
  RETURN QUERY
  SELECT p.id, n.kind, n.occurred_at,
         (SELECT c.provider FROM public.crm_connections c WHERE c.id::text = n.connection_id AND c.organization_id = p_organization_id)
    FROM (SELECT DISTINCT unnest(p_contact_ids) AS id) p
    CROSS JOIN LATERAL (
      SELECT u.kind, u.occurred_at, u.connection_id FROM (
      (SELECT CASE WHEN a.metadata->>'crm_object' = 'activity' THEN a.metadata->>'kind' ELSE 'note' END AS kind, a.occurred_at,
             a.metadata->>'crm_connection_id' AS connection_id
        FROM public.contact_activities a
       WHERE a.contact_id = p.id AND a.organization_id = p_organization_id AND a.metadata->>'source' = 'crm_connect'
         AND a.occurred_at <= now() AND public.crm_note_readable(a.metadata)
         AND (a.metadata->>'crm_object' IS DISTINCT FROM 'activity' OR a.metadata->>'kind' IN ('call', 'meeting', 'email'))
       ORDER BY a.occurred_at DESC, a.id LIMIT 1)
      UNION ALL
      (SELECT a.metadata->>'kind', a.created_at, a.metadata->>'crm_connection_id'
        FROM public.crm_external_ids x
        JOIN public.crm_timeline_names m ON m.connection_id = x.connection_id AND m.object = 'activity' AND m.named = 'person:' || x.remote_id
        JOIN public.deal_activities a ON a.id = public.crm_timeline_id(x.connection_id, 'activity', m.remote_id, 'deal')
       WHERE x.organization_id = p_organization_id AND x.object = 'person' AND x.sellton_id = p.id
         AND a.organization_id = p_organization_id AND a.activity_type = 'note' AND a.created_at <= now()
         AND public.crm_note_readable(a.metadata) AND a.metadata->>'kind' IN ('call', 'meeting')
       ORDER BY a.created_at DESC, a.id LIMIT 1)) u
       ORDER BY u.occurred_at DESC LIMIT 1) n;
END;
$$;

-- 5. Longer notes ------------------------------------------------------------------------------------------------------------
-- 535 with 100,000 instead of 5,000 characters, nothing else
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
  IF NULLIF(BTRIM(p_content), '') IS NULL OR LENGTH(BTRIM(p_content)) > 100000 THEN
    RAISE EXCEPTION 'Deal note must contain between 1 and 100000 characters'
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

-- 511 with 100,000 instead of 20,000 characters (the row's text; the task's description where it is written and where it is
-- compared), nothing else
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
  v_state text; v_detail text; v_was jsonb;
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
  -- 573: the page marks its deals as a whole, at the end
  SELECT jsonb_agg(to_jsonb(w)) INTO v_was FROM public.crm_note_page(p_connection_id, p_object, p_rows) w;
  PERFORM set_config('app.crm_note_page', 'on', true);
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
      v_content := left(COALESCE(r->>'content', ''), 100000);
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
                  left(t->>'description', 100000), 'pending', 'crm_task', NULLIF(t->>'due_at', '')::timestamptz,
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
            v_words := public.crm_task_words(left(COALESCE(NULLIF(btrim(t->>'title'), ''), 'Task'), 255), left(t->>'description', 100000),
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
                 description = CASE WHEN v_synced->>'description' = md5(COALESCE(k.description, '')) THEN left(t->>'description', 100000) ELSE k.description END,
                 due_date = CASE WHEN v_synced->>'due_date' = public.crm_task_words(NULL, NULL, k.due_date)->>'due_date'
                                 THEN NULLIF(t->>'due_at', '')::timestamptz ELSE k.due_date END,
                 contact_id = (SELECT c.id FROM public.contacts c WHERE c.id = NULLIF(t->>'contact_id', '')::uuid AND c.organization_id = p_organization_id),
                 company_id = (SELECT c.id FROM public.companies c WHERE c.id = NULLIF(t->>'company_id', '')::uuid AND c.organization_id = p_organization_id),
                 metadata = k.metadata || CASE WHEN NULLIF(t->>'deal_id', '') IS NULL THEN '{}'::jsonb ELSE jsonb_build_object('crm_deal_id', t->>'deal_id') END,
                 updated_at = now()
           WHERE k.id = v_task AND k.organization_id = p_organization_id;
          v_off := false;
          v_words := public.crm_task_words(left(btrim(t->>'title'), 255), left(t->>'description', 100000), NULLIF(t->>'due_at', '')::timestamptz);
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
  PERFORM set_config('app.crm_note_page', '', true);
  PERFORM public.crm_mark_note_page(p_connection_id, p_object, p_rows, v_was);
  PERFORM set_config('app.crm_suppress_notifications', COALESCE(v_old_suppress, ''), true);
END;
$$;

-- 6. The job and the counter -------------------------------------------------------------------------------------------------
DO $$
DECLARE
  v_kinds text[];
BEGIN
  SELECT array_agg(m.t[1] ORDER BY m.n) INTO v_kinds
    FROM pg_constraint c, regexp_matches(pg_get_constraintdef(c.oid), '''([a-z_0-9]+)''', 'g') WITH ORDINALITY AS m(t, n)
   WHERE c.conrelid = 'public.crm_jobs'::regclass AND c.conname = 'crm_jobs_kind_check';
  IF v_kinds IS NULL THEN
    RAISE EXCEPTION '573: crm_jobs_kind_check not found';
  END IF;
  IF 'deal_notes_reading' = ANY (v_kinds) THEN
    RETURN;
  END IF;
  v_kinds := v_kinds || ARRAY['deal_notes_reading'];
  ALTER TABLE public.crm_jobs DROP CONSTRAINT crm_jobs_kind_check;
  EXECUTE format('ALTER TABLE public.crm_jobs ADD CONSTRAINT crm_jobs_kind_check CHECK (kind IN (%s))',
                 (SELECT string_agg(quote_literal(t), ', ' ORDER BY n) FROM unnest(v_kinds) WITH ORDINALITY AS u(t, n)));
END;
$$;

ALTER TABLE public.crm_usage_counters DROP CONSTRAINT IF EXISTS crm_usage_counters_kind_check;
ALTER TABLE public.crm_usage_counters ADD CONSTRAINT crm_usage_counters_kind_check
  CHECK (kind IN ('followup_draft', 'record_summary', 'export_hour', 'notes_reading'));

-- 477 with one more kind that counts per UTC day (bump_crm_usage asks it for the window)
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
  IF p_kind IN ('followup_draft', 'record_summary', 'notes_reading') THEN
    RETURN DATE_TRUNC('day', p_at AT TIME ZONE 'UTC') AT TIME ZONE 'UTC';
  ELSIF p_kind = 'export_hour' THEN
    RETURN DATE_TRUNC('hour', p_at AT TIME ZONE 'UTC') AT TIME ZONE 'UTC';
  END IF;
  RAISE EXCEPTION 'Unknown usage kind %', p_kind USING ERRCODE = '22023', DETAIL = 'input_invalid', HINT = '{"field": "p_kind"}';
END;
$$;

-- 7. Who may call, and the notes there are today ------------------------------------------------------------------------------
DO $$
DECLARE
  f text;
BEGIN
  FOREACH f IN ARRAY ARRAY[
    'public.crm_note_readable(jsonb)',
    'public.crm_note_page(uuid, text, jsonb)',
    'public.crm_note_row_changed()',
    'public.crm_mark_note_page(uuid, text, jsonb, jsonb)',
    'public.crm_mark_note_readings(uuid[], timestamptz[])',
    'public.crm_deal_notes_newest(uuid[])',
    'public.crm_note_sources_changed()',
    'public.crm_note_deal_reopened()',
    'public.crm_due_note_readings(timestamptz, integer)',
    'public.crm_claim_note_readings(text, timestamptz, integer)',
    'public.crm_note_source_there(uuid, text, uuid)',
    'public.crm_note_lines_seen(uuid)',
    'public.crm_save_note_reading(text, uuid, timestamptz, jsonb, jsonb)',
    'public.crm_fail_note_reading(text, uuid, text)',
    'public.crm_edit_deal_note_line(text, uuid, uuid, text, text, text, date, boolean)',
    'public.crm_set_note_line_task(text, uuid, uuid)',
    'public.crm_last_contact(text, uuid[])'] LOOP
    EXECUTE format('REVOKE ALL ON FUNCTION %s FROM PUBLIC, anon, authenticated', f);
    EXECUTE format('GRANT EXECUTE ON FUNCTION %s TO service_role', f);
  END LOOP;
END;
$$;

INSERT INTO public.deal_note_readings (deal_id, organization_id, dirty_at)
SELECT d.id, d.organization_id, now()
  FROM public.crm_deal_notes_newest(ARRAY(SELECT x.id FROM public.deals x WHERE x.closed_at IS NULL)) w
  JOIN public.deals d ON d.id = w.deal_id
 WHERE w.newest IS NOT NULL
ON CONFLICT (deal_id) DO NOTHING;
