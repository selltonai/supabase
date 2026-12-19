-- ============================================================
-- Migration: 571_crm-auto-lists
-- Date:      2026-12-19
-- Purpose:   Automatic CRM lists, build 1 (PLAN_CRM_AUTO_LISTS_2026_12_18.md, confirmed on its defaults: L2, L3, L7 to L9,
--            L12 to L16). Lists that Sellton makes and keeps by itself, held ONLY in crm_list_members (new source `crm`):
--            a CRM list never sets companies.crm_list_id and never has crm_raw_records, so crm_list_delete_preview and
--            crm_list_delete_batch (which read only those two) count and delete no company or person for it.
--            1. crm_lists: source `crm`; connection_id, remote_list_id, remote_kind, auto_kind, synced_at, sync_error,
--               frozen_at (the columns builds 2 and 3 need too, so this table is changed once); one list per kind of a
--               connection (crm_all), one per remote list or import or status key.
--            2. crm_list_members: source `crm`. A member row of a CRM list is written only with source `crm` and a `crm`
--               row only into a CRM list (trigger), so no hand edit lands in a list the next sync would undo (L8).
--            3. The switch `list_everything` (on by default, L14) in crm_switch_default (557's list plus it).
--            4. crm_auto_list_apply: adds and removes members of a CRM list in one transaction, sets row_count and
--               synced_at (for the mirrors of build 2; build 1 calls it nowhere but proves it).
--            5. crm_all_list_refresh: the everything list of one connection made, kept in step with the connection's live
--               links (crm_external_ids: not deleted, merged, private, archived or tombstoned) as a set (L3: the companies,
--               and the people who belong to none of them), frozen while the connection is disconnected, taken up again by
--               a new connection to the same account (L13), removed when the switch is off. No CRM call.
--            6. crm_import_list_make: one list per finished CRM file import, "Import: {file name}, {date}", holding the
--               companies and people the file created or matched (L16); it does not change after. An undo removes it
--               (trigger on crm_imports, as 521's lookups).
--            7. Deleting an everything list turns its switch off, so the next sync does not make it again (L9).
--            8. crm_list_copy: "Copy to a new list", a manual list with the CRM list's members as they are (L8).
--            One layer: no vendor name in this file; the list's provider word is crm_provider_display_name.
-- Rollback:  rollback/571_crm-auto-lists.rollback.sql (removes the CRM lists and their member rows, never a record).
-- ============================================================
SET LOCAL lock_timeout = '10s';

-- ------------------------------------------------------------
-- 1. crm_lists
-- ------------------------------------------------------------
ALTER TABLE public.crm_lists
  ADD COLUMN IF NOT EXISTS connection_id  uuid REFERENCES public.crm_connections(id) ON DELETE SET NULL,
  ADD COLUMN IF NOT EXISTS remote_list_id text,
  ADD COLUMN IF NOT EXISTS remote_kind    text,
  ADD COLUMN IF NOT EXISTS auto_kind      text,
  ADD COLUMN IF NOT EXISTS synced_at      timestamptz,
  ADD COLUMN IF NOT EXISTS sync_error     text,
  ADD COLUMN IF NOT EXISTS frozen_at      timestamptz;

ALTER TABLE public.crm_lists DROP CONSTRAINT IF EXISTS crm_lists_source_check;
ALTER TABLE public.crm_lists ADD CONSTRAINT crm_lists_source_check
  CHECK (source = ANY (ARRAY['csv_import'::text, 'manual'::text, 'campaign_output'::text, 'crm'::text]));
ALTER TABLE public.crm_lists DROP CONSTRAINT IF EXISTS crm_lists_auto_kind_check;
ALTER TABLE public.crm_lists ADD CONSTRAINT crm_lists_auto_kind_check
  CHECK (auto_kind IS NULL OR auto_kind = ANY (ARRAY['crm_all'::text, 'crm_mirror'::text, 'crm_import'::text, 'crm_status'::text]));
-- a CRM list has its kind, and only a CRM list has one
ALTER TABLE public.crm_lists DROP CONSTRAINT IF EXISTS crm_lists_crm_kind_check;
ALTER TABLE public.crm_lists ADD CONSTRAINT crm_lists_crm_kind_check
  CHECK ((source = 'crm') = (auto_kind IS NOT NULL));
ALTER TABLE public.crm_lists DROP CONSTRAINT IF EXISTS crm_lists_remote_kind_check;
ALTER TABLE public.crm_lists ADD CONSTRAINT crm_lists_remote_kind_check
  CHECK (remote_kind IS NULL OR remote_kind = ANY (ARRAY['company'::text, 'person'::text]));
ALTER TABLE public.crm_lists DROP CONSTRAINT IF EXISTS crm_lists_remote_list_id_check;
ALTER TABLE public.crm_lists ADD CONSTRAINT crm_lists_remote_list_id_check
  CHECK (remote_list_id IS NULL OR length(remote_list_id) BETWEEN 1 AND 300);
ALTER TABLE public.crm_lists DROP CONSTRAINT IF EXISTS crm_lists_sync_error_check;
ALTER TABLE public.crm_lists ADD CONSTRAINT crm_lists_sync_error_check
  CHECK (sync_error IS NULL OR length(sync_error) <= 500);

COMMENT ON COLUMN public.crm_lists.connection_id IS
  '571: the CRM connection a list of source crm follows (for an import list: the file connection of the import). NULL for other lists.';
COMMENT ON COLUMN public.crm_lists.remote_list_id IS
  '571: what the list follows in its connection: a CRM list id (crm_mirror), the import id (crm_import), a status key (crm_status). NULL for crm_all.';
COMMENT ON COLUMN public.crm_lists.auto_kind IS
  '571: crm_all (everything of a connection), crm_mirror (a CRM list), crm_import (one file import), crm_status (a status list).';
COMMENT ON COLUMN public.crm_lists.frozen_at IS
  '571: no longer kept in step (the connection is disconnected, or the CRM list is gone); its last members stay.';

-- One everything list per connection; one list per remote list, import or status key of a connection.
CREATE UNIQUE INDEX IF NOT EXISTS idx_crm_lists_one_all_per_connection
  ON public.crm_lists (connection_id) WHERE auto_kind = 'crm_all' AND connection_id IS NOT NULL;
CREATE UNIQUE INDEX IF NOT EXISTS idx_crm_lists_one_per_remote_list
  ON public.crm_lists (connection_id, auto_kind, remote_list_id)
  WHERE connection_id IS NOT NULL AND remote_list_id IS NOT NULL;
CREATE INDEX IF NOT EXISTS idx_crm_lists_auto_kind
  ON public.crm_lists (organization_id, auto_kind) WHERE auto_kind IS NOT NULL;

-- ------------------------------------------------------------
-- 2. crm_list_members: source crm, and the read-only rule
-- ------------------------------------------------------------
ALTER TABLE public.crm_list_members DROP CONSTRAINT IF EXISTS crm_list_members_source_check;
ALTER TABLE public.crm_list_members ADD CONSTRAINT crm_list_members_source_check
  CHECK (source = ANY (ARRAY['manual'::text, 'campaign_selection'::text, 'play'::text, 'crm'::text]));

CREATE OR REPLACE FUNCTION public.crm_list_members_crm_only()
RETURNS trigger
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = public, pg_temp
AS $$
DECLARE
  v_crm boolean;
BEGIN
  SELECT l.source = 'crm' INTO v_crm FROM public.crm_lists l WHERE l.id = NEW.list_id;
  IF COALESCE(v_crm, false) <> (NEW.source = 'crm') THEN
    RAISE EXCEPTION 'crm_list_members: a list kept in step with a CRM takes no hand edits'
      USING ERRCODE = '22023', DETAIL = 'crm_list_read_only';
  END IF;
  RETURN NEW;
END;
$$;
DROP TRIGGER IF EXISTS trg_crm_list_members_crm_only ON public.crm_list_members;
CREATE TRIGGER trg_crm_list_members_crm_only
  BEFORE INSERT OR UPDATE OF list_id, source ON public.crm_list_members
  FOR EACH ROW EXECUTE FUNCTION public.crm_list_members_crm_only();

-- ------------------------------------------------------------
-- 3. The switch list_everything (557's list plus it)
-- ------------------------------------------------------------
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
    WHEN 'list_everything'   THEN true
  END
$$;

-- ------------------------------------------------------------
-- 4. crm_auto_list_apply
-- ------------------------------------------------------------
CREATE OR REPLACE FUNCTION public.crm_auto_list_apply(
  p_organization_id     text,
  p_list_id             uuid,
  p_add_company_ids     uuid[],
  p_add_contact_ids     uuid[],
  p_remove_company_ids  uuid[],
  p_remove_contact_ids  uuid[]
) RETURNS jsonb
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = public, pg_temp
AS $$
DECLARE
  v_list public.crm_lists;
  v_added integer := 0; v_more integer := 0; v_removed integer := 0; v_gone integer := 0;
BEGIN
  SELECT * INTO v_list FROM public.crm_lists l
   WHERE l.id = p_list_id AND l.organization_id = p_organization_id FOR UPDATE;
  IF NOT FOUND THEN
    RETURN jsonb_build_object('list_found', false);
  END IF;
  IF v_list.source <> 'crm' THEN
    RAISE EXCEPTION 'crm_auto_list_apply: not a list kept in step with a CRM' USING ERRCODE = '22023', DETAIL = 'not_a_crm_list';
  END IF;

  DELETE FROM public.crm_list_members m
   WHERE m.list_id = p_list_id AND m.organization_id = p_organization_id
     AND m.company_id = ANY (COALESCE(p_remove_company_ids, '{}'));
  GET DIAGNOSTICS v_removed = ROW_COUNT;
  DELETE FROM public.crm_list_members m
   WHERE m.list_id = p_list_id AND m.organization_id = p_organization_id
     AND m.contact_id = ANY (COALESCE(p_remove_contact_ids, '{}'));
  GET DIAGNOSTICS v_gone = ROW_COUNT;

  -- only records of this workspace; one row each (the unique indexes of 315)
  INSERT INTO public.crm_list_members (list_id, organization_id, company_id, source)
  SELECT DISTINCT p_list_id, p_organization_id, c.id, 'crm'
    FROM public.companies c
   WHERE c.organization_id = p_organization_id AND c.id = ANY (COALESCE(p_add_company_ids, '{}'))
  ON CONFLICT (list_id, organization_id, company_id) WHERE company_id IS NOT NULL DO NOTHING;
  GET DIAGNOSTICS v_added = ROW_COUNT;
  INSERT INTO public.crm_list_members (list_id, organization_id, contact_id, source)
  SELECT DISTINCT p_list_id, p_organization_id, p.id, 'crm'
    FROM public.contacts p
   WHERE p.organization_id = p_organization_id AND p.id = ANY (COALESCE(p_add_contact_ids, '{}'))
  ON CONFLICT (list_id, organization_id, contact_id) WHERE contact_id IS NOT NULL DO NOTHING;
  GET DIAGNOSTICS v_more = ROW_COUNT;

  UPDATE public.crm_lists l
     SET row_count = (SELECT count(*) FROM public.crm_list_members m WHERE m.list_id = p_list_id),
         synced_at = now(), sync_error = NULL, updated_at = now()
   WHERE l.id = p_list_id;
  RETURN jsonb_build_object('list_found', true, 'added', v_added + v_more, 'removed', v_removed + v_gone);
END;
$$;

-- ------------------------------------------------------------
-- 5. crm_all_list_refresh
-- ------------------------------------------------------------
CREATE OR REPLACE FUNCTION public.crm_all_list_refresh(
  p_organization_id text,
  p_connection_id   uuid
) RETURNS jsonb
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = public, pg_temp
AS $$
DECLARE
  v_conn public.crm_connections;
  v_list public.crm_lists;
  v_word text;
  v_owner text;
  v_added integer := 0; v_more integer := 0; v_removed integer := 0; v_gone integer := 0;
BEGIN
  SELECT * INTO v_conn FROM public.crm_connections c
   WHERE c.id = p_connection_id AND c.organization_id = p_organization_id;
  IF NOT FOUND THEN
    RETURN jsonb_build_object('skipped', 'no_connection');
  END IF;
  IF v_conn.provider = 'csv' OR NOT public.crm_provider_is_crm(v_conn.provider) THEN
    RETURN jsonb_build_object('skipped', 'not_a_crm');
  END IF;

  SELECT * INTO v_list FROM public.crm_lists l
   WHERE l.connection_id = p_connection_id AND l.auto_kind = 'crm_all' FOR UPDATE;

  -- L9, L14: off means no list. Removing it removes the list and its member rows only.
  IF NOT public.crm_switch_on(v_conn.settings, 'list_everything') THEN
    IF v_list.id IS NOT NULL THEN
      DELETE FROM public.crm_lists l WHERE l.id = v_list.id;
      RETURN jsonb_build_object('list_id', v_list.id, 'removed', true);
    END IF;
    RETURN jsonb_build_object('skipped', 'switched_off');
  END IF;

  -- L13: a disconnected connection keeps its list, frozen, with its last members.
  IF v_conn.status = 'disconnected' THEN
    IF v_list.id IS NOT NULL AND v_list.frozen_at IS NULL THEN
      UPDATE public.crm_lists l SET frozen_at = now(), sync_error = 'disconnected', updated_at = now() WHERE l.id = v_list.id;
    END IF;
    RETURN jsonb_build_object('list_id', v_list.id, 'frozen', v_list.id IS NOT NULL);
  END IF;

  -- L13: a new connection to the same account takes up the list of the old one, so no list is made twice.
  IF v_list.id IS NULL AND v_conn.remote_account_id IS NOT NULL THEN
    SELECT l.* INTO v_list
      FROM public.crm_lists l
      JOIN public.crm_connections o ON o.id = l.connection_id
     WHERE l.organization_id = p_organization_id AND l.auto_kind = 'crm_all'
       AND o.id <> p_connection_id AND o.provider = v_conn.provider
       AND o.remote_account_id = v_conn.remote_account_id AND o.status = 'disconnected'
     ORDER BY l.created_at DESC
     LIMIT 1
     FOR UPDATE OF l;
    IF v_list.id IS NOT NULL THEN
      UPDATE public.crm_lists l SET connection_id = p_connection_id, frozen_at = NULL, sync_error = NULL, updated_at = now()
       WHERE l.id = v_list.id;
    END IF;
  END IF;

  IF v_list.id IS NULL THEN
    v_word := COALESCE(public.crm_provider_display_name(v_conn.provider), v_conn.provider);
    -- L12: the list's person is the admin who turned it on, else who connected the CRM
    v_owner := COALESCE(NULLIF(v_conn.settings #>> '{switches,list_everything,by}', ''), v_conn.created_by);
    INSERT INTO public.crm_lists (organization_id, name, source, row_count, user_id, connection_id, auto_kind)
    VALUES (p_organization_id, v_word || ': everything', 'crm', 0, v_owner, p_connection_id, 'crm_all')
    ON CONFLICT (connection_id) WHERE auto_kind = 'crm_all' AND connection_id IS NOT NULL DO NOTHING;
    SELECT * INTO v_list FROM public.crm_lists l
     WHERE l.connection_id = p_connection_id AND l.auto_kind = 'crm_all' FOR UPDATE;
  END IF;

  -- L3, L7: the connection's live links. A record deleted, merged away, made private or archived in the CRM, or deleted in
  -- Sellton, leaves; the record it was merged into stays through its own link.
  CREATE TEMP TABLE IF NOT EXISTS _crm_all_want (object text, id uuid) ON COMMIT DROP;
  DELETE FROM pg_temp._crm_all_want;
  INSERT INTO pg_temp._crm_all_want (object, id)
  SELECT 'company', c.id
    FROM public.crm_external_ids x
    JOIN public.companies c ON c.id = x.sellton_id AND c.organization_id = p_organization_id
   WHERE x.connection_id = p_connection_id AND x.organization_id = p_organization_id AND x.object = 'company'
     AND x.remote_deleted_at IS NULL AND x.merged_into_remote_id IS NULL AND x.private_remote_at IS NULL
     AND x.archived_remote_at IS NULL AND x.tombstoned_at IS NULL
  GROUP BY c.id;
  INSERT INTO pg_temp._crm_all_want (object, id)
  SELECT 'person', p.id
    FROM public.crm_external_ids x
    JOIN public.contacts p ON p.id = x.sellton_id AND p.organization_id = p_organization_id
   WHERE x.connection_id = p_connection_id AND x.organization_id = p_organization_id AND x.object = 'person'
     AND x.remote_deleted_at IS NULL AND x.merged_into_remote_id IS NULL AND x.private_remote_at IS NULL
     AND x.archived_remote_at IS NULL AND x.tombstoned_at IS NULL
     AND NOT EXISTS (SELECT 1 FROM public.company_contacts cc
                       JOIN pg_temp._crm_all_want w ON w.object = 'company' AND w.id = cc.company_id
                      WHERE cc.contact_id = p.id AND cc.organization_id = p_organization_id)
  GROUP BY p.id;

  DELETE FROM public.crm_list_members m
   WHERE m.list_id = v_list.id AND m.company_id IS NOT NULL
     AND NOT EXISTS (SELECT 1 FROM pg_temp._crm_all_want w WHERE w.object = 'company' AND w.id = m.company_id);
  GET DIAGNOSTICS v_removed = ROW_COUNT;
  DELETE FROM public.crm_list_members m
   WHERE m.list_id = v_list.id AND m.contact_id IS NOT NULL
     AND NOT EXISTS (SELECT 1 FROM pg_temp._crm_all_want w WHERE w.object = 'person' AND w.id = m.contact_id);
  GET DIAGNOSTICS v_gone = ROW_COUNT;
  INSERT INTO public.crm_list_members (list_id, organization_id, company_id, source)
  SELECT v_list.id, p_organization_id, w.id, 'crm' FROM pg_temp._crm_all_want w WHERE w.object = 'company'
  ON CONFLICT (list_id, organization_id, company_id) WHERE company_id IS NOT NULL DO NOTHING;
  GET DIAGNOSTICS v_added = ROW_COUNT;
  INSERT INTO public.crm_list_members (list_id, organization_id, contact_id, source)
  SELECT v_list.id, p_organization_id, w.id, 'crm' FROM pg_temp._crm_all_want w WHERE w.object = 'person'
  ON CONFLICT (list_id, organization_id, contact_id) WHERE contact_id IS NOT NULL DO NOTHING;
  GET DIAGNOSTICS v_more = ROW_COUNT;
  DELETE FROM pg_temp._crm_all_want;

  UPDATE public.crm_lists l
     SET row_count = (SELECT count(*) FROM public.crm_list_members m WHERE m.list_id = v_list.id),
         synced_at = now(), sync_error = NULL, frozen_at = NULL, updated_at = now()
   WHERE l.id = v_list.id;
  RETURN jsonb_build_object('list_id', v_list.id, 'added', v_added + v_more, 'removed', v_removed + v_gone);
END;
$$;

-- ------------------------------------------------------------
-- 6. crm_import_list_make, and the undo removes it
-- ------------------------------------------------------------
CREATE OR REPLACE FUNCTION public.crm_import_list_make(
  p_organization_id text,
  p_import_id       uuid
) RETURNS jsonb
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = public, pg_temp
AS $$
DECLARE
  v_import public.crm_imports;
  v_connection uuid;
  v_list uuid;
  v_name text;
  v_companies integer := 0; v_people integer := 0;
BEGIN
  SELECT * INTO v_import FROM public.crm_imports i
   WHERE i.id = p_import_id AND i.organization_id = p_organization_id AND i.kind = 'import' FOR UPDATE;
  IF NOT FOUND THEN
    RETURN jsonb_build_object('skipped', 'not_found');
  END IF;
  IF v_import.status <> 'done' OR v_import.run_id IS NULL THEN
    RETURN jsonb_build_object('skipped', 'not_done');
  END IF;
  SELECT l.id INTO v_list FROM public.crm_lists l
   WHERE l.organization_id = p_organization_id AND l.auto_kind = 'crm_import' AND l.remote_list_id = p_import_id::text;
  IF v_list IS NOT NULL THEN
    RETURN jsonb_build_object('list_id', v_list, 'made', false);
  END IF;
  SELECT r.connection_id INTO v_connection FROM public.crm_sync_runs r WHERE r.id = v_import.run_id;

  v_name := 'Import: ' || COALESCE(NULLIF(btrim(v_import.file_name), ''), 'file') || ', '
            || to_char(COALESCE(v_import.finished_at, now()) AT TIME ZONE 'UTC', 'FMDD Mon YYYY');
  INSERT INTO public.crm_lists (organization_id, name, source, row_count, user_id, connection_id, remote_list_id,
                                remote_kind, auto_kind, synced_at)
  VALUES (p_organization_id, left(v_name, 255), 'crm', 0, v_import.created_by, v_connection, p_import_id::text,
          CASE WHEN v_import.object IN ('company', 'person') THEN v_import.object END, 'crm_import', now())
  RETURNING id INTO v_list;

  -- What the file created or matched (its staged rows of this run, through their links), never what it skipped.
  CREATE TEMP TABLE IF NOT EXISTS _crm_import_want (object text, id uuid) ON COMMIT DROP;
  DELETE FROM pg_temp._crm_import_want;
  INSERT INTO pg_temp._crm_import_want (object, id)
  SELECT 'company', c.id
    FROM public.crm_sync_records s
    JOIN public.crm_external_ids x ON x.connection_id = s.connection_id AND x.object = s.object AND x.remote_id = s.remote_id
    JOIN public.companies c ON c.id = x.sellton_id AND c.organization_id = p_organization_id
   WHERE s.run_id = v_import.run_id AND s.object = 'company'
     AND s.outcome IN ('created', 'matched', 'updated', 'unchanged') AND x.tombstoned_at IS NULL
  GROUP BY c.id;
  INSERT INTO pg_temp._crm_import_want (object, id)
  SELECT 'person', p.id
    FROM public.crm_sync_records s
    JOIN public.crm_external_ids x ON x.connection_id = s.connection_id AND x.object = s.object AND x.remote_id = s.remote_id
    JOIN public.contacts p ON p.id = x.sellton_id AND p.organization_id = p_organization_id
   WHERE s.run_id = v_import.run_id AND s.object = 'person'
     AND s.outcome IN ('created', 'matched', 'updated', 'unchanged') AND x.tombstoned_at IS NULL
     AND NOT EXISTS (SELECT 1 FROM public.company_contacts cc
                       JOIN pg_temp._crm_import_want w ON w.object = 'company' AND w.id = cc.company_id
                      WHERE cc.contact_id = p.id AND cc.organization_id = p_organization_id)
  GROUP BY p.id;
  INSERT INTO public.crm_list_members (list_id, organization_id, company_id, source)
  SELECT v_list, p_organization_id, w.id, 'crm' FROM pg_temp._crm_import_want w WHERE w.object = 'company';
  GET DIAGNOSTICS v_companies = ROW_COUNT;
  INSERT INTO public.crm_list_members (list_id, organization_id, contact_id, source)
  SELECT v_list, p_organization_id, w.id, 'crm' FROM pg_temp._crm_import_want w WHERE w.object = 'person';
  GET DIAGNOSTICS v_people = ROW_COUNT;
  DELETE FROM pg_temp._crm_import_want;

  UPDATE public.crm_lists l SET row_count = v_companies + v_people, updated_at = now() WHERE l.id = v_list;
  RETURN jsonb_build_object('list_id', v_list, 'made', true, 'companies', v_companies, 'people', v_people);
END;
$$;

CREATE OR REPLACE FUNCTION public.crm_drop_import_list()
RETURNS trigger
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = public, pg_temp
AS $$
BEGIN
  DELETE FROM public.crm_lists l
   WHERE l.organization_id = NEW.organization_id AND l.auto_kind = 'crm_import' AND l.remote_list_id = NEW.id::text;
  RETURN NULL;
END;
$$;
DROP TRIGGER IF EXISTS trg_crm_drop_import_list ON public.crm_imports;
CREATE TRIGGER trg_crm_drop_import_list
  AFTER UPDATE OF status ON public.crm_imports
  FOR EACH ROW WHEN (NEW.status IN ('undoing', 'undone') AND OLD.status IS DISTINCT FROM NEW.status)
  EXECUTE FUNCTION public.crm_drop_import_list();

-- ------------------------------------------------------------
-- 7. Deleting an everything list turns its switch off (L9)
-- ------------------------------------------------------------
CREATE OR REPLACE FUNCTION public.crm_all_list_deleted()
RETURNS trigger
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = public, pg_temp
AS $$
BEGIN
  BEGIN
    -- a connection that is disconnected or gone keeps its switch as it is
    IF EXISTS (SELECT 1 FROM public.crm_connections c
                WHERE c.id = OLD.connection_id AND c.organization_id = OLD.organization_id AND c.status <> 'disconnected') THEN
      PERFORM public.crm_set_connection_switch(OLD.organization_id, OLD.connection_id, 'list_everything', false, NULL, NULL);
    END IF;
  EXCEPTION WHEN OTHERS THEN
    RAISE WARNING 'crm_all_list_deleted: the switch of connection % was not turned off: %', OLD.connection_id, SQLERRM;
  END;
  RETURN NULL;
END;
$$;
DROP TRIGGER IF EXISTS trg_crm_all_list_deleted ON public.crm_lists;
CREATE TRIGGER trg_crm_all_list_deleted
  AFTER DELETE ON public.crm_lists
  FOR EACH ROW WHEN (OLD.auto_kind = 'crm_all' AND OLD.connection_id IS NOT NULL)
  EXECUTE FUNCTION public.crm_all_list_deleted();

-- ------------------------------------------------------------
-- 8. crm_list_copy
-- ------------------------------------------------------------
CREATE OR REPLACE FUNCTION public.crm_list_copy(
  p_organization_id text,
  p_list_id         uuid,
  p_name            text,
  p_user_id         text
) RETURNS jsonb
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = public, pg_temp
AS $$
DECLARE
  v_list public.crm_lists;
  v_new uuid;
  v_rows integer := 0;
BEGIN
  SELECT * INTO v_list FROM public.crm_lists l WHERE l.id = p_list_id AND l.organization_id = p_organization_id;
  IF NOT FOUND THEN
    RETURN jsonb_build_object('list_found', false);
  END IF;
  IF v_list.source <> 'crm' THEN
    RAISE EXCEPTION 'crm_list_copy: only a list kept in step with a CRM is copied here' USING ERRCODE = '22023',
      DETAIL = 'not_a_crm_list';
  END IF;
  IF NULLIF(btrim(p_name), '') IS NULL OR length(btrim(p_name)) > 255 THEN
    RAISE EXCEPTION 'crm_list_copy: a name of 1 to 255 characters is required' USING ERRCODE = '22023', DETAIL = 'bad_name';
  END IF;
  INSERT INTO public.crm_lists (organization_id, name, description, source, row_count, user_id,
                                is_existing_connections)
  VALUES (p_organization_id, btrim(p_name), v_list.description, 'manual', 0, NULLIF(p_user_id, ''),
          v_list.is_existing_connections)
  RETURNING id INTO v_new;
  INSERT INTO public.crm_list_members (list_id, organization_id, company_id, contact_id, source)
  SELECT v_new, p_organization_id, m.company_id, m.contact_id, 'manual'
    FROM public.crm_list_members m
   WHERE m.list_id = p_list_id AND m.organization_id = p_organization_id;
  GET DIAGNOSTICS v_rows = ROW_COUNT;
  UPDATE public.crm_lists l SET row_count = v_rows WHERE l.id = v_new;
  RETURN jsonb_build_object('list_found', true, 'list_id', v_new, 'row_count', v_rows);
END;
$$;

REVOKE ALL ON FUNCTION public.crm_list_members_crm_only() FROM PUBLIC, anon, authenticated;
REVOKE ALL ON FUNCTION public.crm_auto_list_apply(text, uuid, uuid[], uuid[], uuid[], uuid[]) FROM PUBLIC, anon, authenticated;
REVOKE ALL ON FUNCTION public.crm_all_list_refresh(text, uuid) FROM PUBLIC, anon, authenticated;
REVOKE ALL ON FUNCTION public.crm_import_list_make(text, uuid) FROM PUBLIC, anon, authenticated;
REVOKE ALL ON FUNCTION public.crm_drop_import_list() FROM PUBLIC, anon, authenticated;
REVOKE ALL ON FUNCTION public.crm_all_list_deleted() FROM PUBLIC, anon, authenticated;
REVOKE ALL ON FUNCTION public.crm_list_copy(text, uuid, text, text) FROM PUBLIC, anon, authenticated;
GRANT EXECUTE ON FUNCTION public.crm_auto_list_apply(text, uuid, uuid[], uuid[], uuid[], uuid[]) TO service_role;
GRANT EXECUTE ON FUNCTION public.crm_all_list_refresh(text, uuid) TO service_role;
GRANT EXECUTE ON FUNCTION public.crm_import_list_make(text, uuid) TO service_role;
GRANT EXECUTE ON FUNCTION public.crm_list_copy(text, uuid, text, text) TO service_role;
