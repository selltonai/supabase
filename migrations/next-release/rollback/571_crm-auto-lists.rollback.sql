-- Rollback of 571_crm-auto-lists: the CRM lists go (their member rows with them, ON DELETE CASCADE); no company, person or
-- other list is touched. The switch list_everything leaves crm_switch_default (557's list); a stored entry of it in
-- crm_connections.settings stays and is read by nothing.
SET LOCAL lock_timeout = '10s';

DROP TRIGGER IF EXISTS trg_crm_all_list_deleted ON public.crm_lists;
DROP TRIGGER IF EXISTS trg_crm_drop_import_list ON public.crm_imports;
DROP TRIGGER IF EXISTS trg_crm_list_members_crm_only ON public.crm_list_members;

DELETE FROM public.crm_list_members WHERE source = 'crm';
DELETE FROM public.crm_lists WHERE source = 'crm';

DROP FUNCTION IF EXISTS public.crm_list_copy(text, uuid, text, text);
DROP FUNCTION IF EXISTS public.crm_all_list_deleted();
DROP FUNCTION IF EXISTS public.crm_drop_import_list();
DROP FUNCTION IF EXISTS public.crm_import_list_make(text, uuid);
DROP FUNCTION IF EXISTS public.crm_all_list_refresh(text, uuid);
DROP FUNCTION IF EXISTS public.crm_auto_list_apply(text, uuid, uuid[], uuid[], uuid[], uuid[]);
DROP FUNCTION IF EXISTS public.crm_list_members_crm_only();

CREATE OR REPLACE FUNCTION public.crm_switch_default(p_name text)
RETURNS boolean
LANGUAGE sql
IMMUTABLE
AS $$
  SELECT CASE p_name
    WHEN 'watch_companies'   THEN false
    WHEN 'push_signals'      THEN false
    WHEN 'push_touches'      THEN false
    WHEN 'push_tasks'        THEN true
    WHEN 'push_deal_changes' THEN true
    WHEN 'push_record_edits' THEN true
    WHEN 'push_fill_blanks'  THEN true
    WHEN 'push_person_notes' THEN true
    WHEN 'push_pipeline'     THEN true
    WHEN 'apply_names'       THEN true
  END
$$;

ALTER TABLE public.crm_list_members DROP CONSTRAINT IF EXISTS crm_list_members_source_check;
ALTER TABLE public.crm_list_members ADD CONSTRAINT crm_list_members_source_check
  CHECK (source = ANY (ARRAY['manual'::text, 'campaign_selection'::text, 'play'::text]));

DROP INDEX IF EXISTS public.idx_crm_lists_auto_kind;
DROP INDEX IF EXISTS public.idx_crm_lists_one_per_remote_list;
DROP INDEX IF EXISTS public.idx_crm_lists_one_all_per_connection;

ALTER TABLE public.crm_lists DROP CONSTRAINT IF EXISTS crm_lists_sync_error_check;
ALTER TABLE public.crm_lists DROP CONSTRAINT IF EXISTS crm_lists_remote_list_id_check;
ALTER TABLE public.crm_lists DROP CONSTRAINT IF EXISTS crm_lists_remote_kind_check;
ALTER TABLE public.crm_lists DROP CONSTRAINT IF EXISTS crm_lists_crm_kind_check;
ALTER TABLE public.crm_lists DROP CONSTRAINT IF EXISTS crm_lists_auto_kind_check;
ALTER TABLE public.crm_lists DROP CONSTRAINT IF EXISTS crm_lists_source_check;
ALTER TABLE public.crm_lists ADD CONSTRAINT crm_lists_source_check
  CHECK (source = ANY (ARRAY['csv_import'::text, 'manual'::text, 'campaign_output'::text]));

ALTER TABLE public.crm_lists
  DROP COLUMN IF EXISTS frozen_at,
  DROP COLUMN IF EXISTS sync_error,
  DROP COLUMN IF EXISTS synced_at,
  DROP COLUMN IF EXISTS auto_kind,
  DROP COLUMN IF EXISTS remote_kind,
  DROP COLUMN IF EXISTS remote_list_id,
  DROP COLUMN IF EXISTS connection_id;
