-- Reverses 518: 515's functions, no continuing cron. The indexes and the column go. An undo under way is 'done' again for 515's
-- function, which goes on with it (its window is opened for a day when it has closed).
SET LOCAL lock_timeout = '10s';

DO $$
BEGIN
  IF to_regnamespace('cron') IS NOT NULL THEN
    IF EXISTS (SELECT 1 FROM cron.job WHERE jobname = 'sellton-crm-undos') THEN
      PERFORM cron.unschedule('sellton-crm-undos');
    END IF;
  END IF;
END;
$$;
DROP TRIGGER IF EXISTS trg_crm_import_not_while_undoing ON public.crm_imports;
DROP FUNCTION IF EXISTS public.crm_import_not_while_undoing();
DROP FUNCTION IF EXISTS public.crm_continue_undos();
DROP FUNCTION IF EXISTS public.crm_begin_undo(text, uuid);
DROP FUNCTION IF EXISTS public.crm_end_undo(text, uuid);
UPDATE public.crm_imports SET status = 'done', undo_until = GREATEST(undo_until, now() + interval '1 day') WHERE status = 'undoing';
ALTER TABLE public.crm_imports DROP CONSTRAINT IF EXISTS crm_imports_status_check;
ALTER TABLE public.crm_imports ADD CONSTRAINT crm_imports_status_check
  CHECK (status IN ('waiting', 'running', 'done', 'failed', 'undone'));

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
    v_before := NULL;
    SELECT e.sellton_id INTO v_before FROM public.crm_external_ids e
    WHERE e.connection_id = v_connection AND e.object = 'deal' AND e.remote_id = v_key AND e.tombstoned_at IS NULL;
    IF v_before IS NOT NULL THEN
      key := v_key; deal_id := v_before; created := TRUE; skip_reason := NULL; existing_deal_id := NULL;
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
          SET sellton_id = EXCLUDED.sellton_id, created_run_id = EXCLUDED.created_run_id, updated_at = NOW();
      END IF;

      key := v_key; deal_id := v_deal; created := TRUE; skip_reason := NULL; existing_deal_id := NULL;
      RETURN NEXT;
    EXCEPTION WHEN OTHERS THEN
      GET STACKED DIAGNOSTICS v_state = RETURNED_SQLSTATE, v_detail = PG_EXCEPTION_DETAIL;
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
  v_since TIMESTAMPTZ;
  v_limit INTEGER := LEAST(GREATEST(COALESCE(p_limit, 2000), 1), 5000);
  v_link RECORD;
  v_deals INTEGER := 0;
  v_contacts INTEGER := 0;
  v_companies INTEGER := 0;
  v_kept INTEGER := 0;
  v_seen INTEGER := 0;
  v_keep BOOLEAN;
  v_left BOOLEAN;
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
  IF v_import.status NOT IN ('done', 'failed') OR v_import.run_id IS NULL OR v_import.finished_at IS NULL THEN
    RAISE EXCEPTION 'The import has not finished' USING ERRCODE = '22023', DETAIL = 'import_not_done';
  END IF;
  IF v_import.undo_until IS NULL OR NOW() > v_import.undo_until THEN
    RAISE EXCEPTION 'The undo window of this import has closed' USING ERRCODE = '22023', DETAIL = 'undo_window_closed';
  END IF;
  v_since := v_import.finished_at;

  PERFORM SET_CONFIG('app.crm_suppress_notifications', 'true', TRUE);

  -- deals, then people, then companies: a company is only free once its deals and people are gone
  FOR v_link IN
    SELECT e.id AS link_id, e.object, e.sellton_id, e.created_at AS made_at
    FROM public.crm_external_ids e
    WHERE e.organization_id = p_organization_id AND e.created_run_id = v_import.run_id
      AND e.object IN ('deal', 'person', 'company')
    ORDER BY CASE e.object WHEN 'deal' THEN 1 WHEN 'person' THEN 2 ELSE 3 END, e.id
    LIMIT v_limit
  LOOP
    v_seen := v_seen + 1;
    v_keep := FALSE;
    -- 515: the end of the part that made it, not of the last one: what a person changed in between is theirs
    SELECT COALESCE(MIN((s.value ->> 'ended_at')::TIMESTAMPTZ), v_import.finished_at) INTO v_since
    FROM JSONB_ARRAY_ELEMENTS(v_import.restarts) AS s(value)
    WHERE (s.value ->> 'restarted_at')::TIMESTAMPTZ >= v_link.made_at;
    -- 515: a record somebody deleted since (or that went with one above) is not kept, its link goes
    IF (v_link.object = 'deal' AND NOT EXISTS (SELECT 1 FROM public.deals d WHERE d.id = v_link.sellton_id))
       OR (v_link.object = 'person' AND NOT EXISTS (SELECT 1 FROM public.contacts c WHERE c.id = v_link.sellton_id))
       OR (v_link.object = 'company' AND NOT EXISTS (SELECT 1 FROM public.companies c WHERE c.id = v_link.sellton_id)) THEN
      DELETE FROM public.crm_external_ids WHERE id = v_link.link_id;
      CONTINUE;
    END IF;
    BEGIN
      IF v_link.object = 'deal' THEN
        v_keep := NOT EXISTS (SELECT 1 FROM public.deals d WHERE d.id = v_link.sellton_id
                                AND d.organization_id = p_organization_id AND d.updated_at <= v_since);
        IF NOT v_keep THEN
          DELETE FROM public.deals d WHERE d.id = v_link.sellton_id AND d.organization_id = p_organization_id;
          v_deals := v_deals + 1;
        END IF;
      ELSIF v_link.object = 'person' THEN
        v_keep := NOT EXISTS (SELECT 1 FROM public.contacts c WHERE c.id = v_link.sellton_id
                                AND c.organization_id = p_organization_id AND c.updated_at <= v_since)
          OR EXISTS (SELECT 1 FROM public.campaign_contacts cc WHERE cc.contact_id = v_link.sellton_id)
          OR EXISTS (SELECT 1 FROM public.deal_people dp WHERE dp.contact_id = v_link.sellton_id)
          OR EXISTS (SELECT 1 FROM public.deals d WHERE d.primary_contact_id = v_link.sellton_id);
        IF NOT v_keep THEN
          DELETE FROM public.contacts c WHERE c.id = v_link.sellton_id AND c.organization_id = p_organization_id;
          v_contacts := v_contacts + 1;
        END IF;
      ELSE
        v_keep := NOT EXISTS (SELECT 1 FROM public.companies c WHERE c.id = v_link.sellton_id
                                AND c.organization_id = p_organization_id AND c.updated_at <= v_since)
          OR EXISTS (SELECT 1 FROM public.deals d WHERE d.company_id = v_link.sellton_id)
          OR EXISTS (SELECT 1 FROM public.company_contacts cc WHERE cc.company_id = v_link.sellton_id)
          OR EXISTS (SELECT 1 FROM public.campaign_companies cc WHERE cc.company_id = v_link.sellton_id);
        IF NOT v_keep THEN
          DELETE FROM public.companies c WHERE c.id = v_link.sellton_id AND c.organization_id = p_organization_id;
          v_companies := v_companies + 1;
        END IF;
      END IF;
    EXCEPTION WHEN foreign_key_violation OR restrict_violation THEN
      v_keep := TRUE;
    END;

    IF v_keep THEN
      -- kept for good: the link stays, without the import's mark, so the next call does not look at it again
      UPDATE public.crm_external_ids SET created_run_id = NULL, updated_at = NOW() WHERE id = v_link.link_id;
      v_kept := v_kept + 1;
    ELSE
      -- gone: the link goes too, so a later import makes the record again
      DELETE FROM public.crm_external_ids WHERE id = v_link.link_id;
    END IF;
  END LOOP;

  v_left := v_seen >= v_limit AND EXISTS (
    SELECT 1 FROM public.crm_external_ids e
    WHERE e.organization_id = p_organization_id AND e.created_run_id = v_import.run_id
      AND e.object IN ('deal', 'person', 'company')
  );

  v_counts := COALESCE(v_import.counts->'undo', '{}'::JSONB);
  v_counts := JSONB_BUILD_OBJECT(
    'deals', COALESCE((v_counts->>'deals')::INTEGER, 0) + v_deals,
    'contacts', COALESCE((v_counts->>'contacts')::INTEGER, 0) + v_contacts,
    'companies', COALESCE((v_counts->>'companies')::INTEGER, 0) + v_companies,
    'kept', COALESCE((v_counts->>'kept')::INTEGER, 0) + v_kept
  );
  UPDATE public.crm_imports i
  SET counts = i.counts || JSONB_BUILD_OBJECT('undo', v_counts),
      status = CASE WHEN v_left THEN i.status ELSE 'undone' END,
      undone_at = CASE WHEN v_left THEN i.undone_at ELSE NOW() END,
      updated_at = NOW()
  WHERE i.id = p_import_id;

  RETURN JSONB_BUILD_OBJECT('deals', v_deals, 'contacts', v_contacts, 'companies', v_companies, 'kept', v_kept,
                            'done', NOT v_left);
