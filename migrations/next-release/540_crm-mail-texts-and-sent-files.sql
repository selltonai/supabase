-- ============================================================
-- Migration: 540_crm-mail-texts-and-sent-files
-- Date:      2026-12-06
-- Purpose:   CRM mail (PLAN_CRM_MAIL_THREADS_ATTACHMENTS_2026_12_06.md rev 3, contract DB-1, DB-2, DB-4; K1, K3 to K7):
--              1. deal_email_texts: the text of deal emails, sent and received, one row per email and person, quotes
--                 already cut by the caller, at most 20,000 characters. Deleted with the deal (and the person).
--                 crm_store_deal_email_text (idempotent), crm_deal_email_texts_for (one person's rows, the writer's only
--                 read), crm_deal_email_texts_list (the deal view), crm_delete_deal_email_text (admin delete, writes an
--                 'email_text_deleted' timeline row).
--              2. deal_files kind 'email_attachment' (what we sent, direction 'out'), with the person and the source
--                 email. Its own cap of 50 per deal; the 20 per deal cap counts the other kinds only; 20 MB per file stays.
--                 crm_add_email_attachment adds one (open deal, idempotent on the storage path) and queues the existing
--                 deal_file_read job, as crm_add_deal_file does. crm_add_deal_file and crm_update_deal_file are unchanged
--                 and keep refusing the kind; crm_deal_file_excerpts is unchanged (same signature) and includes the rows.
--              3. crm_jobs kind 'email_attachment_fetch' (Modal M-3's download job).
--              4. crm_deal_file_storage: files and bytes per workspace, all deal files and the email attachments apart.
-- Projects:  selltonai-database/supabase (owner); selltonai-modal (M-3, M-4, M-5); selltonai (W-2, W-5).
-- Contract:  CONTRACT_CRM_MAIL_2026_12_06.md section 1 (DB-1, DB-2, DB-4). Additive; no existing function signature changes.
-- Depends:   349 (deals, deal_activities), 480 and 501 (crm_jobs kinds), 484 (crm_mailbox_messages), 486 (deal_files),
--            533 (deal_activities type check).
-- Note:      the timeline rows carry the person in metadata.contact_id, not in deal_activities.contact_id (349's trigger
--            accepts only a person linked to the deal's company there).
-- Rollback:  rollback/540_crm-mail-texts-and-sent-files.rollback.sql
-- ============================================================

SET LOCAL lock_timeout = '10s';

-- 0. Activity type 'email_text_deleted' (appended to the current list, 533's way) -----------------------------------------
DO $$
DECLARE
  v_types text[];
BEGIN
  SELECT array_agg(m.t[1] ORDER BY m.n) INTO v_types
    FROM pg_constraint c, regexp_matches(pg_get_constraintdef(c.oid), '''([a-z_0-9]+)''', 'g') WITH ORDINALITY AS m(t, n)
   WHERE c.conrelid = 'public.deal_activities'::regclass AND c.conname = 'deal_activities_type_check';
  IF v_types IS NULL THEN
    RAISE EXCEPTION '540: deal_activities_type_check not found';
  END IF;
  IF 'email_text_deleted' = ANY (v_types) THEN
    RETURN;
  END IF;
  v_types := v_types || ARRAY['email_text_deleted'];
  ALTER TABLE public.deal_activities DROP CONSTRAINT IF EXISTS deal_activities_type_check_v13_next;
  EXECUTE format('ALTER TABLE public.deal_activities ADD CONSTRAINT deal_activities_type_check_v13_next CHECK (activity_type IN (%s)) NOT VALID',
                 (SELECT string_agg(quote_literal(t), ', ' ORDER BY n) FROM unnest(v_types) WITH ORDINALITY AS u(t, n)));
  ALTER TABLE public.deal_activities VALIDATE CONSTRAINT deal_activities_type_check_v13_next;
  ALTER TABLE public.deal_activities DROP CONSTRAINT deal_activities_type_check;
  ALTER TABLE public.deal_activities RENAME CONSTRAINT deal_activities_type_check_v13_next TO deal_activities_type_check;
END;
$$;

-- 1. deal_email_texts (DB-1, K1, K5, K7) ---------------------------------------------------------------------------------
CREATE TABLE IF NOT EXISTS public.deal_email_texts (
  id UUID PRIMARY KEY DEFAULT gen_random_uuid(),
  organization_id TEXT NOT NULL REFERENCES public.organization(id) ON DELETE CASCADE,
  deal_id UUID NOT NULL REFERENCES public.deals(id) ON DELETE CASCADE,
  contact_id UUID REFERENCES public.contacts(id) ON DELETE CASCADE,
  mailbox_message_id UUID REFERENCES public.crm_mailbox_messages(id) ON DELETE SET NULL,
  direction TEXT NOT NULL,
  source TEXT NOT NULL,
  internet_message_id TEXT,
  subject TEXT,
  body_text TEXT NOT NULL,
  occurred_at TIMESTAMPTZ NOT NULL,
  created_at TIMESTAMPTZ NOT NULL DEFAULT NOW(),
  CONSTRAINT deal_email_texts_direction_check CHECK (direction IN ('out', 'in')),
  CONSTRAINT deal_email_texts_source_check CHECK (
    (source = 'reply' AND direction = 'in') OR (source IN ('sellton_send', 'own_email') AND direction = 'out')
  ),
  CONSTRAINT deal_email_texts_subject_check CHECK (subject IS NULL OR LENGTH(subject) <= 1000),
  CONSTRAINT deal_email_texts_body_check CHECK (BTRIM(body_text) <> '' AND LENGTH(body_text) <= 20000),
  CONSTRAINT deal_email_texts_message_id_check CHECK (
    internet_message_id IS NULL OR (BTRIM(internet_message_id) <> '' AND LENGTH(internet_message_id) <= 1000)
  )
);
CREATE UNIQUE INDEX IF NOT EXISTS idx_deal_email_texts_mailbox_message
  ON public.deal_email_texts (mailbox_message_id) WHERE mailbox_message_id IS NOT NULL;
-- one row per (deal, person, Message-ID); a row with no person counts as one person
CREATE UNIQUE INDEX IF NOT EXISTS idx_deal_email_texts_message_id
  ON public.deal_email_texts (deal_id, COALESCE(contact_id, '00000000-0000-0000-0000-000000000000'::UUID), internet_message_id)
  WHERE internet_message_id IS NOT NULL;
CREATE INDEX IF NOT EXISTS idx_deal_email_texts_person
  ON public.deal_email_texts (deal_id, contact_id, occurred_at DESC);
CREATE INDEX IF NOT EXISTS idx_deal_email_texts_contact_id_fk
  ON public.deal_email_texts (contact_id) WHERE contact_id IS NOT NULL;
CREATE INDEX IF NOT EXISTS idx_deal_email_texts_org ON public.deal_email_texts (organization_id);

COMMENT ON TABLE public.deal_email_texts IS
  '540 (CRM mail K1): the text of deal emails, sent and received, quotes cut, at most 20,000 characters. The deal writer reads only the rows of the person it writes to (crm_deal_email_texts_for). Deleted with the deal; an admin can delete one.';

ALTER TABLE public.deal_email_texts ENABLE ROW LEVEL SECURITY;
REVOKE ALL ON TABLE public.deal_email_texts FROM anon, authenticated;
GRANT ALL ON TABLE public.deal_email_texts TO service_role;

-- a person, a mailbox email of this workspace (NULL passes) ------------------------------------------------------------
CREATE OR REPLACE FUNCTION public.crm_mail_check_refs(
  p_organization_id TEXT,
  p_contact_id UUID,
  p_mailbox_message_id UUID
) RETURNS VOID
LANGUAGE plpgsql
STABLE
SECURITY DEFINER
SET search_path = public, pg_temp
AS $$
BEGIN
  IF p_contact_id IS NOT NULL AND NOT EXISTS (
    SELECT 1 FROM public.contacts c WHERE c.id = p_contact_id AND c.organization_id = p_organization_id
  ) THEN
    RAISE EXCEPTION 'crm mail: person not found in this workspace' USING ERRCODE = 'P0002', DETAIL = 'contact_not_found';
  END IF;
  IF p_mailbox_message_id IS NOT NULL AND NOT EXISTS (
    SELECT 1 FROM public.crm_mailbox_messages m WHERE m.id = p_mailbox_message_id AND m.organization_id = p_organization_id
  ) THEN
    RAISE EXCEPTION 'crm mail: mailbox email not found in this workspace' USING ERRCODE = 'P0002',
      DETAIL = 'mailbox_message_not_found';
  END IF;
END;
$$;

CREATE OR REPLACE FUNCTION public.crm_store_deal_email_text(
  p_organization_id TEXT,
  p_deal_id UUID,
  p_contact_id UUID,
  p_mailbox_message_id UUID,
  p_direction TEXT,
  p_source TEXT,
  p_internet_message_id TEXT,
  p_subject TEXT,
  p_body_text TEXT,
  p_occurred_at TIMESTAMPTZ
) RETURNS UUID
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = public, pg_temp
AS $$
DECLARE
  v_id UUID;
  v_message_id TEXT := NULLIF(BTRIM(COALESCE(p_internet_message_id, '')), '');
  v_body TEXT := LEFT(COALESCE(p_body_text, ''), 20000);
BEGIN
  IF p_organization_id IS NULL OR BTRIM(p_organization_id) = '' OR p_deal_id IS NULL THEN
    RAISE EXCEPTION 'deal_email_texts: workspace and deal are required' USING ERRCODE = '22023';
  END IF;
  IF NOT EXISTS (SELECT 1 FROM public.deals d WHERE d.id = p_deal_id AND d.organization_id = p_organization_id) THEN
    RAISE EXCEPTION 'deal_email_texts: deal not found' USING ERRCODE = 'P0002', DETAIL = 'deal_not_found';
  END IF;
  IF p_direction IS NULL OR p_source IS NULL
     OR NOT ((p_source = 'reply' AND p_direction = 'in') OR (p_source IN ('sellton_send', 'own_email') AND p_direction = 'out')) THEN
    RAISE EXCEPTION 'deal_email_texts: direction and source do not fit' USING ERRCODE = '22023', DETAIL = 'bad_source';
  END IF;
  IF BTRIM(v_body) = '' THEN
    RAISE EXCEPTION 'deal_email_texts: the text is empty' USING ERRCODE = '22023', DETAIL = 'empty_text';
  END IF;
  IF p_occurred_at IS NULL THEN
    RAISE EXCEPTION 'deal_email_texts: the time is required' USING ERRCODE = '22023', DETAIL = 'no_time';
  END IF;
  PERFORM public.crm_mail_check_refs(p_organization_id, p_contact_id, p_mailbox_message_id);
  v_message_id := LEFT(v_message_id, 1000);

  -- a second store of the same email does nothing
  IF p_mailbox_message_id IS NOT NULL THEN
    SELECT t.id INTO v_id FROM public.deal_email_texts t WHERE t.mailbox_message_id = p_mailbox_message_id;
    IF v_id IS NOT NULL THEN RETURN v_id; END IF;
  END IF;
  IF v_message_id IS NOT NULL THEN
    SELECT t.id INTO v_id FROM public.deal_email_texts t
     WHERE t.deal_id = p_deal_id AND t.contact_id IS NOT DISTINCT FROM p_contact_id AND t.internet_message_id = v_message_id;
    IF v_id IS NOT NULL THEN RETURN v_id; END IF;
  END IF;

  INSERT INTO public.deal_email_texts (
    organization_id, deal_id, contact_id, mailbox_message_id, direction, source, internet_message_id, subject, body_text,
    occurred_at
  ) VALUES (
    p_organization_id, p_deal_id, p_contact_id, p_mailbox_message_id, p_direction, p_source, v_message_id,
    LEFT(NULLIF(BTRIM(COALESCE(p_subject, '')), ''), 1000), v_body, p_occurred_at
  )
  ON CONFLICT DO NOTHING
  RETURNING id INTO v_id;

  IF v_id IS NULL THEN   -- a store of the same email at the same moment won
    SELECT t.id INTO v_id FROM public.deal_email_texts t
     WHERE (p_mailbox_message_id IS NOT NULL AND t.mailbox_message_id = p_mailbox_message_id)
        OR (v_message_id IS NOT NULL AND t.deal_id = p_deal_id AND t.contact_id IS NOT DISTINCT FROM p_contact_id
            AND t.internet_message_id = v_message_id)
     LIMIT 1;
  END IF;
  RETURN v_id;
END;
$$;

CREATE OR REPLACE FUNCTION public.crm_deal_email_texts_for(
  p_organization_id TEXT,
  p_deal_id UUID,
  p_contact_id UUID,
  p_limit INT DEFAULT 6
) RETURNS TABLE (
  id UUID,
  direction TEXT,
  source TEXT,
  subject TEXT,
  body_text TEXT,
  occurred_at TIMESTAMPTZ
)
LANGUAGE sql
STABLE
SECURITY DEFINER
SET search_path = public, pg_temp
AS $$
  SELECT t.id, t.direction, t.source, t.subject, t.body_text, t.occurred_at
    FROM public.deal_email_texts t
   WHERE t.organization_id = p_organization_id
     AND t.deal_id = p_deal_id
     AND p_contact_id IS NOT NULL
     AND t.contact_id = p_contact_id
   ORDER BY t.occurred_at DESC, t.created_at DESC
   LIMIT LEAST(GREATEST(COALESCE(p_limit, 6), 1), 50);
$$;

CREATE OR REPLACE FUNCTION public.crm_deal_email_texts_list(
  p_organization_id TEXT,
  p_deal_id UUID
) RETURNS JSONB
LANGUAGE sql
STABLE
SECURITY DEFINER
SET search_path = public, pg_temp
AS $$
  SELECT COALESCE(JSONB_AGG(JSONB_BUILD_OBJECT(
           'id', t.id, 'contact_id', t.contact_id, 'mailbox_message_id', t.mailbox_message_id,
           'direction', t.direction, 'source', t.source, 'internet_message_id', t.internet_message_id,
           'subject', t.subject, 'body_text', t.body_text, 'occurred_at', t.occurred_at, 'created_at', t.created_at)
         ORDER BY t.occurred_at DESC, t.created_at DESC), '[]'::JSONB)
    FROM public.deal_email_texts t
   WHERE t.organization_id = p_organization_id AND t.deal_id = p_deal_id;
$$;

CREATE OR REPLACE FUNCTION public.crm_delete_deal_email_text(
  p_organization_id TEXT,
  p_id UUID,
  p_actor_user_id TEXT
) RETURNS UUID
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = public, pg_temp
AS $$
DECLARE
  v_row public.deal_email_texts;
  v_actor TEXT := NULLIF(BTRIM(COALESCE(p_actor_user_id, '')), '');
BEGIN
  IF p_organization_id IS NULL OR BTRIM(p_organization_id) = '' OR p_id IS NULL OR v_actor IS NULL THEN
    RAISE EXCEPTION 'deal_email_texts: workspace, text and user are required' USING ERRCODE = '22023';
  END IF;
  IF NOT EXISTS (SELECT 1 FROM public.user_organizations uo
                  WHERE uo.user_id = v_actor AND uo.organization_id = p_organization_id) THEN
    RAISE EXCEPTION 'deal_email_texts: not a member of this workspace' USING ERRCODE = '42501', DETAIL = 'not_member';
  END IF;
  DELETE FROM public.deal_email_texts t
   WHERE t.id = p_id AND t.organization_id = p_organization_id
  RETURNING * INTO v_row;
  IF v_row.id IS NULL THEN
    RAISE EXCEPTION 'deal_email_texts: text not found' USING ERRCODE = 'P0002';
  END IF;

  INSERT INTO public.deal_activities (
    deal_id, organization_id, activity_type, actor, actor_user_id, contact_id, title, metadata, bumps_last_activity
  ) VALUES (
    v_row.deal_id, p_organization_id, 'email_text_deleted', 'user', v_actor, NULL, 'Email text deleted',
    JSONB_BUILD_OBJECT('deal_email_text_id', v_row.id, 'contact_id', v_row.contact_id, 'direction', v_row.direction, 'source', v_row.source,
                       'subject', v_row.subject, 'occurred_at', v_row.occurred_at),
    FALSE
  );
  RETURN v_row.deal_id;
END;
$$;

-- 2. deal_files: kind email_attachment (DB-2, K3, K6, A6) ------------------------------------------------------------------
ALTER TABLE public.deal_files ADD COLUMN IF NOT EXISTS direction TEXT;
ALTER TABLE public.deal_files ADD COLUMN IF NOT EXISTS contact_id UUID REFERENCES public.contacts(id) ON DELETE SET NULL;
ALTER TABLE public.deal_files ADD COLUMN IF NOT EXISTS source_mailbox_message_id UUID
  REFERENCES public.crm_mailbox_messages(id) ON DELETE SET NULL;

ALTER TABLE public.deal_files DROP CONSTRAINT IF EXISTS deal_files_kind_check;
ALTER TABLE public.deal_files ADD CONSTRAINT deal_files_kind_check
  CHECK (kind IN ('proposal', 'contract', 'notes', 'other', 'email_attachment'));
ALTER TABLE public.deal_files DROP CONSTRAINT IF EXISTS deal_files_direction_check;
ALTER TABLE public.deal_files ADD CONSTRAINT deal_files_direction_check CHECK (
  CASE WHEN kind = 'email_attachment' THEN direction IS NOT DISTINCT FROM 'out' ELSE direction IS NULL END
);

CREATE INDEX IF NOT EXISTS idx_deal_files_contact_id_fk
  ON public.deal_files (contact_id) WHERE contact_id IS NOT NULL;
CREATE INDEX IF NOT EXISTS idx_deal_files_source_mailbox_message_id_fk
  ON public.deal_files (source_mailbox_message_id) WHERE source_mailbox_message_id IS NOT NULL;

COMMENT ON COLUMN public.deal_files.direction IS
  '540 (CRM mail K3): ''out'' for kind email_attachment (a file we sent), NULL for the other kinds. Incoming files are never kept (K2).';

-- The caps: 20 per deal for the files the team adds, 50 per deal for sent email attachments, 20 MB each (C48, K6)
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
  -- the deal row lock serialises two uploads to one deal, so the counts below cannot pass their caps under concurrency
  SELECT d.organization_id INTO v_deal_org FROM public.deals d WHERE d.id = NEW.deal_id FOR UPDATE;
  IF v_deal_org IS NULL THEN
    RAISE EXCEPTION 'deal_files: deal not found' USING ERRCODE = 'P0002';
  END IF;
  IF v_deal_org <> NEW.organization_id THEN
    RAISE EXCEPTION 'deal_files: deal of another workspace' USING ERRCODE = '23514', DETAIL = 'deal_other_workspace';
  END IF;
  IF NEW.kind = 'email_attachment' THEN
    SELECT COUNT(*) INTO v_count FROM public.deal_files f WHERE f.deal_id = NEW.deal_id AND f.kind = 'email_attachment';
    IF v_count >= 50 THEN
      RAISE EXCEPTION 'deal_files: at most 50 email attachments per deal' USING ERRCODE = '23514',
        DETAIL = 'email_attachment_limit', HINT = JSONB_BUILD_OBJECT('limit', 50, 'count', v_count)::TEXT;
    END IF;
  ELSE
    SELECT COUNT(*) INTO v_count FROM public.deal_files f WHERE f.deal_id = NEW.deal_id AND f.kind <> 'email_attachment';
    IF v_count >= 20 THEN
      RAISE EXCEPTION 'deal_files: at most 20 files per deal' USING ERRCODE = '23514', DETAIL = 'deal_files_limit',
        HINT = JSONB_BUILD_OBJECT('limit', 20, 'count', v_count)::TEXT;
    END IF;
  END IF;
  RETURN NEW;
END;
$$;

CREATE OR REPLACE FUNCTION public.crm_add_email_attachment(
  p_organization_id TEXT,
  p_deal_id UUID,
  p_file_name TEXT,
  p_mime_type TEXT,
  p_size_bytes BIGINT,
  p_storage_path TEXT,
  p_contact_id UUID,
  p_source_mailbox_message_id UUID,
  p_added_by_user_id TEXT DEFAULT NULL
) RETURNS UUID
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = public, pg_temp
AS $$
DECLARE
  v_deal public.deals;
  v_file public.deal_files;
  v_id UUID;
  v_user TEXT := NULLIF(BTRIM(COALESCE(p_added_by_user_id, '')), '');
  v_sent_on DATE;
BEGIN
  -- the deal locked first (closed deals refused below, after the repeat check, so a retry gets its row back)
  v_deal := public.crm_deal_files_open_deal(p_organization_id, p_deal_id, FALSE);

  SELECT f.id INTO v_id FROM public.deal_files f
   WHERE f.deal_id = p_deal_id AND f.organization_id = p_organization_id AND f.storage_path = p_storage_path;
  IF v_id IS NOT NULL THEN
    RETURN v_id;
  END IF;

  IF v_deal.stage IN ('WON', 'LOST') THEN
    RAISE EXCEPTION 'deal_files: the deal is closed, its files are read only' USING ERRCODE = '23514',
      DETAIL = 'deal_closed';
  END IF;
  IF p_size_bytes IS NULL OR p_size_bytes <= 0 OR p_size_bytes > 20971520 THEN
    RAISE EXCEPTION 'deal_files: a file is at most 20 MB' USING ERRCODE = '23514', DETAIL = 'file_too_large';
  END IF;
  PERFORM public.crm_mail_check_refs(p_organization_id, p_contact_id, p_source_mailbox_message_id);
  IF p_source_mailbox_message_id IS NOT NULL THEN
    SELECT (m.occurred_at AT TIME ZONE 'UTC')::DATE INTO v_sent_on
      FROM public.crm_mailbox_messages m WHERE m.id = p_source_mailbox_message_id;
  END IF;

  INSERT INTO public.deal_files (
    organization_id, deal_id, file_name, mime_type, size_bytes, storage_path, kind, sent_on, added_by_user_id,
    direction, contact_id, source_mailbox_message_id
  ) VALUES (
    p_organization_id, p_deal_id, BTRIM(p_file_name), COALESCE(NULLIF(BTRIM(p_mime_type), ''), 'application/octet-stream'),
    p_size_bytes, p_storage_path, 'email_attachment', COALESCE(v_sent_on, (NOW() AT TIME ZONE 'UTC')::DATE), v_user,
    'out', p_contact_id, p_source_mailbox_message_id
  )
  RETURNING * INTO v_file;

  INSERT INTO public.deal_activities (
    deal_id, organization_id, activity_type, actor, actor_user_id, contact_id, title, metadata, bumps_last_activity
  ) VALUES (
    p_deal_id, p_organization_id, 'file_added',
    CASE WHEN v_user IS NULL THEN 'system' ELSE 'user' END, v_user, NULL, 'File added',
    JSONB_BUILD_OBJECT('deal_file_id', v_file.id, 'file_name', v_file.file_name, 'kind', v_file.kind,
                       'sent_on', v_file.sent_on, 'contact_id', p_contact_id,
                       'source_mailbox_message_id', p_source_mailbox_message_id),
    FALSE
  );

  PERFORM public.crm_enqueue_job(
    p_organization_id, 'deal_file_read',
    JSONB_BUILD_OBJECT('workspace_id', p_organization_id, 'deal_id', p_deal_id, 'file_id', v_file.id),
    'deal_file_read:' || v_file.id::TEXT, NULL
  );

  RETURN v_file.id;
END;
$$;

-- 3. crm_jobs kind email_attachment_fetch (appended to the current list) -----------------------------------------------------
DO $$
DECLARE
  v_kinds text[];
BEGIN
  SELECT array_agg(m.t[1] ORDER BY m.n) INTO v_kinds
    FROM pg_constraint c, regexp_matches(pg_get_constraintdef(c.oid), '''([a-z_0-9]+)''', 'g') WITH ORDINALITY AS m(t, n)
   WHERE c.conrelid = 'public.crm_jobs'::regclass AND c.conname = 'crm_jobs_kind_check';
  IF v_kinds IS NULL THEN
    RAISE EXCEPTION '540: crm_jobs_kind_check not found';
  END IF;
  IF 'email_attachment_fetch' = ANY (v_kinds) THEN
    RETURN;
  END IF;
  v_kinds := v_kinds || ARRAY['email_attachment_fetch'];
  ALTER TABLE public.crm_jobs DROP CONSTRAINT crm_jobs_kind_check;
  EXECUTE format('ALTER TABLE public.crm_jobs ADD CONSTRAINT crm_jobs_kind_check CHECK (kind IN (%s))',
                 (SELECT string_agg(quote_literal(t), ', ' ORDER BY n) FROM unnest(v_kinds) WITH ORDINALITY AS u(t, n)));
END;
$$;

-- 4. Storage per workspace (DB-4, K6) ------------------------------------------------------------------------------------
CREATE OR REPLACE FUNCTION public.crm_deal_file_storage(
  p_organization_id TEXT
) RETURNS JSONB
LANGUAGE sql
STABLE
SECURITY DEFINER
SET search_path = public, pg_temp
AS $$
  SELECT JSONB_BUILD_OBJECT(
    'files', COUNT(*),
    'bytes', COALESCE(SUM(f.size_bytes), 0),
    'email_attachment_files', COUNT(*) FILTER (WHERE f.kind = 'email_attachment'),
    'email_attachment_bytes', COALESCE(SUM(f.size_bytes) FILTER (WHERE f.kind = 'email_attachment'), 0))
    FROM public.deal_files f
   WHERE f.organization_id = p_organization_id;
$$;

-- Rights: service role only ------------------------------------------------------------------------------------------------
COMMENT ON FUNCTION public.crm_store_deal_email_text(TEXT, UUID, UUID, UUID, TEXT, TEXT, TEXT, TEXT, TEXT, TIMESTAMPTZ) IS
  '540 (CRM mail K1): stores one deal email text (cut to 20,000 characters); a second store of the same email returns the first row.';
COMMENT ON FUNCTION public.crm_deal_email_texts_for(TEXT, UUID, UUID, INT) IS
  '540 (CRM mail K1): one person''s email texts on a deal, newest first. The deal writer''s only read.';
COMMENT ON FUNCTION public.crm_deal_email_texts_list(TEXT, UUID) IS
  '540 (CRM mail K5): every email text of a deal for the deal view (the app checks who may see them first).';
COMMENT ON FUNCTION public.crm_delete_deal_email_text(TEXT, UUID, TEXT) IS
  '540 (CRM mail K7): admin delete of one email text (the app checks admin); writes email_text_deleted; returns the deal.';
COMMENT ON FUNCTION public.crm_add_email_attachment(TEXT, UUID, TEXT, TEXT, BIGINT, TEXT, UUID, UUID, TEXT) IS
  '540 (CRM mail K3, A6): a file we sent, kind email_attachment, on an open deal; queues deal_file_read. Idempotent on the storage path. 23514 DETAIL deal_closed, email_attachment_limit, file_too_large.';
COMMENT ON FUNCTION public.crm_deal_file_storage(TEXT) IS
  '540 (CRM mail K6): deal files of a workspace, {files, bytes, email_attachment_files, email_attachment_bytes}; files and bytes count every kind.';

REVOKE ALL ON FUNCTION public.crm_mail_check_refs(TEXT, UUID, UUID) FROM PUBLIC, anon, authenticated;
REVOKE ALL ON FUNCTION public.crm_store_deal_email_text(TEXT, UUID, UUID, UUID, TEXT, TEXT, TEXT, TEXT, TEXT, TIMESTAMPTZ) FROM PUBLIC, anon, authenticated;
REVOKE ALL ON FUNCTION public.crm_deal_email_texts_for(TEXT, UUID, UUID, INT) FROM PUBLIC, anon, authenticated;
REVOKE ALL ON FUNCTION public.crm_deal_email_texts_list(TEXT, UUID) FROM PUBLIC, anon, authenticated;
REVOKE ALL ON FUNCTION public.crm_delete_deal_email_text(TEXT, UUID, TEXT) FROM PUBLIC, anon, authenticated;
REVOKE ALL ON FUNCTION public.crm_add_email_attachment(TEXT, UUID, TEXT, TEXT, BIGINT, TEXT, UUID, UUID, TEXT) FROM PUBLIC, anon, authenticated;
REVOKE ALL ON FUNCTION public.crm_deal_file_storage(TEXT) FROM PUBLIC, anon, authenticated;

GRANT EXECUTE ON FUNCTION public.crm_mail_check_refs(TEXT, UUID, UUID) TO service_role;
GRANT EXECUTE ON FUNCTION public.crm_store_deal_email_text(TEXT, UUID, UUID, UUID, TEXT, TEXT, TEXT, TEXT, TEXT, TIMESTAMPTZ) TO service_role;
GRANT EXECUTE ON FUNCTION public.crm_deal_email_texts_for(TEXT, UUID, UUID, INT) TO service_role;
GRANT EXECUTE ON FUNCTION public.crm_deal_email_texts_list(TEXT, UUID) TO service_role;
GRANT EXECUTE ON FUNCTION public.crm_delete_deal_email_text(TEXT, UUID, TEXT) TO service_role;
GRANT EXECUTE ON FUNCTION public.crm_add_email_attachment(TEXT, UUID, TEXT, TEXT, BIGINT, TEXT, UUID, UUID, TEXT) TO service_role;
GRANT EXECUTE ON FUNCTION public.crm_deal_file_storage(TEXT) TO service_role;
