-- ============================================================
-- Rollback: 540_crm-mail-texts-and-sent-files
-- Reverses 540: the email texts table and its functions are dropped (the stored texts are lost); the deal files of kind
-- email_attachment are deleted with their text chunks (the stored files in the bucket organization-files, prefix
-- deal-files/, are not deleted by SQL: list them with the storage API and remove them by hand); the three deal_files
-- columns go; the kind check, the 20 per deal limit (486's body), the crm_jobs kinds and the activity type list go back.
-- Waiting email_attachment_fetch jobs and email_text_deleted timeline rows are deleted first.
-- The app (W-2, W-5) and Modal (M-3, M-4, M-5) of CRM mail must be rolled back first.
-- ============================================================
SET LOCAL lock_timeout = '10s';

DROP FUNCTION IF EXISTS public.crm_deal_file_storage(TEXT);
DROP FUNCTION IF EXISTS public.crm_add_email_attachment(TEXT, UUID, TEXT, TEXT, BIGINT, TEXT, UUID, UUID, TEXT);
DROP FUNCTION IF EXISTS public.crm_delete_deal_email_text(TEXT, UUID, TEXT);
DROP FUNCTION IF EXISTS public.crm_deal_email_texts_list(TEXT, UUID);
DROP FUNCTION IF EXISTS public.crm_deal_email_texts_for(TEXT, UUID, UUID, INT);
DROP FUNCTION IF EXISTS public.crm_store_deal_email_text(TEXT, UUID, UUID, UUID, TEXT, TEXT, TEXT, TEXT, TEXT, TIMESTAMPTZ);
DROP FUNCTION IF EXISTS public.crm_mail_check_refs(TEXT, UUID, UUID);
DROP TABLE IF EXISTS public.deal_email_texts;

-- crm_jobs kinds without email_attachment_fetch
DELETE FROM public.crm_jobs WHERE kind = 'email_attachment_fetch';
DO $$
DECLARE
  v_kinds text[];
BEGIN
  SELECT array_agg(m.t[1] ORDER BY m.n) INTO v_kinds
    FROM pg_constraint c, regexp_matches(pg_get_constraintdef(c.oid), '''([a-z_0-9]+)''', 'g') WITH ORDINALITY AS m(t, n)
   WHERE c.conrelid = 'public.crm_jobs'::regclass AND c.conname = 'crm_jobs_kind_check'
     AND m.t[1] <> 'email_attachment_fetch';
  ALTER TABLE public.crm_jobs DROP CONSTRAINT crm_jobs_kind_check;
  EXECUTE format('ALTER TABLE public.crm_jobs ADD CONSTRAINT crm_jobs_kind_check CHECK (kind IN (%s))',
                 (SELECT string_agg(quote_literal(t), ', ' ORDER BY n) FROM unnest(v_kinds) WITH ORDINALITY AS u(t, n)));
END;
$$;

-- deal_files back to 486
DELETE FROM public.deal_files WHERE kind = 'email_attachment';
ALTER TABLE public.deal_files DROP CONSTRAINT IF EXISTS deal_files_direction_check;
ALTER TABLE public.deal_files DROP CONSTRAINT IF EXISTS deal_files_kind_check;
ALTER TABLE public.deal_files ADD CONSTRAINT deal_files_kind_check CHECK (kind IN ('proposal', 'contract', 'notes', 'other'));
DROP INDEX IF EXISTS public.idx_deal_files_contact_id_fk;
DROP INDEX IF EXISTS public.idx_deal_files_source_mailbox_message_id_fk;
ALTER TABLE public.deal_files DROP COLUMN IF EXISTS source_mailbox_message_id;
ALTER TABLE public.deal_files DROP COLUMN IF EXISTS contact_id;
ALTER TABLE public.deal_files DROP COLUMN IF EXISTS direction;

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

-- the activity type list without email_text_deleted
DELETE FROM public.deal_activities WHERE activity_type = 'email_text_deleted';
DO $$
DECLARE
  v_types text[];
BEGIN
  SELECT array_agg(m.t[1] ORDER BY m.n) INTO v_types
    FROM pg_constraint c, regexp_matches(pg_get_constraintdef(c.oid), '''([a-z_0-9]+)''', 'g') WITH ORDINALITY AS m(t, n)
   WHERE c.conrelid = 'public.deal_activities'::regclass AND c.conname = 'deal_activities_type_check'
     AND m.t[1] <> 'email_text_deleted';
  ALTER TABLE public.deal_activities DROP CONSTRAINT IF EXISTS deal_activities_type_check_back;
  EXECUTE format('ALTER TABLE public.deal_activities ADD CONSTRAINT deal_activities_type_check_back CHECK (activity_type IN (%s)) NOT VALID',
                 (SELECT string_agg(quote_literal(t), ', ' ORDER BY n) FROM unnest(v_types) WITH ORDINALITY AS u(t, n)));
  ALTER TABLE public.deal_activities VALIDATE CONSTRAINT deal_activities_type_check_back;
  ALTER TABLE public.deal_activities DROP CONSTRAINT deal_activities_type_check;
  ALTER TABLE public.deal_activities RENAME CONSTRAINT deal_activities_type_check_back TO deal_activities_type_check;
END;
$$;
