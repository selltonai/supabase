-- ============================================================
-- Migration: 518_crm-import-undo-and-closed-deals
-- Date:      2026-12-03
-- Purpose:   Faults F1 and F2 of reads/CRM_CSV_RERUN_ON_STAGE_2026_12_03.md. Vendor neutral.
--            F1. The undo of an import of 1,200 rows ended at PostgREST's 8 seconds with nothing undone. Cause: three foreign
--            keys to contacts without an index (deals.close_contact_id, deal_people.contact_id, mobile_scheduled_actions
--            .contact_id) read their whole table for every contact deleted; and every record was deleted on its own.
--              1. The indexes a delete of a company, contact or deal needs (nine; a list built from pg_constraint on stage).
--                 Plain CREATE INDEX: writes to the named table wait while its index is built (readers do not). Measured at
--                 1,000,000 rows on a copy: see docs/CONTRACT_CRM.md 9.16. lock_timeout 10 seconds: a table that is busy ends
--                 the migration, nothing is left behind. Not on companies or contacts.
--              2. crm_undo_import (485, 515), same signature: parts of up to 400 records instead of one by one, at most about 3
--                 seconds a call whatever p_limit, `left` says how many are left; the caller calls again until `done`. An undo that
--                 is under way has the status 'undoing', never 'done' or 'failed', and is ended also after the window.
--              3. crm_begin_undo (under way from then on, whatever becomes of its first part), crm_end_undo (what is left is kept);
--                 no import starts in a workspace whose undo is under way (55000 undo_under_way). crm_continue_undos (pg_cron, every minute): an undo nobody goes on with is ended; an error of it
--                 is shown (error_code undo_...).
--            F2. The same file again made its closed deals a second time.
--              4. crm_import_deals (485, 515), same signature. One rule for a closed deal. A row is a repeat only when it carries
--                 the id of a Sellton deal; or the same row of the same bytes was imported before and that deal is still there; or
--                 everything it says is equal to a deal that is there: own id (if either has one), company, main person, name, amount,
--                 currency, won or lost, day and pipeline. A deal stands for one row of an import (crm_import_repeats). Nothing else
--                 skips a closed row: a sale that is lost is worse than one that is there twice. What was made and looks like another
--                 deal is answered with that deal. The open-deal rule is 485's.
-- Projects:  selltonai-database/supabase (owner); selltonai-modal (the csv_import job: file_sha256, `row`, `own_id`,
--            `person_named`, `sellton_id`); selltonai (the import page: the status 'undoing', the preview's count).
-- Contract:  Two columns, a table, one status, functions, indexes; two functions replaced with the same signature. CONTRACT_CRM 9.16.
-- Depends:   483, 485, 515. 511, 514 and 516 are not touched.
-- Rollback:  rollback/518_crm-import-undo-and-closed-deals.rollback.sql
-- ============================================================

SET LOCAL lock_timeout = '10s';

-- 1. The indexes ---------------------------------------------------------------------------------------------------------------
DO $$
DECLARE
  v RECORD;
BEGIN
  FOR v IN SELECT * FROM (VALUES
    ('deals', 'close_contact_id', TRUE), ('deal_people', 'contact_id', FALSE), ('mobile_scheduled_actions', 'contact_id', TRUE),
    ('company_signal_contact_use', 'contact_id', FALSE), ('crm_mailbox_messages', 'contact_id', TRUE),
    ('company_signal_workspace', 'deal_id', TRUE), ('crm_mailbox_outbox', 'deal_id', TRUE),
    ('people_search_request_companies', 'company_id', FALSE), ('company_offers', 'company_id', FALSE)
  ) AS x(tab, col, partly) LOOP
    IF EXISTS (SELECT 1 FROM information_schema.columns c WHERE c.table_schema = 'public' AND c.table_name = v.tab AND c.column_name = v.col) THEN
      EXECUTE FORMAT('CREATE INDEX IF NOT EXISTS %I ON public.%I (%I)%s', LEFT('idx_' || v.tab || '_' || v.col || '_fk', 63), v.tab, v.col,
                     CASE WHEN v.partly THEN FORMAT(' WHERE %I IS NOT NULL', v.col) ELSE '' END);
    END IF;
  END LOOP;
END;
$$;

-- 2. The undo --------------------------------------------------------------------------------------------------------------------
ALTER TABLE public.crm_imports DROP CONSTRAINT IF EXISTS crm_imports_status_check;
ALTER TABLE public.crm_imports ADD CONSTRAINT crm_imports_status_check
  CHECK (status IN ('waiting', 'running', 'done', 'failed', 'undoing', 'undone'));
ALTER TABLE public.crm_imports ADD COLUMN IF NOT EXISTS file_sha256 text
  CONSTRAINT crm_imports_file_sha256_check CHECK (file_sha256 IS NULL OR file_sha256 ~ '^[0-9a-f]{64}$');
COMMENT ON COLUMN public.crm_imports.file_sha256 IS
  '518: of the file''s bytes, written by the job; the same file again is known by it.';
CREATE INDEX IF NOT EXISTS idx_crm_imports_org_file ON public.crm_imports (organization_id, file_sha256) WHERE file_sha256 IS NOT NULL;
ALTER TABLE public.crm_external_ids ADD COLUMN IF NOT EXISTS own_id text;
COMMENT ON COLUMN public.crm_external_ids.own_id IS '518: the id the file''s row gave its deal (its own column), as it stands there.';
CREATE INDEX IF NOT EXISTS idx_crm_external_ids_own ON public.crm_external_ids (connection_id, md5(own_id)) WHERE own_id IS NOT NULL;
-- Which deal a row of an import was the repeat of: a deal stands for one such row, also when the call comes twice.
CREATE TABLE IF NOT EXISTS public.crm_import_repeats (
  import_id  uuid NOT NULL REFERENCES public.crm_imports(id) ON DELETE CASCADE,
  key        text NOT NULL,
  deal_id    uuid NOT NULL REFERENCES public.deals(id) ON DELETE CASCADE,
  created_at timestamptz NOT NULL DEFAULT now(),
  PRIMARY KEY (import_id, key)
);
CREATE INDEX IF NOT EXISTS idx_crm_import_repeats_deal ON public.crm_import_repeats (deal_id);
REVOKE ALL ON TABLE public.crm_import_repeats FROM anon, authenticated;
GRANT ALL ON TABLE public.crm_import_repeats TO service_role;
ALTER TABLE public.crm_import_repeats ENABLE ROW LEVEL SECURITY;
CREATE INDEX IF NOT EXISTS idx_crm_imports_undoing ON public.crm_imports (updated_at) WHERE status = 'undoing';

-- When the part of an import that wrote a link at p_made ended (515: one end per restart, then the last).
CREATE OR REPLACE FUNCTION public.crm_import_part_end(p_restarts jsonb, p_finished timestamptz, p_made timestamptz)
RETURNS timestamptz
LANGUAGE sql
STABLE
SET search_path = public, pg_temp
AS $$
  SELECT COALESCE(MIN((s.value ->> 'ended_at')::timestamptz), p_finished)
  FROM jsonb_array_elements(COALESCE(p_restarts, '[]'::jsonb)) AS s(value)
  WHERE (s.value ->> 'restarted_at')::timestamptz >= p_made;
$$;
-- The import to undo, locked; the refusals of 485, 515 and 518.
CREATE OR REPLACE FUNCTION public.crm_undo_check(p_organization_id text, p_import_id uuid)
RETURNS public.crm_imports
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = public, pg_temp
AS $$
DECLARE
  v_import public.crm_imports;
BEGIN
  SELECT * INTO v_import FROM public.crm_imports i
  WHERE i.id = p_import_id AND i.organization_id = p_organization_id
  FOR UPDATE;
  IF NOT FOUND THEN
    RAISE EXCEPTION 'Import not found' USING ERRCODE = 'P0002', DETAIL = 'import_not_found';
  END IF;
  IF v_import.kind <> 'import' THEN
    RAISE EXCEPTION 'Only an import can be undone' USING ERRCODE = '22023', DETAIL = 'not_an_import';
  END IF;
  IF v_import.status = 'undone' THEN
    RETURN v_import;
  END IF;
  IF v_import.status NOT IN ('done', 'failed', 'undoing') OR v_import.run_id IS NULL OR v_import.finished_at IS NULL THEN
    RAISE EXCEPTION 'The import has not finished' USING ERRCODE = '22023', DETAIL = 'import_not_done';
  END IF;
  -- an undo that has begun is ended, also after the window
  IF v_import.status <> 'undoing' AND (v_import.undo_until IS NULL OR NOW() > v_import.undo_until) THEN
    RAISE EXCEPTION 'The undo window of this import has closed' USING ERRCODE = '22023', DETAIL = 'undo_window_closed';
  END IF;
  IF v_import.status <> 'undoing' THEN
    -- under the lock an import begins under. One whose job is over runs no more, whatever its row says
    PERFORM pg_advisory_xact_lock(hashtext('public.crm_imports:' || p_organization_id));
    IF EXISTS (SELECT 1 FROM public.crm_imports i
                JOIN public.crm_jobs j ON j.organization_id = i.organization_id AND j.status IN ('waiting', 'running')
                 AND (j.id = i.job_id OR j.payload ->> 'import_id' = i.id::text)
               WHERE i.organization_id = p_organization_id AND i.kind = 'import' AND i.status = 'running' AND i.id <> p_import_id) THEN
      RAISE EXCEPTION 'Another import of this workspace is running' USING ERRCODE = '55000', DETAIL = 'import_running';
    END IF;
  END IF;
  RETURN v_import;
END;
$$;

CREATE OR REPLACE FUNCTION public.crm_undo_left(p_organization_id text, p_run_id uuid)
RETURNS integer
LANGUAGE sql
STABLE
SECURITY DEFINER
SET search_path = public, pg_temp
AS $$
  SELECT COUNT(*)::integer FROM public.crm_external_ids e
  WHERE e.organization_id = p_organization_id AND e.created_run_id = p_run_id AND e.object IN ('deal', 'person', 'company');
$$;

-- Deletes of these records (locked by the caller) the ones the undo may take, and answers them. Everything that is asked is asked
-- in the delete itself. May go: made by the run, untouched since the part that made it had ended (515: not since the last part),
-- in no other use; and nobody's: no link to an outside CRM or of another import that still counts (as a tombstone the record
-- would never come back), no row of another import that still counts and was its repeat, no note a person wrote, no open task.
CREATE OR REPLACE FUNCTION public.crm_undo_delete(p_import public.crm_imports, p_object text, p_ids uuid[])
RETURNS uuid[]
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = public, pg_temp
AS $$
DECLARE
  v_table text := CASE p_object WHEN 'deal' THEN 'deals' WHEN 'person' THEN 'contacts' ELSE 'companies' END;
  v_task text := CASE p_object WHEN 'deal' THEN 'deal_id' WHEN 'person' THEN 'contact_id' ELSE 'company_id' END;
  v_uses text := CASE p_object
    WHEN 'deal' THEN
      'AND NOT EXISTS (SELECT 1 FROM public.deal_activities n WHERE n.deal_id = r.id AND n.activity_type = ''note'' AND n.actor = ''user'')
       AND NOT EXISTS (SELECT 1 FROM public.crm_import_repeats p JOIN public.crm_imports i ON i.id = p.import_id
                        WHERE p.deal_id = r.id AND i.run_id IS DISTINCT FROM $5 AND i.status NOT IN (''undoing'', ''undone''))'
    WHEN 'person' THEN
      'AND NOT EXISTS (SELECT 1 FROM public.campaign_contacts cc WHERE cc.contact_id = r.id)
       AND NOT EXISTS (SELECT 1 FROM public.deal_people dp WHERE dp.contact_id = r.id)
       AND NOT EXISTS (SELECT 1 FROM public.deals d WHERE d.primary_contact_id = r.id)
       AND NOT EXISTS (SELECT 1 FROM public.contact_notes n WHERE n.contact_id = r.id)
       AND NOT EXISTS (SELECT 1 FROM public.contact_activities n WHERE n.contact_id = r.id AND n.activity_type = ''note''
                         AND COALESCE(n.user_id, ''system'') NOT IN ('''', ''system''))'
    ELSE
      'AND NOT EXISTS (SELECT 1 FROM public.deals d WHERE d.company_id = r.id)
       AND NOT EXISTS (SELECT 1 FROM public.company_contacts cc WHERE cc.company_id = r.id)
       AND NOT EXISTS (SELECT 1 FROM public.campaign_companies cc WHERE cc.company_id = r.id)
       AND NOT EXISTS (SELECT 1 FROM public.company_activities n WHERE n.company_id = r.id AND n.activity_type = ''note_added''
                         AND COALESCE(n.created_by_user_id, ''system'') NOT IN ('''', ''system''))' END;
  v_gone uuid[];
BEGIN
  IF COALESCE(CARDINALITY(p_ids), 0) = 0 THEN
    RETURN '{}';
  END IF;
  EXECUTE FORMAT('
    WITH mine AS (
      SELECT e.sellton_id, MIN(public.crm_import_part_end($1, $2, e.created_at)) AS since FROM public.crm_external_ids e
       WHERE e.organization_id = $3 AND e.object = $4 AND e.created_run_id = $5 AND e.sellton_id = ANY ($6) GROUP BY e.sellton_id
    ), gone AS (
      DELETE FROM public.%I r USING mine
       WHERE r.id = mine.sellton_id AND r.id = ANY ($6) AND r.organization_id = $3 AND r.updated_at <= mine.since
         AND NOT EXISTS (
           SELECT 1 FROM public.crm_external_ids x
            WHERE x.organization_id = $3 AND x.object = $4 AND x.sellton_id = r.id AND x.tombstoned_at IS NULL
              AND x.created_run_id IS DISTINCT FROM $5
              -- a second row of this file for the same record has its own link, without a mark
              AND NOT EXISTS (SELECT 1 FROM public.crm_sync_records s WHERE s.connection_id = x.connection_id AND s.object = x.object
                                AND s.remote_id = x.remote_id AND s.run_id = $5))
         AND NOT EXISTS (SELECT 1 FROM public.tasks t WHERE t.%I = r.id
                           AND t.status::text IN (''pending'', ''in_progress'', ''scheduled'', ''in_review''))
         %s
      RETURNING r.id)
    SELECT ARRAY_AGG(id) FROM gone', v_table, v_task, v_uses)
    INTO v_gone USING p_import.restarts, p_import.finished_at, p_import.organization_id, p_object, p_import.run_id, p_ids;
  RETURN COALESCE(v_gone, '{}');
END;
$$;

-- An undo begins: from now on it is under way, whatever becomes of its first part. Answers what is to be looked at.
CREATE OR REPLACE FUNCTION public.crm_begin_undo(p_organization_id text, p_import_id uuid)
RETURNS jsonb
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = public, pg_temp
AS $$
DECLARE
  v_import public.crm_imports := public.crm_undo_check(p_organization_id, p_import_id);
BEGIN
  IF v_import.status NOT IN ('undone', 'undoing') THEN
    UPDATE public.crm_imports SET status = 'undoing', updated_at = now() WHERE id = p_import_id;
  END IF;
  RETURN jsonb_build_object('left', CASE WHEN v_import.status = 'undone' THEN 0
                                         ELSE public.crm_undo_left(p_organization_id, v_import.run_id) END);
END;
$$;

-- The way out of an undo that cannot be ended: what is left is kept.
CREATE OR REPLACE FUNCTION public.crm_end_undo(p_organization_id text, p_import_id uuid)
RETURNS jsonb
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = public, pg_temp
AS $$
DECLARE
  v_import public.crm_imports := public.crm_undo_check(p_organization_id, p_import_id);
  v_counts jsonb;
  v_n integer;
BEGIN
  IF v_import.status <> 'undoing' THEN
    RAISE EXCEPTION 'The import is not being undone' USING ERRCODE = '22023', DETAIL = 'not_undoing';
  END IF;
  UPDATE public.crm_external_ids e SET created_run_id = NULL, updated_at = now()
   WHERE e.organization_id = p_organization_id AND e.created_run_id = v_import.run_id AND e.object IN ('deal', 'person', 'company');
  GET DIAGNOSTICS v_n = ROW_COUNT;
  v_counts := COALESCE(v_import.counts -> 'undo', '{}'::jsonb);
  UPDATE public.crm_imports i
     SET status = 'undone', undone_at = now(), updated_at = now(),
         counts = i.counts || jsonb_build_object('undo', (v_counts - 'left')
                  || jsonb_build_object('kept', COALESCE((v_counts ->> 'kept')::integer, 0) + v_n, 'ended_early', true))
   WHERE i.id = p_import_id;
  RETURN jsonb_build_object('kept', v_n, 'done', true);
END;
$$;

-- No import starts (made, started again, or begun by its job) in a workspace whose undo is under way: it would meet records that are
-- about to go. Under the lock the beginning of an undo takes, so that neither misses the other.
CREATE OR REPLACE FUNCTION public.crm_import_not_while_undoing()
RETURNS trigger
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = public, pg_temp
AS $$
BEGIN
  IF NEW.kind = 'import' AND ((NEW.status = 'waiting' AND (TG_OP = 'INSERT' OR OLD.status <> 'waiting'))
                              OR (TG_OP = 'UPDATE' AND NEW.status = 'running' AND OLD.status = 'waiting')) THEN
    PERFORM pg_advisory_xact_lock(hashtext('public.crm_imports:' || NEW.organization_id));
    IF EXISTS (SELECT 1 FROM public.crm_imports i WHERE i.organization_id = NEW.organization_id AND i.status = 'undoing' AND i.id <> NEW.id) THEN
      RAISE EXCEPTION 'An undo of an import is under way in this workspace' USING ERRCODE = '55000', DETAIL = 'undo_under_way';
    END IF;
  END IF;
  RETURN NEW;
END;
$$;
DROP TRIGGER IF EXISTS trg_crm_import_not_while_undoing ON public.crm_imports;
CREATE TRIGGER trg_crm_import_not_while_undoing
  BEFORE INSERT OR UPDATE OF status ON public.crm_imports
  FOR EACH ROW EXECUTE FUNCTION public.crm_import_not_while_undoing();

-- Returns {deals, contacts, companies, kept, done}, and `left` while there is more. Refusals as in 485 and 515.
CREATE OR REPLACE FUNCTION public.crm_undo_import(
  p_organization_id TEXT,
  p_import_id UUID,
  p_limit INTEGER DEFAULT 2000
)
RETURNS JSONB
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = public, pg_temp
AS $$
DECLARE
  v_import public.crm_imports;
  v_limit INTEGER := LEAST(GREATEST(COALESCE(p_limit, 2000), 1), 5000);
  -- the call ends soon after this, whatever the size: PostgREST's connections end a statement at 8 seconds. (No forced custom
  -- plans here: the setting would reach the foreign keys' own queries, which then are planned for every record)
  v_end TIMESTAMPTZ := clock_timestamp() + interval '3 seconds';
  v_part INTEGER := 25;
  v_took TIMESTAMPTZ;
  v_object TEXT;
  v_table TEXT;
  v_after BIGINT;
  v_links BIGINT[];
  v_gone BIGINT[];
  v_ids UUID[];
  v_free UUID[];
  v_go UUID[];
  v_id UUID;
  v_n INTEGER;
  v_seen INTEGER := 0;
  v_deals INTEGER := 0;
  v_contacts INTEGER := 0;
  v_companies INTEGER := 0;
  v_kept INTEGER := 0;
  v_errors INTEGER := 0;
  v_more BOOLEAN := FALSE;
  v_left INTEGER := 0;
  v_counts JSONB;
BEGIN
  v_import := public.crm_undo_check(p_organization_id, p_import_id);
  IF v_import.status = 'undone' THEN
    RETURN JSONB_BUILD_OBJECT('deals', 0, 'contacts', 0, 'companies', 0, 'kept', 0, 'done', TRUE);
  END IF;

  PERFORM SET_CONFIG('app.crm_suppress_notifications', 'true', TRUE);

  -- deals, then people, then companies: a company is only free once its deals and people are gone
  FOREACH v_object IN ARRAY ARRAY['deal', 'person', 'company'] LOOP
    v_table := CASE v_object WHEN 'deal' THEN 'deals' WHEN 'person' THEN 'contacts' ELSE 'companies' END;
    v_after := 0;
    LOOP
      EXIT WHEN v_seen >= v_limit OR clock_timestamp() >= v_end;
      v_took := clock_timestamp();
      SELECT ARRAY_AGG(x.id), ARRAY_AGG(DISTINCT x.sellton_id), MAX(x.id) INTO v_links, v_ids, v_after FROM (
        SELECT e.id, e.sellton_id FROM public.crm_external_ids e
        WHERE e.organization_id = p_organization_id AND e.created_run_id = v_import.run_id AND e.object = v_object AND e.id > v_after
        ORDER BY e.id LIMIT LEAST(v_part, v_limit - v_seen)) x;
      EXIT WHEN v_links IS NULL;
      v_seen := v_seen + CARDINALITY(v_links);

      -- a record somebody deleted since is not kept, its link goes (515)
      EXECUTE FORMAT('SELECT ARRAY_AGG(e.id) FROM public.crm_external_ids e WHERE e.id = ANY ($1)
                        AND NOT EXISTS (SELECT 1 FROM public.%I r WHERE r.id = e.sellton_id)', v_table) INTO v_gone USING v_links;
      -- in the order of their id, so that two that hold parts of the same records do not wait for each other. One somebody holds
      -- at this moment is left for a later call: it is being changed
      EXECUTE FORMAT('SELECT ARRAY_AGG(x.id) FROM (SELECT r.id FROM public.%I r WHERE r.id = ANY ($1) ORDER BY r.id
                        FOR UPDATE SKIP LOCKED) x', v_table) INTO v_free USING v_ids;
      v_free := COALESCE(v_free, '{}');
      BEGIN
        v_go := public.crm_undo_delete(v_import, v_object, v_free);
      EXCEPTION
      WHEN deadlock_detected OR serialization_failure OR lock_not_available THEN
        v_go := '{}';     -- somebody was in the way: these are for the next call
        v_free := '{}';
      WHEN OTHERS THEN
        -- one of them cannot go (something holds it, a trigger refuses): one by one, and that one is kept
        v_go := '{}';
        FOREACH v_id IN ARRAY v_free LOOP
          BEGIN
            v_go := v_go || public.crm_undo_delete(v_import, v_object, ARRAY[v_id]);
          EXCEPTION
          WHEN deadlock_detected OR serialization_failure OR lock_not_available THEN
            v_free := ARRAY_REMOVE(v_free, v_id);
          WHEN OTHERS THEN
            v_errors := v_errors + 1;
            RAISE WARNING 'crm_undo_import(%): % % kept: % %', p_import_id, v_object, v_id, SQLSTATE, SQLERRM;
          END;
        END LOOP;
      END;
      v_n := CARDINALITY(v_go);
      IF v_object = 'deal' THEN v_deals := v_deals + v_n;
      ELSIF v_object = 'person' THEN v_contacts := v_contacts + v_n;
      ELSE v_companies := v_companies + v_n;
      END IF;

      -- kept for good: the link stays, without the import's mark, so the next call does not look at it again. Gone: the link
      -- goes too (the delete took a file's own already), so a later import makes the record again
      UPDATE public.crm_external_ids e SET created_run_id = NULL, updated_at = NOW()
      WHERE e.id = ANY (v_links) AND e.sellton_id = ANY (v_free) AND e.sellton_id <> ALL (v_go);
      GET DIAGNOSTICS v_n = ROW_COUNT;
      v_kept := v_kept + v_n;
      DELETE FROM public.crm_external_ids e
      WHERE e.id = ANY (v_links) AND (e.sellton_id = ANY (v_go) OR e.id = ANY (COALESCE(v_gone, '{}')));

      -- a part that took long is followed by a smaller one
      IF clock_timestamp() - v_took > interval '1 second' THEN
        v_part := GREATEST(v_part / 4, 1);
      ELSIF clock_timestamp() - v_took < interval '200 milliseconds' THEN
        v_part := LEAST(v_part * 2, 400);
      END IF;
    END LOOP;
    -- the next object only when this one is through
    v_more := EXISTS (SELECT 1 FROM public.crm_external_ids e WHERE e.organization_id = p_organization_id
                        AND e.created_run_id = v_import.run_id AND e.object = v_object);
    EXIT WHEN v_more;
  END LOOP;

  IF v_more THEN
    v_left := public.crm_undo_left(p_organization_id, v_import.run_id);
  END IF;
  v_counts := COALESCE(v_import.counts->'undo', '{}'::JSONB);
  v_counts := JSONB_BUILD_OBJECT(
    'deals', COALESCE((v_counts->>'deals')::INTEGER, 0) + v_deals,
    'contacts', COALESCE((v_counts->>'contacts')::INTEGER, 0) + v_contacts,
    'companies', COALESCE((v_counts->>'companies')::INTEGER, 0) + v_companies,
    'kept', COALESCE((v_counts->>'kept')::INTEGER, 0) + v_kept
  ) || CASE WHEN v_more THEN JSONB_BUILD_OBJECT('left', v_left) ELSE '{}'::JSONB END
    || CASE WHEN v_errors + COALESCE((v_counts->>'errors')::INTEGER, 0) > 0
            THEN JSONB_BUILD_OBJECT('errors', v_errors + COALESCE((v_counts->>'errors')::INTEGER, 0)) ELSE '{}'::JSONB END;
  UPDATE public.crm_imports i
  SET counts = i.counts || JSONB_BUILD_OBJECT('undo', v_counts),
      status = CASE WHEN v_more THEN 'undoing' ELSE 'undone' END,
      undone_at = CASE WHEN v_more THEN i.undone_at ELSE NOW() END,
      error_code = CASE WHEN LEFT(i.error_code, 5) = 'undo_' THEN NULL ELSE i.error_code END,   -- this part went well
      updated_at = NOW()
  WHERE i.id = p_import_id;

  RETURN JSONB_BUILD_OBJECT('deals', v_deals, 'contacts', v_contacts, 'companies', v_companies, 'kept', v_kept,
                            'done', NOT v_more) || CASE WHEN v_more THEN JSONB_BUILD_OBJECT('left', v_left) ELSE '{}'::JSONB END;
END;
$$;

COMMENT ON FUNCTION public.crm_undo_import(TEXT, UUID, INTEGER) IS
  '485, 515, 518: undo an import, done or failed, within its window: deletes only records the import''s run created (crm_external_ids.created_run_id) and that nothing touched since; at most p_limit records and about 3 seconds a call; repeat until done. Under way: status undoing.';

-- 3. An undo nobody goes on with: one call for the one that waits longest ---------------------
CREATE OR REPLACE FUNCTION public.crm_continue_undos()
RETURNS integer
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = public, pg_temp
AS $$
DECLARE
  v RECORD;
  v_n integer := 0;
BEGIN
  FOR v IN SELECT i.id, i.organization_id FROM public.crm_imports i
            WHERE i.status = 'undoing' AND i.updated_at < now() - interval '1 minute'
            ORDER BY i.updated_at LIMIT 1 FOR UPDATE SKIP LOCKED LOOP
    BEGIN
      PERFORM public.crm_undo_import(v.organization_id, v.id, 5000);
      v_n := v_n + 1;
    EXCEPTION WHEN OTHERS THEN
      RAISE WARNING 'crm_continue_undos(%): % %', v.id, SQLSTATE, SQLERRM;
      -- shown; the others first
      UPDATE public.crm_imports SET updated_at = now(), error_code = 'undo_' || SQLSTATE WHERE id = v.id;
    END;
  END LOOP;
  RETURN v_n;
END;
$$;
REVOKE ALL ON FUNCTION public.crm_undo_check(text, uuid) FROM PUBLIC, anon, authenticated;
REVOKE ALL ON FUNCTION public.crm_undo_left(text, uuid) FROM PUBLIC, anon, authenticated;
REVOKE ALL ON FUNCTION public.crm_undo_delete(public.crm_imports, text, uuid[]) FROM PUBLIC, anon, authenticated;
REVOKE ALL ON FUNCTION public.crm_import_not_while_undoing() FROM PUBLIC, anon, authenticated;
REVOKE ALL ON FUNCTION public.crm_begin_undo(text, uuid) FROM PUBLIC, anon, authenticated;
REVOKE ALL ON FUNCTION public.crm_end_undo(text, uuid) FROM PUBLIC, anon, authenticated;
GRANT EXECUTE ON FUNCTION public.crm_begin_undo(text, uuid) TO service_role;
GRANT EXECUTE ON FUNCTION public.crm_end_undo(text, uuid) TO service_role;
REVOKE ALL ON FUNCTION public.crm_continue_undos() FROM PUBLIC, anon, authenticated;
REVOKE ALL ON FUNCTION public.crm_import_part_end(jsonb, timestamptz, timestamptz) FROM PUBLIC, anon, authenticated;
GRANT EXECUTE ON FUNCTION public.crm_continue_undos() TO service_role;
GRANT EXECUTE ON FUNCTION public.crm_import_part_end(jsonb, timestamptz, timestamptz) TO service_role;

DO $$
BEGIN
  IF to_regnamespace('cron') IS NOT NULL THEN
    IF EXISTS (SELECT 1 FROM cron.job WHERE jobname = 'sellton-crm-undos') THEN
      PERFORM cron.unschedule('sellton-crm-undos');
    END IF;
    PERFORM cron.schedule('sellton-crm-undos', '* * * * *', 'SELECT public.crm_continue_undos()');
  END IF;
END;
$$;

-- 4. The deals of a page: 515's body ---------------------------------------------------------------------------------------------
-- More keys of a row: `row` (its number in the file), `own_id` (the id it gives its deal), `sellton_id` (that id, when it may be a
-- Sellton deal's), `person_named` (it names a person). More skip reasons: deal_already_there (its Sellton id, or the same row of the
-- same bytes), closed_deal_exists (everything equal), same_key_in_file, bad_sellton_id. A deal that was made and looks like another
-- is answered with that one (existing_deal_id).
CREATE OR REPLACE FUNCTION public.crm_import_deals(
  p_organization_id TEXT,
  p_import_id UUID,
  p_rows JSONB
)
RETURNS TABLE (key TEXT, deal_id UUID, created BOOLEAN, skip_reason TEXT, existing_deal_id UUID)
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = public, pg_temp
AS $$
#variable_conflict use_column
DECLARE
  v_import public.crm_imports;
  v_follow BOOLEAN;
  v_default_currency TEXT;
  r JSONB;
  v_key TEXT;
  v_company UUID;
  v_pipeline UUID;
  v_stage_id UUID;
  v_meaning TEXT;
  v_status TEXT;
  v_stage TEXT;
  v_currency TEXT;
  v_amount NUMERIC;
  v_owner TEXT;
  v_main UUID;
  v_existing UUID;
  v_deal UUID;
  v_closed TIMESTAMPTZ;
  v_reason UUID;
  v_reason_code TEXT;
  v_state TEXT;
  v_detail TEXT;
  v_pos INTEGER;
  v_line JSONB;
  v_connection UUID;
  v_before UUID;
  v_before_run UUID;
  v_twins TEXT[];
  v_name TEXT;
  v_own UUID;
  v_undoing UUID[];
  v_seen TEXT[] := '{}';
  v_own_id TEXT;
  v_like UUID;
  v_old_suppress TEXT := current_setting('app.crm_suppress_notifications', TRUE);
BEGIN
  SELECT * INTO v_import FROM public.crm_imports i
  WHERE i.id = p_import_id AND i.organization_id = p_organization_id;
  IF NOT FOUND OR v_import.kind <> 'import' OR v_import.object <> 'deal' THEN
    RAISE EXCEPTION 'Import not found' USING ERRCODE = 'P0002', DETAIL = 'import_not_found';
  END IF;
  IF v_import.status <> 'running' THEN
    RAISE EXCEPTION 'The import is not running' USING ERRCODE = '22023', DETAIL = 'import_not_running';
  END IF;
  IF JSONB_TYPEOF(COALESCE(p_rows, '[]'::JSONB)) <> 'array' OR JSONB_ARRAY_LENGTH(COALESCE(p_rows, '[]'::JSONB)) > 1000 THEN
    RAISE EXCEPTION 'At most 1000 rows a call' USING ERRCODE = '22023', DETAIL = 'too_many_rows';
  END IF;

  SELECT sr.connection_id INTO v_connection FROM public.crm_sync_runs sr
  WHERE sr.id = v_import.run_id AND sr.organization_id = p_organization_id;

  -- 518: the imports of the same file (the same bytes) before this one
  IF v_import.file_sha256 IS NOT NULL THEN
    SELECT ARRAY_AGG(t.id::TEXT) INTO v_twins FROM (
      SELECT i.id FROM public.crm_imports i
      WHERE i.organization_id = p_organization_id AND i.file_sha256 = v_import.file_sha256 AND i.kind = 'import' AND i.id <> p_import_id
      ORDER BY i.created_at DESC LIMIT 100) t;
  END IF;
  -- 518: what an undo under way is about to take is not there
  SELECT COALESCE(ARRAY_AGG(i.run_id), '{}') INTO v_undoing FROM public.crm_imports i
  WHERE i.organization_id = p_organization_id AND i.status = 'undoing' AND i.run_id IS NOT NULL;

  v_follow := COALESCE((v_import.options->>'start_follow_ups')::BOOLEAN, FALSE);
  SELECT os.default_deal_currency INTO v_default_currency
  FROM public.organization_settings os WHERE os.organization_id = p_organization_id LIMIT 1;

  PERFORM SET_CONFIG('app.crm_suppress_notifications', 'true', TRUE);
  PERFORM SET_CONFIG('app.crm_actor', 'system', TRUE);

  FOR r IN SELECT value FROM JSONB_ARRAY_ELEMENTS(COALESCE(p_rows, '[]'::JSONB)) LOOP
    v_key := r->>'key';
    v_existing := NULL;
    v_deal := NULL;

    -- 515: the deal of this row was made by a call whose answer was lost: it is answered again, never made again
    v_like := NULL;
    v_own := NULL;
    v_own_id := NULLIF(BTRIM(r->>'own_id'), '');
    -- 518: two rows of one call with one key are never one answer
    IF v_key IS NOT NULL AND v_key = ANY (v_seen) THEN
      key := v_key; deal_id := NULL; created := FALSE; skip_reason := 'same_key_in_file'; existing_deal_id := NULL;
      RETURN NEXT; CONTINUE;
    END IF;
    v_seen := v_seen || v_key;
    IF NULLIF(BTRIM(r->>'sellton_id'), '') IS NOT NULL THEN
      IF BTRIM(r->>'sellton_id') !~* '^[0-9a-f]{8}-([0-9a-f]{4}-){3}[0-9a-f]{12}$' THEN
        key := v_key; deal_id := NULL; created := FALSE; skip_reason := 'bad_sellton_id'; existing_deal_id := NULL;
        RETURN NEXT; CONTINUE;
      END IF;
      v_own := BTRIM(r->>'sellton_id')::UUID;
    END IF;

    v_before := NULL;
    SELECT e.sellton_id, e.created_run_id INTO v_before, v_before_run FROM public.crm_external_ids e
    WHERE e.connection_id = v_connection AND e.object = 'deal' AND e.remote_id = v_key AND e.tombstoned_at IS NULL;
    IF v_before IS NOT NULL AND v_before_run = v_import.run_id THEN
      key := v_key; deal_id := v_before; created := TRUE; skip_reason := NULL; existing_deal_id := NULL;
      RETURN NEXT; CONTINUE;
    END IF;
    -- 518: the row was the repeat of a deal, and the call comes again
    v_before := NULL;
    SELECT p.deal_id INTO v_before FROM public.crm_import_repeats p WHERE p.import_id = p_import_id AND p.key = v_key;
    -- (i) the Sellton deal the row names (an export)
    IF v_before IS NULL AND v_own IS NOT NULL THEN
      SELECT d.id INTO v_before FROM public.deals d
      WHERE d.id = v_own AND d.organization_id = p_organization_id
        AND NOT EXISTS (SELECT 1 FROM public.crm_external_ids e WHERE e.organization_id = p_organization_id AND e.object = 'deal'
                          AND e.sellton_id = d.id AND e.created_run_id = ANY (v_undoing));
    END IF;
    -- (ii) the same row of the same bytes, and its deal is still there
    IF v_before IS NULL AND v_twins IS NOT NULL AND NULLIF(r->>'row', '') IS NOT NULL THEN
      SELECT t.deal_id INTO v_before FROM (
        SELECT e.sellton_id AS deal_id FROM public.crm_external_ids e
         WHERE e.connection_id = v_connection AND e.object = 'deal'
           AND e.remote_id = ANY (SELECT t.id || ':' || (r->>'row') FROM UNNEST(v_twins) AS t(id))
        UNION ALL
        SELECT p.deal_id FROM public.crm_import_repeats p
         WHERE (p.import_id, p.key) IN (SELECT t.id::UUID, t.id || ':' || (r->>'row') FROM UNNEST(v_twins) AS t(id))) t
      JOIN public.deals d ON d.id = t.deal_id AND d.organization_id = p_organization_id
      WHERE NOT EXISTS (SELECT 1 FROM public.crm_external_ids e WHERE e.organization_id = p_organization_id AND e.object = 'deal'
                          AND e.sellton_id = d.id AND e.created_run_id = ANY (v_undoing))
      LIMIT 1;
    END IF;
    IF v_before IS NOT NULL THEN
      INSERT INTO public.crm_import_repeats (import_id, key, deal_id) VALUES (p_import_id, v_key, v_before) ON CONFLICT DO NOTHING;
      key := v_key; deal_id := NULL; created := FALSE; skip_reason := 'deal_already_there'; existing_deal_id := v_before;
      RETURN NEXT; CONTINUE;
    END IF;

    v_company := NULLIF(r->>'company_id', '')::UUID;
    IF v_company IS NULL OR NOT EXISTS (
      SELECT 1 FROM public.companies c WHERE c.id = v_company AND c.organization_id = p_organization_id
    ) THEN
      key := v_key; deal_id := NULL; created := FALSE; skip_reason := 'company_not_found'; existing_deal_id := NULL;
      RETURN NEXT; CONTINUE;
    END IF;

    v_pipeline := COALESCE(NULLIF(r->>'pipeline_id', '')::UUID, public.ensure_crm_default_pipeline(p_organization_id));
    IF NOT EXISTS (SELECT 1 FROM public.pipelines p WHERE p.id = v_pipeline AND p.organization_id = p_organization_id) THEN
      key := v_key; deal_id := NULL; created := FALSE; skip_reason := 'pipeline_not_found'; existing_deal_id := NULL;
      RETURN NEXT; CONTINUE;
    END IF;

    v_status := LOWER(COALESCE(NULLIF(BTRIM(r->>'status'), ''), 'open'));
    IF v_status NOT IN ('open', 'won', 'lost') THEN
      key := v_key; deal_id := NULL; created := FALSE; skip_reason := 'bad_status'; existing_deal_id := NULL;
      RETURN NEXT; CONTINUE;
    END IF;

    v_stage_id := NULLIF(r->>'pipeline_stage_id', '')::UUID;
    v_meaning := NULL;
    IF v_stage_id IS NOT NULL THEN
      SELECT s.meaning INTO v_meaning FROM public.pipeline_stages s
      WHERE s.id = v_stage_id AND s.pipeline_id = v_pipeline AND s.organization_id = p_organization_id;
      IF v_meaning IS NULL THEN
        key := v_key; deal_id := NULL; created := FALSE; skip_reason := 'stage_not_in_pipeline'; existing_deal_id := NULL;
        RETURN NEXT; CONTINUE;
      END IF;
    END IF;
    v_stage := CASE v_status WHEN 'won' THEN 'WON' WHEN 'lost' THEN 'LOST'
                             ELSE COALESCE(public.crm_meaning_stage(v_meaning), 'LEAD') END;

    v_currency := UPPER(COALESCE(NULLIF(BTRIM(r->>'currency'), ''), v_default_currency, 'USD'));
    IF v_currency !~ '^[A-Z]{3}$' THEN
      key := v_key; deal_id := NULL; created := FALSE; skip_reason := 'bad_currency'; existing_deal_id := NULL;
      RETURN NEXT; CONTINUE;
    END IF;
    BEGIN
      v_amount := NULLIF(r->>'amount', '')::NUMERIC;
    EXCEPTION WHEN OTHERS THEN
      v_amount := -1;
    END;
    IF v_amount IS NOT NULL AND v_amount < 0 THEN
      key := v_key; deal_id := NULL; created := FALSE; skip_reason := 'bad_amount'; existing_deal_id := NULL;
      RETURN NEXT; CONTINUE;
    END IF;

    IF v_status = 'open' THEN
      SELECT d.id INTO v_existing FROM public.deals d
      WHERE d.organization_id = p_organization_id AND d.company_id = v_company
        AND d.pipeline_id = v_pipeline AND d.closed_at IS NULL
      LIMIT 1;
      IF v_existing IS NOT NULL THEN
        key := v_key; deal_id := NULL; created := FALSE; skip_reason := 'open_deal_in_pipeline';
        existing_deal_id := v_existing;
        RETURN NEXT; CONTINUE;
      END IF;
    END IF;

    -- the owner: a workspace member, else the importing user when a member, else none
    v_owner := NULLIF(r->>'owner_user_id', '');
    IF v_owner IS NULL OR NOT EXISTS (
      SELECT 1 FROM public.user_organizations uo WHERE uo.organization_id = p_organization_id AND uo.user_id = v_owner
    ) THEN
      v_owner := (SELECT uo.user_id FROM public.user_organizations uo
                  WHERE uo.organization_id = p_organization_id AND uo.user_id = v_import.created_by LIMIT 1);
    END IF;

    -- the main person: the first of the row's people who is linked to the company
    SELECT x.id INTO v_main
    FROM JSONB_ARRAY_ELEMENTS_TEXT(COALESCE(r->'contact_ids', '[]'::JSONB)) WITH ORDINALITY AS x(id, n)
    JOIN public.company_contacts cc
      ON cc.contact_id = x.id::UUID AND cc.company_id = v_company AND cc.organization_id = p_organization_id
    ORDER BY x.n LIMIT 1;

    v_closed := CASE WHEN v_status = 'open' THEN NULL
                     ELSE COALESCE(NULLIF(r->>'closed_at', '')::TIMESTAMPTZ, NOW()) END;
    -- 518 (iii): everything the row says is equal to a deal that is there, and no other row of this import is that deal. A row
    -- without a name or a close date, or whose person could not be found, says too little: it is made.
    v_name := NULLIF(BTRIM(r->>'name'), '');
    v_existing := NULL;
    IF v_status <> 'open' AND v_name IS NOT NULL AND NULLIF(r->>'closed_at', '') IS NOT NULL
       AND NOT (v_main IS NULL AND COALESCE(r->>'person_named', '') = 'true') THEN
      SELECT d.id INTO v_existing FROM public.deals d
      WHERE d.organization_id = p_organization_id AND d.company_id = v_company AND d.pipeline_id = v_pipeline AND d.stage = v_stage
        AND d.name = v_name AND d.primary_contact_id IS NOT DISTINCT FROM v_main
        AND d.amount IS NOT DISTINCT FROM v_amount AND d.currency = v_currency
        AND (d.closed_at AT TIME ZONE 'UTC')::DATE = (v_closed AT TIME ZONE 'UTC')::DATE
        -- made by this import, or about to go: not there. Another row's, of the same bytes: that row's
        AND NOT EXISTS (SELECT 1 FROM public.crm_external_ids e WHERE e.organization_id = p_organization_id AND e.object = 'deal'
                          AND e.sellton_id = d.id AND (e.created_run_id = v_import.run_id OR e.created_run_id = ANY (v_undoing)
                                                       OR SPLIT_PART(e.remote_id, ':', 1) = ANY (COALESCE(v_twins, '{}'))))
        AND NOT EXISTS (SELECT 1 FROM public.crm_import_repeats p WHERE p.deal_id = d.id
                          AND (p.import_id = p_import_id OR p.import_id::TEXT = ANY (COALESCE(v_twins, '{}'))))
        AND v_own_id IS NOT DISTINCT FROM (
          SELECT CASE WHEN BOOL_OR(e.own_id = v_own_id) THEN v_own_id ELSE MIN(e.own_id) END FROM public.crm_external_ids e
           WHERE e.organization_id = p_organization_id AND e.object = 'deal' AND e.sellton_id = d.id)
      ORDER BY d.created_at, d.id LIMIT 1;
      IF v_existing IS NOT NULL THEN
        INSERT INTO public.crm_import_repeats (import_id, key, deal_id) VALUES (p_import_id, v_key, v_existing) ON CONFLICT DO NOTHING;
        key := v_key; deal_id := NULL; created := FALSE; skip_reason := 'closed_deal_exists'; existing_deal_id := v_existing;
        RETURN NEXT; CONTINUE;
      END IF;
    END IF;
    -- what it looks like, to be told: the same id; or the same company, pipeline, name and won or lost on the same day (or with no
    -- day of its own), unless both have an id, and they differ
    IF v_own_id IS NOT NULL THEN
      SELECT d.id INTO v_like FROM public.crm_external_ids e JOIN public.deals d ON d.id = e.sellton_id AND d.organization_id = p_organization_id
      WHERE e.connection_id = v_connection AND md5(e.own_id) = md5(v_own_id) AND e.own_id = v_own_id AND e.object = 'deal'
      LIMIT 1;   -- any of them: a file that counts its rows gives every import the same ids
    END IF;
    IF v_like IS NULL AND v_status <> 'open' AND v_name IS NOT NULL THEN
      SELECT d.id INTO v_like FROM public.deals d
      WHERE d.organization_id = p_organization_id AND d.company_id = v_company AND d.pipeline_id = v_pipeline AND d.stage = v_stage
        AND LOWER(BTRIM(d.name)) = LOWER(v_name)
        AND (NULLIF(r->>'closed_at', '') IS NULL OR (d.closed_at AT TIME ZONE 'UTC')::DATE = (v_closed AT TIME ZONE 'UTC')::DATE)
        AND NOT EXISTS (SELECT 1 FROM public.crm_external_ids e WHERE e.organization_id = p_organization_id AND e.object = 'deal'
                          AND e.sellton_id = d.id AND (e.created_run_id = v_import.run_id OR e.created_run_id = ANY (v_undoing)
                                                       OR (v_own_id IS NOT NULL AND e.own_id IS NOT NULL AND e.own_id <> v_own_id)))
      ORDER BY d.created_at, d.id LIMIT 1;
    END IF;

    v_reason := NULL; v_reason_code := NULL;
    IF v_status <> 'open' AND NULLIF(r->>'close_reason_id', '') IS NOT NULL THEN
      SELECT cr.id, cr.code INTO v_reason, v_reason_code FROM public.close_reasons cr
      WHERE cr.id = (r->>'close_reason_id')::UUID AND cr.organization_id = p_organization_id AND cr.outcome = v_status;
    END IF;

    BEGIN
      INSERT INTO public.deals (
        organization_id, company_id, primary_contact_id, owner_user_id, name, stage, amount, currency,
        creation_source, source_kind, nurture_enabled, pipeline_id, pipeline_stage_id, expected_close_date,
        closed_at, closed_by, close_reason_id, close_reason_code, close_reason_text, close_competitor,
        created_at, stage_updated_at, last_activity_at
      ) VALUES (
        p_organization_id, v_company, v_main, v_owner,
        COALESCE(NULLIF(BTRIM(r->>'name'), ''), (SELECT c.name FROM public.companies c WHERE c.id = v_company)),
        v_stage, v_amount, v_currency, 'manual', 'import', v_follow, v_pipeline,
        v_stage_id,
        NULLIF(r->>'expected_close_date', '')::DATE,
        v_closed, CASE WHEN v_status = 'open' THEN NULL ELSE 'import' END,
        v_reason, v_reason_code,
        CASE WHEN v_status = 'open' THEN NULL ELSE LEFT(NULLIF(BTRIM(r->>'close_reason_text'), ''), 2000) END,
        CASE WHEN v_status = 'open' THEN NULL ELSE LEFT(NULLIF(BTRIM(r->>'close_competitor'), ''), 200) END,
        COALESCE(NULLIF(r->>'created_at', '')::TIMESTAMPTZ, NOW()),
        COALESCE(v_closed, NOW()), COALESCE(v_closed, NULLIF(r->>'created_at', '')::TIMESTAMPTZ, NOW())
      )
      RETURNING id INTO v_deal;

      INSERT INTO public.deal_people (deal_id, organization_id, contact_id, role, added_by)
      SELECT v_deal, p_organization_id, ct.id, 'other', 'import'
      FROM (SELECT DISTINCT x.id::UUID AS id
            FROM JSONB_ARRAY_ELEMENTS_TEXT(COALESCE(r->'contact_ids', '[]'::JSONB)) AS x(id)) wanted
      JOIN public.contacts ct ON ct.id = wanted.id AND ct.organization_id = p_organization_id
      -- 460's main-person trigger has already added the main person as 'system': the import made that row too
      ON CONFLICT (deal_id, contact_id) DO UPDATE SET added_by = 'import' WHERE deal_people.added_by = 'system';

      INSERT INTO public.deal_label_links (deal_id, label_id, organization_id)
      SELECT v_deal, l.id, p_organization_id
      FROM (SELECT DISTINCT x.id::UUID AS id
            FROM JSONB_ARRAY_ELEMENTS_TEXT(COALESCE(r->'label_ids', '[]'::JSONB)) AS x(id)) wanted
      JOIN public.deal_labels l ON l.id = wanted.id AND l.organization_id = p_organization_id
      ON CONFLICT DO NOTHING;

      v_pos := 0;
      FOR v_line IN SELECT value FROM JSONB_ARRAY_ELEMENTS(COALESCE(r->'lines', '[]'::JSONB)) LOOP
        INSERT INTO public.deal_lines (organization_id, deal_id, offer_id, name, quantity, unit_price, position)
        SELECT p_organization_id, v_deal, o.id, COALESCE(NULLIF(BTRIM(v_line->>'name'), ''), o.name),
               COALESCE(NULLIF(v_line->>'quantity', '')::NUMERIC, 1),
               COALESCE(NULLIF(v_line->>'unit_price', '')::NUMERIC, o.price, 0), v_pos
        FROM public.offers o
        WHERE o.id = NULLIF(v_line->>'offer_id', '')::UUID AND o.organization_id = p_organization_id;
        v_pos := v_pos + 1;
      END LOOP;

      IF NULLIF(BTRIM(r->>'note'), '') IS NOT NULL THEN
        INSERT INTO public.deal_activities (deal_id, organization_id, activity_type, actor, contact_id, title, metadata,
                                            bumps_last_activity)
        VALUES (v_deal, p_organization_id, 'note', 'system', v_main, 'Note added',
                JSONB_BUILD_OBJECT('content', LEFT(BTRIM(r->>'note'), 10000), 'import_id', p_import_id), FALSE);
      END IF;

      -- 515: the link in the same write as the deal
      IF v_connection IS NOT NULL AND v_key IS NOT NULL THEN
        INSERT INTO public.crm_external_ids (organization_id, connection_id, object, sellton_id, remote_id, created_run_id,
                                             last_pulled_at, own_id)
        VALUES (p_organization_id, v_connection, 'deal', v_deal, v_key, v_import.run_id, NOW(), v_own_id)
        ON CONFLICT (connection_id, object, remote_id) DO UPDATE
          SET sellton_id = EXCLUDED.sellton_id, created_run_id = EXCLUDED.created_run_id, own_id = EXCLUDED.own_id, updated_at = NOW();
      END IF;

      key := v_key; deal_id := v_deal; created := TRUE; skip_reason := NULL; existing_deal_id := v_like;
      RETURN NEXT;
    EXCEPTION WHEN OTHERS THEN
      GET STACKED DIAGNOSTICS v_state = RETURNED_SQLSTATE, v_detail = PG_EXCEPTION_DETAIL;
      -- 518: somebody was in the way: the page is tried again, no row of it is refused for that
      IF v_state IN ('40P01', '40001', '55P03') THEN RAISE; END IF;
      key := v_key; deal_id := NULL; created := FALSE;
      skip_reason := CASE WHEN v_state = '23505' THEN 'open_deal_in_pipeline'
                          ELSE LEFT('refused:' || v_state || ':' || COALESCE(v_detail, ''), 120) END;
      existing_deal_id := NULL;
      RETURN NEXT;
    END;
  END LOOP;

  PERFORM SET_CONFIG('app.crm_suppress_notifications', COALESCE(v_old_suppress, ''), TRUE);
END;
$$;
