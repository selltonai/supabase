-- ============================================================
-- Migration: 486_crm-deal-files
-- Date:      2026-12-01
-- Purpose:   CRM build I-14 (A to Z plan section 4 and 10.4; C47, C48, C49; contract 7.1, 9.K-I.5). Files on a deal:
--              1. Table deal_files: one row per file on a deal (kind proposal, contract, notes, other; an optional
--                 "sent on" date; who added it; whether its text is read). The file sits in the storage bucket
--                 organization-files under deal-files/<workspace>/<deal>/ and has NO organization_files row, so the
--                 knowledge base list, the Strategist's document reads, campaign_files and the vector service never
--                 see it (C47). At most 20 files per deal and 20 MB each (C48), checked here.
--              2. Table deal_file_chunks: the file's text cut into chunks (Modal, job kind deal_file_read), with a
--                 'simple' full text vector, searched inside one deal only.
--              3. crm_add_deal_file: adds the row, writes one 'file_added' timeline row and queues the
--                 deal_file_read job, in one transaction. A closed deal (WON, LOST) is read only: refused.
--              4. crm_update_deal_file (kind, sent on) and crm_remove_deal_file (returns the storage path for the
--                 app to delete): refused on a closed deal.
--              5. crm_finish_deal_file_read: Modal stores the chunks (or the failure) of one file.
--              6. crm_deal_file_excerpts: up to p_limit excerpts of 700 characters of one deal's files, best match
--                 to p_query first, else the newest file's first chunks (C49; M-13 reads it).
--              7. Activity type 'file_added'.
-- Projects:  selltonai-database/supabase (owner); selltonai-modal (crm_connect handler deal_file_read,
--            services/crm_deal_files/); selltonai (/api/deals/[id]/files, features/deal-files/).
-- Contract:  Additive: two new tables, six new functions, one trigger, one activity type. Differs from contract 7.1
--            in one point, named in the PR: the file is not an organization_files row (see 1. above).
-- Depends:   349 (deals, deal_activities), 459 (organization ids on CRM tables), 464 (activity type check v7),
--            480 (crm_jobs, crm_enqueue_job, kind deal_file_read).
-- Rollback:  rollback/486_crm-deal-files.rollback.sql
-- ============================================================

SET LOCAL lock_timeout = '10s';