END;
$$;

COMMENT ON FUNCTION public.crm_undo_import(TEXT, UUID, INTEGER) IS
  '485, 515: undo an import, done or failed, within its window: deletes only records the import''s run created (crm_external_ids.created_run_id) and that nothing touched since the import finished; at most p_limit records a call; repeat until done.';
DROP FUNCTION IF EXISTS public.crm_undo_delete(public.crm_imports, text, uuid[]);
DROP FUNCTION IF EXISTS public.crm_undo_check(text, uuid);
DROP FUNCTION IF EXISTS public.crm_undo_left(text, uuid);
DROP FUNCTION IF EXISTS public.crm_import_part_end(jsonb, timestamptz, timestamptz);
DROP INDEX IF EXISTS public.idx_crm_imports_org_file;
DROP INDEX IF EXISTS public.idx_crm_imports_undoing;
ALTER TABLE public.crm_imports DROP COLUMN IF EXISTS file_sha256;
DROP TABLE IF EXISTS public.crm_import_repeats;
DROP INDEX IF EXISTS public.idx_crm_external_ids_own;
ALTER TABLE public.crm_external_ids DROP COLUMN IF EXISTS own_id;
DROP INDEX IF EXISTS public.idx_deals_close_contact_id_fk;
DROP INDEX IF EXISTS public.idx_deal_people_contact_id_fk;
DROP INDEX IF EXISTS public.idx_mobile_scheduled_actions_contact_id_fk;
DROP INDEX IF EXISTS public.idx_company_signal_contact_use_contact_id_fk;
DROP INDEX IF EXISTS public.idx_crm_mailbox_messages_contact_id_fk;
DROP INDEX IF EXISTS public.idx_company_signal_workspace_deal_id_fk;
DROP INDEX IF EXISTS public.idx_crm_mailbox_outbox_deal_id_fk;
DROP INDEX IF EXISTS public.idx_people_search_request_companies_company_id_fk;
DROP INDEX IF EXISTS public.idx_company_offers_company_id_fk;
