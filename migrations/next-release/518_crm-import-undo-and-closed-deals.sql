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
--              3. crm_continue_undos (pg_cron, every minute): an undo nobody goes on with is ended.
--            F2. The same file again made its closed deals a second time.
--              4. crm_import_deals (485, 515), same signature. A row that names its deal (its own id, or a Sellton deal id), the same
--                 row of the same file (crm_imports.file_sha256), or a closed deal of the same company, main person, name,
--                 pipeline, won or lost and close day is not made again. A closed row without a close date is made.
-- Projects:  selltonai-database/supabase (owner); selltonai-modal (the csv_import job: file_sha256, `row`, `occurrence`,
--            `sellton_id`); selltonai (the import page: the status 'undoing', the preview's count).
-- Contract:  One column, one status, two functions, indexes; two functions replaced with the same signature. CONTRACT_CRM 9.16.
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
  v_part INTEGER := 100;
  v_took TIMESTAMPTZ;
  v_object TEXT;
  v_links BIGINT[];
  v_gone BIGINT[];
  v_kept_links BIGINT[];
  v_ids UUID[];
  v_go UUID[];
  v_id UUID;
  v_n INTEGER;
  v_seen INTEGER := 0;
  v_deals INTEGER := 0;
  v_contacts INTEGER := 0;
  v_companies INTEGER := 0;
  v_kept INTEGER := 0;
  v_more BOOLEAN := FALSE;
  v_left INTEGER := 0;
  v_counts JSONB;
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
    RETURN JSONB_BUILD_OBJECT('deals', 0, 'contacts', 0, 'companies', 0, 'kept', 0, 'done', TRUE);
  END IF;
  IF v_import.status NOT IN ('done', 'failed', 'undoing') OR v_import.run_id IS NULL OR v_import.finished_at IS NULL THEN
    RAISE EXCEPTION 'The import has not finished' USING ERRCODE = '22023', DETAIL = 'import_not_done';
  END IF;
  -- an undo that has begun is ended, also after the window
  IF v_import.status <> 'undoing' AND (v_import.undo_until IS NULL OR NOW() > v_import.undo_until) THEN
    RAISE EXCEPTION 'The undo window of this import has closed' USING ERRCODE = '22023', DETAIL = 'undo_window_closed';
  END IF;

  PERFORM SET_CONFIG('app.crm_suppress_notifications', 'true', TRUE);

  -- deals, then people, then companies: a company is only free once its deals and people are gone
  FOREACH v_object IN ARRAY ARRAY['deal', 'person', 'company'] LOOP
    LOOP
      EXIT WHEN v_seen >= v_limit OR clock_timestamp() >= v_end;
      v_took := clock_timestamp();
      SELECT ARRAY_AGG(x.id), ARRAY_AGG(x.sellton_id) INTO v_links, v_ids FROM (
        SELECT e.id, e.sellton_id FROM public.crm_external_ids e
        WHERE e.organization_id = p_organization_id AND e.created_run_id = v_import.run_id AND e.object = v_object
        ORDER BY e.id LIMIT LEAST(v_part, v_limit - v_seen)) x;
      EXIT WHEN v_links IS NULL;
      v_seen := v_seen + CARDINALITY(v_links);

      -- a record somebody deleted since is not kept, its link goes (515)
      -- what may go: untouched since the part that made it had ended (515: not since the last part), and in no other use
      IF v_object = 'deal' THEN
        SELECT ARRAY_AGG(l.link_id) FILTER (WHERE d.id IS NULL),
               ARRAY_AGG(DISTINCT d.id) FILTER (WHERE d.organization_id = p_organization_id AND d.updated_at <= l.since)
          INTO v_gone, v_go
        FROM (SELECT e.id AS link_id, e.sellton_id, public.crm_import_part_end(v_import.restarts, v_import.finished_at, e.created_at) AS since
              FROM public.crm_external_ids e WHERE e.id = ANY (v_links)) l
        LEFT JOIN public.deals d ON d.id = l.sellton_id;
      ELSIF v_object = 'person' THEN
        SELECT ARRAY_AGG(l.link_id) FILTER (WHERE c.id IS NULL),
               ARRAY_AGG(DISTINCT c.id) FILTER (WHERE c.organization_id = p_organization_id AND c.updated_at <= l.since
                 AND NOT EXISTS (SELECT 1 FROM public.campaign_contacts cc WHERE cc.contact_id = c.id)
                 AND NOT EXISTS (SELECT 1 FROM public.deal_people dp WHERE dp.contact_id = c.id)
                 AND NOT EXISTS (SELECT 1 FROM public.deals d WHERE d.primary_contact_id = c.id))
          INTO v_gone, v_go
        FROM (SELECT e.id AS link_id, e.sellton_id, public.crm_import_part_end(v_import.restarts, v_import.finished_at, e.created_at) AS since
              FROM public.crm_external_ids e WHERE e.id = ANY (v_links)) l
        LEFT JOIN public.contacts c ON c.id = l.sellton_id;
      ELSE
        SELECT ARRAY_AGG(l.link_id) FILTER (WHERE c.id IS NULL),
               ARRAY_AGG(DISTINCT c.id) FILTER (WHERE c.organization_id = p_organization_id AND c.updated_at <= l.since
                 AND NOT EXISTS (SELECT 1 FROM public.deals d WHERE d.company_id = c.id)
                 AND NOT EXISTS (SELECT 1 FROM public.company_contacts cc WHERE cc.company_id = c.id)
                 AND NOT EXISTS (SELECT 1 FROM public.campaign_companies cc WHERE cc.company_id = c.id))
          INTO v_gone, v_go
        FROM (SELECT e.id AS link_id, e.sellton_id, public.crm_import_part_end(v_import.restarts, v_import.finished_at, e.created_at) AS since
              FROM public.crm_external_ids e WHERE e.id = ANY (v_links)) l
        LEFT JOIN public.companies c ON c.id = l.sellton_id;
      END IF;
      v_go := COALESCE(v_go, '{}');
      v_n := 0;
      BEGIN
        IF v_object = 'deal' THEN
          DELETE FROM public.deals d WHERE d.id = ANY (v_go) AND d.organization_id = p_organization_id;
        ELSIF v_object = 'person' THEN
          DELETE FROM public.contacts c WHERE c.id = ANY (v_go) AND c.organization_id = p_organization_id;
        ELSE
          DELETE FROM public.companies c WHERE c.id = ANY (v_go) AND c.organization_id = p_organization_id;
        END IF;
        GET DIAGNOSTICS v_n = ROW_COUNT;
      EXCEPTION WHEN foreign_key_violation OR restrict_violation THEN
        -- one of them is held by something: one by one, and that one is kept
        v_n := 0;
        FOREACH v_id IN ARRAY v_go LOOP
          BEGIN
            IF v_object = 'deal' THEN
              DELETE FROM public.deals d WHERE d.id = v_id AND d.organization_id = p_organization_id;
            ELSIF v_object = 'person' THEN
              DELETE FROM public.contacts c WHERE c.id = v_id AND c.organization_id = p_organization_id;
            ELSE
              DELETE FROM public.companies c WHERE c.id = v_id AND c.organization_id = p_organization_id;
            END IF;
            v_n := v_n + 1;
          EXCEPTION WHEN foreign_key_violation OR restrict_violation THEN
            v_go := ARRAY_REMOVE(v_go, v_id);
          END;
        END LOOP;
      END;
      IF v_object = 'deal' THEN v_deals := v_deals + v_n;
      ELSIF v_object = 'person' THEN v_contacts := v_contacts + v_n;
      ELSE v_companies := v_companies + v_n;
      END IF;

      -- kept for good: the link stays, without the import's mark, so the next call does not look at it again. Gone: the link
      -- goes too (the delete took a file's own already), so a later import makes the record again
      UPDATE public.crm_external_ids e SET created_run_id = NULL, updated_at = NOW()
      WHERE e.id = ANY (v_links) AND e.sellton_id <> ALL (v_go) AND e.id <> ALL (COALESCE(v_gone, '{}'));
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
    SELECT COUNT(*) INTO v_left FROM public.crm_external_ids e
    WHERE e.organization_id = p_organization_id AND e.created_run_id = v_import.run_id AND e.object IN ('deal', 'person', 'company');
  END IF;
  v_counts := COALESCE(v_import.counts->'undo', '{}'::JSONB);
  v_counts := JSONB_BUILD_OBJECT(
    'deals', COALESCE((v_counts->>'deals')::INTEGER, 0) + v_deals,
    'contacts', COALESCE((v_counts->>'contacts')::INTEGER, 0) + v_contacts,
    'companies', COALESCE((v_counts->>'companies')::INTEGER, 0) + v_companies,
    'kept', COALESCE((v_counts->>'kept')::INTEGER, 0) + v_kept
  ) || CASE WHEN v_more THEN JSONB_BUILD_OBJECT('left', v_left) ELSE '{}'::JSONB END;
  UPDATE public.crm_imports i
  SET counts = i.counts || JSONB_BUILD_OBJECT('undo', v_counts),
      status = CASE WHEN v_more THEN 'undoing' ELSE 'undone' END,
      undone_at = CASE WHEN v_more THEN i.undone_at ELSE NOW() END,
      updated_at = NOW()
  WHERE i.id = p_import_id;

  RETURN JSONB_BUILD_OBJECT('deals', v_deals, 'contacts', v_contacts, 'companies', v_companies, 'kept', v_kept,
                            'done', NOT v_more) || CASE WHEN v_more THEN JSONB_BUILD_OBJECT('left', v_left) ELSE '{}'::JSONB END;
END;
$$;

COMMENT ON FUNCTION public.crm_undo_import(TEXT, UUID, INTEGER) IS
  '485, 515, 518: undo an import, done or failed, within its window: deletes only records the import''s run created (crm_external_ids.created_run_id) and that nothing touched since; at most p_limit records and about 3 seconds a call; repeat until done. Under way: status undoing.';

-- 3. An undo nobody goes on with: one call each for the two that wait longest (a caller that comes back waits for it) ---------------------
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
            ORDER BY i.updated_at LIMIT 2 FOR UPDATE SKIP LOCKED LOOP
    BEGIN
      PERFORM public.crm_undo_import(v.organization_id, v.id, 5000);
      v_n := v_n + 1;
    EXCEPTION WHEN OTHERS THEN
      RAISE WARNING 'crm_continue_undos(%): % %', v.id, SQLSTATE, SQLERRM;
      UPDATE public.crm_imports SET updated_at = now() WHERE id = v.id;   -- the others first
    END;
  END LOOP;
  RETURN v_n;
END;
$$;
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
-- More keys of a row: `row` (its number in the file), `occurrence` (which of the file's equal closed rows it is), `sellton_id`.
-- More skip reasons: deal_already_there, closed_deal_exists (both with the deal).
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
  v_made INTEGER;
  v_name TEXT;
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
    -- (518: or by an earlier import, when the row carries its own id)
    v_before := NULL;
    SELECT e.sellton_id, e.created_run_id INTO v_before, v_before_run FROM public.crm_external_ids e
    WHERE e.connection_id = v_connection AND e.object = 'deal' AND e.remote_id = v_key AND e.tombstoned_at IS NULL;
    IF v_before IS NOT NULL AND v_before_run = v_import.run_id THEN
      key := v_key; deal_id := v_before; created := TRUE; skip_reason := NULL; existing_deal_id := NULL;
      RETURN NEXT; CONTINUE;
    END IF;
    -- 518: the Sellton deal the row names (an export), then the same row of the same file in an earlier import
    IF v_before IS NULL AND NULLIF(r->>'sellton_id', '') IS NOT NULL THEN
      SELECT d.id INTO v_before FROM public.deals d
      WHERE d.id = (r->>'sellton_id')::UUID AND d.organization_id = p_organization_id;
    END IF;
    IF v_before IS NULL AND v_twins IS NOT NULL AND NULLIF(r->>'row', '') IS NOT NULL THEN
      SELECT e.sellton_id INTO v_before FROM public.crm_external_ids e
      JOIN public.deals d ON d.id = e.sellton_id AND d.organization_id = p_organization_id
      WHERE e.connection_id = v_connection AND e.object = 'deal'
        AND e.remote_id = ANY (SELECT t.id || ':' || (r->>'row') FROM UNNEST(v_twins) AS t(id))
      LIMIT 1;
    END IF;
    IF v_before IS NOT NULL THEN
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
    -- 518: a closed deal with a close date of its own is made once: company, main person, name, pipeline, won or lost and the
    -- day. The n-th such row of a file stands for the n-th such deal, so two that are in one file are both made, once. Without a
    -- close date two sales of one kind cannot be told apart: both are made.
    IF v_status <> 'open' AND NULLIF(r->>'closed_at', '') IS NOT NULL THEN
      v_name := LOWER(BTRIM(COALESCE(NULLIF(BTRIM(r->>'name'), ''), (SELECT c.name FROM public.companies c WHERE c.id = v_company))));
      SELECT COUNT(*), (ARRAY_AGG(d.id ORDER BY d.created_at, d.id))[1] INTO v_made, v_existing
      FROM public.deals d
      WHERE d.organization_id = p_organization_id AND d.company_id = v_company AND d.pipeline_id = v_pipeline
        AND d.stage = v_stage AND LOWER(BTRIM(d.name)) = v_name
        AND d.primary_contact_id IS NOT DISTINCT FROM v_main
        AND (d.closed_at AT TIME ZONE 'UTC')::DATE = (v_closed AT TIME ZONE 'UTC')::DATE
        AND NOT EXISTS (SELECT 1 FROM public.crm_external_ids e WHERE e.organization_id = p_organization_id AND e.object = 'deal'
                          AND e.sellton_id = d.id AND e.created_run_id = v_import.run_id);
      IF v_made >= COALESCE(NULLIF(r->>'occurrence', '')::INTEGER, 1) THEN
        key := v_key; deal_id := NULL; created := FALSE; skip_reason := 'closed_deal_exists'; existing_deal_id := v_existing;
        RETURN NEXT; CONTINUE;
      END IF;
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
                                             last_pulled_at)
        VALUES (p_organization_id, v_connection, 'deal', v_deal, v_key, v_import.run_id, NOW())
        ON CONFLICT (connection_id, object, remote_id) DO UPDATE
          SET sellton_id = EXCLUDED.sellton_id, created_run_id = EXCLUDED.created_run_id, updated_at = NOW()
          -- 518: another import made this key's deal in this moment: this one is taken back
          WHERE crm_external_ids.tombstoned_at IS NOT NULL;
        IF NOT FOUND THEN
          RAISE EXCEPTION 'made by another import' USING ERRCODE = '23505', DETAIL = 'deal_already_there';
        END IF;
      END IF;

      key := v_key; deal_id := v_deal; created := TRUE; skip_reason := NULL; existing_deal_id := NULL;
      RETURN NEXT;
    EXCEPTION WHEN OTHERS THEN
      GET STACKED DIAGNOSTICS v_state = RETURNED_SQLSTATE, v_detail = PG_EXCEPTION_DETAIL;
      key := v_key; deal_id := NULL; created := FALSE;
      skip_reason := CASE WHEN v_state = '23505' AND v_detail = 'deal_already_there' THEN 'deal_already_there'
                          WHEN v_state = '23505' THEN 'open_deal_in_pipeline'
                          ELSE LEFT('refused:' || v_state || ':' || COALESCE(v_detail, ''), 120) END;
      existing_deal_id := NULL;
      RETURN NEXT;
    END;
  END LOOP;

  PERFORM SET_CONFIG('app.crm_suppress_notifications', COALESCE(v_old_suppress, ''), TRUE);
END;
$$;