-- 7. Activity type 'file_added' (464's list plus one) ------------------------------------------------------------
ALTER TABLE public.deal_activities
  DROP CONSTRAINT IF EXISTS deal_activities_type_check_v8_next;

ALTER TABLE public.deal_activities
  ADD CONSTRAINT deal_activities_type_check_v8_next CHECK (
    activity_type IN (
      'deal_created', 'stage_change', 'amount_change', 'owner_change',
      'nurture_change', 'snooze_change', 'note', 'email_in', 'email_out',
      'linkedin_in', 'linkedin_out', 'task_created', 'task_completed',
      'sequence_stopped', 'linkedin_connected', 'decision', 'signal',
      'aged_close', 'call_connected', 'reply_no', 'pipeline_move', 'file_added'
    )
  ) NOT VALID;

ALTER TABLE public.deal_activities
  VALIDATE CONSTRAINT deal_activities_type_check_v8_next;

ALTER TABLE public.deal_activities
  DROP CONSTRAINT IF EXISTS deal_activities_type_check;

ALTER TABLE public.deal_activities
  RENAME CONSTRAINT deal_activities_type_check_v8_next TO deal_activities_type_check;

-- 1. deal_files ---------------------------------------------------------------------------------------------------
CREATE TABLE IF NOT EXISTS public.deal_files (
  id UUID PRIMARY KEY DEFAULT gen_random_uuid(),
  organization_id TEXT NOT NULL REFERENCES public.organization(id) ON DELETE CASCADE,
  deal_id UUID NOT NULL REFERENCES public.deals(id) ON DELETE CASCADE,
  file_name TEXT NOT NULL,
  mime_type TEXT NOT NULL,
  size_bytes BIGINT NOT NULL,
  storage_path TEXT NOT NULL,
  kind TEXT NOT NULL DEFAULT 'other',
  sent_on DATE,
  added_by_user_id TEXT REFERENCES public."user"(id) ON DELETE SET NULL,
  text_status TEXT NOT NULL DEFAULT 'waiting',
  text_error TEXT,
  pages_count INTEGER,
  chunks_count INTEGER NOT NULL DEFAULT 0,
  read_at TIMESTAMPTZ,
  created_at TIMESTAMPTZ NOT NULL DEFAULT NOW(),
  updated_at TIMESTAMPTZ NOT NULL DEFAULT NOW(),
  CONSTRAINT deal_files_name_check CHECK (BTRIM(file_name) <> '' AND LENGTH(file_name) <= 255),
  CONSTRAINT deal_files_size_check CHECK (size_bytes > 0 AND size_bytes <= 20971520),
  CONSTRAINT deal_files_kind_check CHECK (kind IN ('proposal', 'contract', 'notes', 'other')),
  CONSTRAINT deal_files_text_status_check CHECK (text_status IN ('waiting', 'read', 'failed')),
  CONSTRAINT deal_files_text_error_check CHECK (text_error IS NULL OR LENGTH(text_error) <= 300),
  CONSTRAINT deal_files_storage_path_check CHECK (
    storage_path LIKE 'deal-files/' || organization_id || '/' || deal_id::TEXT || '/%'
    AND POSITION('..' IN storage_path) = 0
  )
);
CREATE UNIQUE INDEX IF NOT EXISTS idx_deal_files_storage_path ON public.deal_files (storage_path);
CREATE INDEX IF NOT EXISTS idx_deal_files_deal ON public.deal_files (deal_id, created_at DESC);
CREATE INDEX IF NOT EXISTS idx_deal_files_org ON public.deal_files (organization_id);

COMMENT ON TABLE public.deal_files IS
  '486 (CRM I-14, C47, C48): files on a deal. No organization_files row: the knowledge base, the Strategist and the vector service never read them. At most 20 per deal, 20 MB each.';

-- 2. deal_file_chunks ---------------------------------------------------------------------------------------------
CREATE TABLE IF NOT EXISTS public.deal_file_chunks (
  id BIGINT GENERATED ALWAYS AS IDENTITY PRIMARY KEY,
  organization_id TEXT NOT NULL REFERENCES public.organization(id) ON DELETE CASCADE,
  deal_id UUID NOT NULL REFERENCES public.deals(id) ON DELETE CASCADE,
  deal_file_id UUID NOT NULL REFERENCES public.deal_files(id) ON DELETE CASCADE,
  position INTEGER NOT NULL,
  content TEXT NOT NULL,
  search TSVECTOR GENERATED ALWAYS AS (TO_TSVECTOR('simple'::REGCONFIG, content)) STORED,
  CONSTRAINT deal_file_chunks_position_check CHECK (position >= 0),
  CONSTRAINT deal_file_chunks_content_check CHECK (BTRIM(content) <> '' AND LENGTH(content) <= 4000)
);
CREATE UNIQUE INDEX IF NOT EXISTS idx_deal_file_chunks_file_position ON public.deal_file_chunks (deal_file_id, position);
CREATE INDEX IF NOT EXISTS idx_deal_file_chunks_deal ON public.deal_file_chunks (deal_id);
CREATE INDEX IF NOT EXISTS idx_deal_file_chunks_search ON public.deal_file_chunks USING GIN (search);

COMMENT ON TABLE public.deal_file_chunks IS
  '486 (CRM I-14, C47, C49): the text of a deal file in chunks, searched inside its deal only (crm_deal_file_excerpts).';

-- Security pattern (contract 1.4) on both tables
DO $$
DECLARE
  v_table TEXT;
BEGIN
  FOREACH v_table IN ARRAY ARRAY['deal_files', 'deal_file_chunks']
  LOOP
    EXECUTE FORMAT('ALTER TABLE public.%I ENABLE ROW LEVEL SECURITY', v_table);
    EXECUTE FORMAT('REVOKE ALL ON TABLE public.%I FROM anon, authenticated', v_table);
    EXECUTE FORMAT('GRANT ALL ON TABLE public.%I TO service_role', v_table);
  END LOOP;
END $$;

-- At most 20 files per deal (C48); a file's workspace is its deal's workspace ----------------------------------------
CREATE OR REPLACE FUNCTION public.check_crm_deal_file_limit()
RETURNS TRIGGER
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = public, pg_temp
AS $$
DECLARE
  v_deal_org TEXT;
  v_count INTEGER;
BEGIN
  -- the deal row lock serialises two uploads to one deal, so the count below cannot pass 20 under concurrency
  SELECT d.organization_id INTO v_deal_org FROM public.deals d WHERE d.id = NEW.deal_id FOR UPDATE;
  IF v_deal_org IS NULL THEN
    RAISE EXCEPTION 'deal_files: deal not found' USING ERRCODE = 'P0002';
  END IF;
  IF v_deal_org <> NEW.organization_id THEN
    RAISE EXCEPTION 'deal_files: deal of another workspace' USING ERRCODE = '23514', DETAIL = 'deal_other_workspace';
  END IF;
  SELECT COUNT(*) INTO v_count FROM public.deal_files f WHERE f.deal_id = NEW.deal_id;
  IF v_count >= 20 THEN
    RAISE EXCEPTION 'deal_files: at most 20 files per deal' USING ERRCODE = '23514', DETAIL = 'deal_files_limit',
      HINT = JSONB_BUILD_OBJECT('limit', 20, 'count', v_count)::TEXT;
  END IF;
  RETURN NEW;
END;
$$;

DROP TRIGGER IF EXISTS trg_crm_deal_file_limit ON public.deal_files;
CREATE TRIGGER trg_crm_deal_file_limit
  BEFORE INSERT ON public.deal_files
  FOR EACH ROW EXECUTE FUNCTION public.check_crm_deal_file_limit();

-- Helper: the deal of this workspace, locked; refuses a closed deal when asked ------------------------------------
CREATE OR REPLACE FUNCTION public.crm_deal_files_open_deal(
  p_organization_id TEXT,
  p_deal_id UUID,
  p_refuse_closed BOOLEAN
) RETURNS public.deals
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = public, pg_temp
AS $$
DECLARE
  v_deal public.deals;
BEGIN
  IF p_organization_id IS NULL OR BTRIM(p_organization_id) = '' OR p_deal_id IS NULL THEN
    RAISE EXCEPTION 'deal_files: workspace and deal are required' USING ERRCODE = '22023';
  END IF;
  SELECT * INTO v_deal FROM public.deals d
   WHERE d.id = p_deal_id AND d.organization_id = p_organization_id
   FOR UPDATE;
  IF v_deal.id IS NULL THEN
    RAISE EXCEPTION 'deal_files: deal not found' USING ERRCODE = 'P0002';
  END IF;
  IF p_refuse_closed AND v_deal.stage IN ('WON', 'LOST') THEN
    RAISE EXCEPTION 'deal_files: the deal is closed, its files are read only' USING ERRCODE = '23514',
      DETAIL = 'deal_closed';
  END IF;
  RETURN v_deal;
END;
$$;

-- 3. crm_add_deal_file ----------------------------------------------------------------------------------------------
CREATE OR REPLACE FUNCTION public.crm_add_deal_file(
  p_organization_id TEXT,
  p_deal_id UUID,
  p_file_name TEXT,
  p_mime_type TEXT,
  p_size_bytes BIGINT,
  p_storage_path TEXT,
  p_kind TEXT DEFAULT 'other',
  p_sent_on DATE DEFAULT NULL,
  p_added_by_user_id TEXT DEFAULT NULL
) RETURNS SETOF public.deal_files
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = public, pg_temp
AS $$
DECLARE
  v_deal public.deals;
  v_file public.deal_files;
  v_user TEXT := NULLIF(BTRIM(COALESCE(p_added_by_user_id, '')), '');
BEGIN
  v_deal := public.crm_deal_files_open_deal(p_organization_id, p_deal_id, TRUE);

  IF p_kind IS NULL OR p_kind NOT IN ('proposal', 'contract', 'notes', 'other') THEN
    RAISE EXCEPTION 'deal_files: unknown kind' USING ERRCODE = '22023', DETAIL = 'bad_kind';
  END IF;
  IF p_size_bytes IS NULL OR p_size_bytes <= 0 OR p_size_bytes > 20971520 THEN
    RAISE EXCEPTION 'deal_files: a file is at most 20 MB' USING ERRCODE = '23514', DETAIL = 'file_too_large';
  END IF;

  INSERT INTO public.deal_files (
    organization_id, deal_id, file_name, mime_type, size_bytes, storage_path, kind, sent_on, added_by_user_id
  ) VALUES (
    p_organization_id, p_deal_id, BTRIM(p_file_name), COALESCE(NULLIF(BTRIM(p_mime_type), ''), 'application/octet-stream'),
    p_size_bytes, p_storage_path, p_kind, p_sent_on, v_user
  )
  RETURNING * INTO v_file;

  INSERT INTO public.deal_activities (
    deal_id, organization_id, activity_type, actor, actor_user_id, contact_id, title, metadata, bumps_last_activity
  ) VALUES (
    p_deal_id, p_organization_id, 'file_added',
    CASE WHEN v_user IS NULL THEN 'system' ELSE 'user' END, v_user, NULL, 'File added',
    JSONB_BUILD_OBJECT('deal_file_id', v_file.id, 'file_name', v_file.file_name, 'kind', v_file.kind,
                       'sent_on', v_file.sent_on),
    FALSE
  );

  PERFORM public.crm_enqueue_job(
    p_organization_id, 'deal_file_read',
    JSONB_BUILD_OBJECT('workspace_id', p_organization_id, 'deal_id', p_deal_id, 'file_id', v_file.id),
    'deal_file_read:' || v_file.id::TEXT, NULL
  );

  RETURN NEXT v_file;
END;
$$;

-- 4. crm_update_deal_file, crm_remove_deal_file ------------------------------------------------------------------
CREATE OR REPLACE FUNCTION public.crm_update_deal_file(
  p_organization_id TEXT,
  p_deal_id UUID,
  p_file_id UUID,
  p_kind TEXT,
  p_sent_on DATE,
  p_clear_sent_on BOOLEAN DEFAULT FALSE
) RETURNS SETOF public.deal_files
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = public, pg_temp
AS $$
DECLARE
  v_deal public.deals;
  v_file public.deal_files;
BEGIN
  v_deal := public.crm_deal_files_open_deal(p_organization_id, p_deal_id, TRUE);
  IF p_kind IS NOT NULL AND p_kind NOT IN ('proposal', 'contract', 'notes', 'other') THEN
    RAISE EXCEPTION 'deal_files: unknown kind' USING ERRCODE = '22023', DETAIL = 'bad_kind';
  END IF;

  UPDATE public.deal_files f
     SET kind = COALESCE(p_kind, f.kind),
         sent_on = CASE WHEN p_clear_sent_on THEN NULL ELSE COALESCE(p_sent_on, f.sent_on) END,
         updated_at = NOW()
   WHERE f.id = p_file_id AND f.deal_id = p_deal_id AND f.organization_id = p_organization_id
  RETURNING * INTO v_file;
  IF v_file.id IS NULL THEN
    RAISE EXCEPTION 'deal_files: file not found' USING ERRCODE = 'P0002';
  END IF;
  RETURN NEXT v_file;
END;
$$;

CREATE OR REPLACE FUNCTION public.crm_remove_deal_file(
  p_organization_id TEXT,
  p_deal_id UUID,
  p_file_id UUID
) RETURNS TEXT
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = public, pg_temp
AS $$
DECLARE
  v_deal public.deals;
  v_path TEXT;
BEGIN
  v_deal := public.crm_deal_files_open_deal(p_organization_id, p_deal_id, TRUE);
  DELETE FROM public.deal_files f
   WHERE f.id = p_file_id AND f.deal_id = p_deal_id AND f.organization_id = p_organization_id
  RETURNING f.storage_path INTO v_path;
  IF v_path IS NULL THEN
    RAISE EXCEPTION 'deal_files: file not found' USING ERRCODE = 'P0002';
  END IF;
  -- a read job still waiting for this file finds no row and ends done (Modal handler)
  RETURN v_path;
END;
$$;

-- 5. crm_finish_deal_file_read ----------------------------------------------------------------------------------
CREATE OR REPLACE FUNCTION public.crm_finish_deal_file_read(
  p_organization_id TEXT,
  p_file_id UUID,
  p_chunks TEXT[],
  p_pages_count INTEGER DEFAULT NULL,
  p_error TEXT DEFAULT NULL
) RETURNS SETOF public.deal_files
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = public, pg_temp
AS $$
DECLARE
  v_file public.deal_files;
  v_count INTEGER := 0;
  v_chunk TEXT;
BEGIN
  IF p_organization_id IS NULL OR BTRIM(p_organization_id) = '' OR p_file_id IS NULL THEN
    RAISE EXCEPTION 'deal_files: workspace and file are required' USING ERRCODE = '22023';
  END IF;
  SELECT * INTO v_file FROM public.deal_files f
   WHERE f.id = p_file_id AND f.organization_id = p_organization_id
   FOR UPDATE;
  IF v_file.id IS NULL THEN
    RAISE EXCEPTION 'deal_files: file not found' USING ERRCODE = 'P0002';
  END IF;

  DELETE FROM public.deal_file_chunks c WHERE c.deal_file_id = p_file_id;

  IF p_error IS NOT NULL AND BTRIM(p_error) <> '' THEN
    UPDATE public.deal_files f
       SET text_status = 'failed', text_error = LEFT(BTRIM(p_error), 300), chunks_count = 0,
           pages_count = p_pages_count, read_at = NOW(), updated_at = NOW()
     WHERE f.id = p_file_id
    RETURNING * INTO v_file;
    RETURN NEXT v_file;
    RETURN;
  END IF;

  IF p_chunks IS NOT NULL THEN
    FOREACH v_chunk IN ARRAY p_chunks
    LOOP
      IF v_chunk IS NULL OR BTRIM(v_chunk) = '' THEN
        CONTINUE;
      END IF;
      INSERT INTO public.deal_file_chunks (organization_id, deal_id, deal_file_id, position, content)
      VALUES (p_organization_id, v_file.deal_id, p_file_id, v_count, LEFT(v_chunk, 4000));
      v_count := v_count + 1;
    END LOOP;
  END IF;

  UPDATE public.deal_files f
     SET text_status = CASE WHEN v_count > 0 THEN 'read' ELSE 'failed' END,
         text_error = CASE WHEN v_count > 0 THEN NULL ELSE 'no_text' END,
         chunks_count = v_count, pages_count = p_pages_count, read_at = NOW(), updated_at = NOW()
   WHERE f.id = p_file_id
  RETURNING * INTO v_file;
  RETURN NEXT v_file;
END;
$$;

-- 6. crm_deal_file_excerpts -------------------------------------------------------------------------------------
CREATE OR REPLACE FUNCTION public.crm_deal_file_excerpts(
  p_organization_id TEXT,
  p_deal_id UUID,
  p_query TEXT DEFAULT NULL,
  p_limit INTEGER DEFAULT 3
) RETURNS TABLE (
  deal_file_id UUID,
  file_name TEXT,
  kind TEXT,
  sent_on DATE,
  chunk_position INTEGER,
  excerpt TEXT,
  matched BOOLEAN
)
LANGUAGE plpgsql
STABLE
SECURITY DEFINER
SET search_path = public, pg_temp
AS $$
DECLARE
  v_limit INTEGER := LEAST(GREATEST(COALESCE(p_limit, 3), 1), 10);
  v_query TSQUERY;
  v_terms TEXT;
BEGIN
  IF p_organization_id IS NULL OR BTRIM(p_organization_id) = '' OR p_deal_id IS NULL THEN
    RAISE EXCEPTION 'deal_files: workspace and deal are required' USING ERRCODE = '22023';
  END IF;

  -- any word of the query counts (OR), each as a quoted lexeme, so no query text can break the tsquery syntax
  SELECT STRING_AGG(QUOTE_LITERAL(t.lexeme), ' | ')
    INTO v_terms
    FROM (SELECT l.lexeme
            FROM UNNEST(TSVECTOR_TO_ARRAY(TO_TSVECTOR('simple'::REGCONFIG, LEFT(COALESCE(p_query, ''), 2000)))) AS l(lexeme)
           WHERE LENGTH(l.lexeme) >= 3
           LIMIT 64) t;
  IF v_terms IS NOT NULL THEN
    v_query := TO_TSQUERY('simple'::REGCONFIG, v_terms);
  END IF;

  RETURN QUERY
  WITH chunks AS (
    SELECT c.deal_file_id, f.file_name, f.kind, f.sent_on, f.created_at, c.position, c.content,
           (v_query IS NOT NULL AND c.search @@ v_query) AS is_match,
           CASE WHEN v_query IS NULL THEN 0 ELSE TS_RANK(c.search, v_query) END AS rank
      FROM public.deal_file_chunks c
      JOIN public.deal_files f ON f.id = c.deal_file_id
     WHERE c.organization_id = p_organization_id
       AND c.deal_id = p_deal_id
       AND f.organization_id = p_organization_id
       AND f.deal_id = p_deal_id
       AND f.text_status = 'read'
  )
  SELECT ch.deal_file_id, ch.file_name, ch.kind, ch.sent_on, ch.position, LEFT(ch.content, 700), ch.is_match
    FROM chunks ch
   ORDER BY ch.is_match DESC, ch.rank DESC, ch.sent_on DESC NULLS LAST, ch.created_at DESC, ch.position ASC
   LIMIT v_limit;
END;
$$;

COMMENT ON FUNCTION public.crm_add_deal_file(TEXT, UUID, TEXT, TEXT, BIGINT, TEXT, TEXT, DATE, TEXT) IS
  '486 (CRM I-14): adds a file to an open deal, writes file_added and queues deal_file_read. 23514 DETAIL deal_closed, deal_files_limit, file_too_large.';
COMMENT ON FUNCTION public.crm_update_deal_file(TEXT, UUID, UUID, TEXT, DATE, BOOLEAN) IS
  '486 (CRM I-14): kind and sent on date of a file on an open deal.';
COMMENT ON FUNCTION public.crm_remove_deal_file(TEXT, UUID, UUID) IS
  '486 (CRM I-14): removes a file of an open deal with its chunks; returns the storage path for the app to delete.';
COMMENT ON FUNCTION public.crm_finish_deal_file_read(TEXT, UUID, TEXT[], INTEGER, TEXT) IS
  '486 (CRM I-14): Modal stores a file''s chunks (read) or its failure code (failed); replaces earlier chunks.';
COMMENT ON FUNCTION public.crm_deal_file_excerpts(TEXT, UUID, TEXT, INTEGER) IS
  '486 (CRM I-14, C49): up to 10 excerpts of 700 characters of one deal''s files; matches to the query first, else the newest file''s first chunks.';

REVOKE ALL ON FUNCTION public.check_crm_deal_file_limit() FROM PUBLIC, anon, authenticated;
REVOKE ALL ON FUNCTION public.crm_deal_files_open_deal(TEXT, UUID, BOOLEAN) FROM PUBLIC, anon, authenticated;
REVOKE ALL ON FUNCTION public.crm_add_deal_file(TEXT, UUID, TEXT, TEXT, BIGINT, TEXT, TEXT, DATE, TEXT) FROM PUBLIC, anon, authenticated;
REVOKE ALL ON FUNCTION public.crm_update_deal_file(TEXT, UUID, UUID, TEXT, DATE, BOOLEAN) FROM PUBLIC, anon, authenticated;
REVOKE ALL ON FUNCTION public.crm_remove_deal_file(TEXT, UUID, UUID) FROM PUBLIC, anon, authenticated;
REVOKE ALL ON FUNCTION public.crm_finish_deal_file_read(TEXT, UUID, TEXT[], INTEGER, TEXT) FROM PUBLIC, anon, authenticated;
REVOKE ALL ON FUNCTION public.crm_deal_file_excerpts(TEXT, UUID, TEXT, INTEGER) FROM PUBLIC, anon, authenticated;

GRANT EXECUTE ON FUNCTION public.crm_deal_files_open_deal(TEXT, UUID, BOOLEAN) TO service_role;
GRANT EXECUTE ON FUNCTION public.crm_add_deal_file(TEXT, UUID, TEXT, TEXT, BIGINT, TEXT, TEXT, DATE, TEXT) TO service_role;
GRANT EXECUTE ON FUNCTION public.crm_update_deal_file(TEXT, UUID, UUID, TEXT, DATE, BOOLEAN) TO service_role;
GRANT EXECUTE ON FUNCTION public.crm_remove_deal_file(TEXT, UUID, UUID) TO service_role;
GRANT EXECUTE ON FUNCTION public.crm_finish_deal_file_read(TEXT, UUID, TEXT[], INTEGER, TEXT) TO service_role;
GRANT EXECUTE ON FUNCTION public.crm_deal_file_excerpts(TEXT, UUID, TEXT, INTEGER) TO service_role;
