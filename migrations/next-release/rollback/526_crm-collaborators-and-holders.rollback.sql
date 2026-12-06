-- Reverses 526: 504's project_contact_to_crm_deal; the cut 2 functions, the four activity types (their rows go) and the two
-- tables go. Roll back the app (W-2) and Modal (M-2) first. Not recoverable: collaborators, holders and the activity rows of
-- the four types. Tasks cancelled with cancel_reason holder_changed stay cancelled.
SET LOCAL lock_timeout = '10s';

-- 523's bodies, unchanged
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
  v_conn_default TEXT;   -- 523
  v_conn_creator TEXT;   -- 523
  v_from TEXT;           -- 523: 'import' or 'connection' when a default owner was taken
  v_row_owner TEXT;      -- 523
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
  -- 523 (B1): the connection's default owner, the third in the owner order
  SELECT c.default_owner_user_id, c.created_by INTO v_conn_default, v_conn_creator FROM public.crm_connections c
  WHERE c.id = v_connection AND c.organization_id = p_organization_id;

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

    -- 523 (B1): the owner, in this order: the row's owner when a member; the import's default owner; the connection's default
    -- owner; the importing user when a member; who made the connection when a member. None of them: the row is skipped (owner_missing), below, after the repeat checks.
    v_row_owner := NULLIF(BTRIM(r->>'owner_user_id'), '');
    v_from := NULL;
    v_owner := public.crm_member_or_null(p_organization_id, v_row_owner);
    IF v_owner IS NULL THEN
      v_owner := public.crm_member_or_null(p_organization_id, v_import.default_owner_user_id);
      IF v_owner IS NOT NULL THEN v_from := 'import'; END IF;
    END IF;
    IF v_owner IS NULL THEN
      v_owner := public.crm_member_or_null(p_organization_id, v_conn_default);
      IF v_owner IS NOT NULL THEN v_from := 'connection'; END IF;
    END IF;
    IF v_owner IS NULL THEN
      v_owner := COALESCE(public.crm_member_or_null(p_organization_id, v_import.created_by),
                          public.crm_member_or_null(p_organization_id, v_conn_creator));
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

    -- 523 (B1): a deal never lands without an owner
    IF v_owner IS NULL THEN
      key := v_key; deal_id := NULL; created := FALSE; skip_reason := 'owner_missing'; existing_deal_id := NULL;
      RETURN NEXT; CONTINUE;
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

      -- 523 (B1): the row took a default owner: one issue on the import's run, in the same write as the deal
      IF v_from IS NOT NULL AND v_connection IS NOT NULL THEN
        INSERT INTO public.crm_sync_issues (organization_id, connection_id, run_id, object, remote_id, kind, reason, sellton_id)
        VALUES (p_organization_id, v_connection, v_import.run_id, 'deal', v_key, 'owner_defaulted',
                public.crm_owner_defaulted_reason(v_from, COALESCE(NULLIF(BTRIM(r->>'owner_remote_id'), ''), v_row_owner), v_owner),
                v_deal);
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

CREATE OR REPLACE FUNCTION public.crm_sync_deals(
  p_organization_id text,
  p_connection_id   uuid,
  p_run_id          uuid,
  p_rows            jsonb
) RETURNS TABLE (key text, deal_id uuid, created boolean, updated boolean, skip_reason text, existing_deal_id uuid)
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = public, pg_temp
AS $$
#variable_conflict use_column
DECLARE
  v_rows        jsonb := public.crm_sync_rows(p_organization_id, p_rows);
  v_default_currency text;
  r             jsonb;
  v_people      jsonb;
  v_labels      jsonb;
  v_here        boolean;
  v_dead        boolean;
  v_elsewhere   boolean;
  v_skip        text;
  v_existing    uuid;
  v_deal        public.deals;
  v_id          uuid;
  v_link        public.crm_external_ids;
  v_company     uuid;
  v_pipeline    uuid;
  v_stage_id    uuid;
  v_meaning     text;
  v_status      text;
  v_stage       text;
  v_currency    text;
  v_amount      numeric;
  v_owner       text;
  v_main        uuid;
  v_closed      timestamptz;
  v_reason      uuid;
  v_reason_code text;
  v_reason_text text;
  v_changes     boolean;
  v_new         boolean;
  v_touched     uuid[] := '{}'::uuid[];
  v_won         uuid[] := '{}'::uuid[];
  v_state text; v_detail text;
  v_conn_default text;            -- 523
  v_runner      text;             -- 523: who ran the import of this run when a member, else who connected when a member
  v_imp_creator text;             -- 523
  v_import_default text;          -- 523
  v_from        text;             -- 523: 'import' or 'connection' when a default owner was taken
  v_writes_owner boolean;         -- 523
  v_old_suppress text := current_setting('app.crm_suppress_notifications', true);
BEGIN
  PERFORM public.crm_connection_of(p_organization_id, p_connection_id);
  IF p_run_id IS NOT NULL AND NOT EXISTS (
    SELECT 1 FROM public.crm_sync_runs s WHERE s.id = p_run_id AND s.connection_id = p_connection_id
  ) THEN
    RAISE EXCEPTION 'crm_sync_deals: no such run of this connection' USING ERRCODE = 'P0002', DETAIL = 'run_not_found';
  END IF;

  -- 523 (B2): the defaults of the owner order. The import of this run (when the run is an import's), the connection's.
  SELECT c.default_owner_user_id, c.created_by INTO v_conn_default, v_runner
    FROM public.crm_connections c WHERE c.id = p_connection_id;
  IF p_run_id IS NOT NULL THEN
    SELECT i.default_owner_user_id, i.created_by INTO v_import_default, v_imp_creator
      FROM public.crm_imports i
     WHERE i.run_id = p_run_id AND i.organization_id = p_organization_id AND i.kind = 'import'
     ORDER BY i.created_at DESC LIMIT 1;
  END IF;
  v_runner := COALESCE(public.crm_member_or_null(p_organization_id, v_imp_creator),
                       public.crm_member_or_null(p_organization_id, v_runner));

  SELECT os.default_deal_currency INTO v_default_currency
  FROM public.organization_settings os WHERE os.organization_id = p_organization_id LIMIT 1;
  PERFORM public.ensure_crm_close_reasons(p_organization_id);

  PERFORM set_config('app.crm_suppress_notifications', 'true', true);
  PERFORM set_config('app.crm_actor', 'system', true);
  PERFORM set_config('app.crm_actor_user_id', '', true);
  PERFORM set_config('app.crm_contact_id', '', true);

  FOR r IN SELECT value FROM jsonb_array_elements(v_rows) LOOP
    v_skip := NULL; v_existing := NULL; v_id := NULL; v_deal := NULL; v_link := NULL; v_company := NULL;
    v_pipeline := NULL; v_stage_id := NULL; v_meaning := NULL; v_amount := NULL; v_main := NULL; v_reason := NULL;
    v_reason_code := NULL; v_reason_text := NULL; v_new := false;
    BEGIN
      -- the deal: the row's, else the one this remote id is linked to already
      v_id := NULLIF(r->>'deal_id', '')::uuid;
      SELECT * INTO v_link FROM public.crm_external_ids x
       WHERE x.connection_id = p_connection_id AND x.organization_id = p_organization_id
         AND x.object = 'deal' AND x.remote_id = r->>'key';
      IF v_link.tombstoned_at IS NOT NULL THEN
        v_skip := 'tombstoned';
      ELSIF v_id IS NULL THEN
        SELECT d.id INTO v_id FROM public.deals d
         WHERE d.id = v_link.sellton_id AND d.organization_id = p_organization_id;
      END IF;
      IF v_skip IS NULL AND v_id IS NOT NULL THEN
        SELECT * INTO v_deal FROM public.deals d
         WHERE d.id = v_id AND d.organization_id = p_organization_id FOR UPDATE;
      END IF;

      -- 516 (F4): a person moved the deal to another pipeline and that waits to be sent, or is being sent, whatever its
      -- attempts: a row that names another pipeline does not write it back. Asked under the deal's row lock, which the move
      -- (512) takes too, so a move beside this page is seen. `not_stored` is read again by id (507).
      IF v_skip IS NULL AND v_deal.id IS NOT NULL AND r ? 'pipeline_id'
         AND NULLIF(r->>'pipeline_id', '')::uuid IS DISTINCT FROM v_deal.pipeline_id
         AND (EXISTS (
                SELECT 1 FROM public.crm_sync_outbox o
                 WHERE o.connection_id = p_connection_id AND o.object = 'deal' AND o.sellton_id = v_deal.id
                   AND o.status = 'waiting' AND 'pipeline_id' = ANY (o.fields))
              OR EXISTS (
                SELECT 1 FROM public.crm_sync_outbox o
                 WHERE o.connection_id = p_connection_id AND o.object = 'deal' AND o.sellton_id = v_deal.id
                   AND o.status = 'in_flight' AND 'pipeline_id' = ANY (o.fields))) THEN
        v_skip := 'not_stored';
      END IF;

      IF v_id IS NULL OR r ? 'company_id' THEN
        v_company := NULLIF(r->>'company_id', '')::uuid;
        IF v_skip IS NULL AND (v_company IS NULL OR NOT EXISTS (
          SELECT 1 FROM public.companies c WHERE c.id = v_company AND c.organization_id = p_organization_id)) THEN
          v_skip := 'company_not_found';
        END IF;
      ELSE
        v_company := v_deal.company_id;
      END IF;

      IF v_id IS NULL OR r ? 'pipeline_id' THEN
        v_pipeline := NULLIF(r->>'pipeline_id', '')::uuid;
        IF v_skip IS NULL AND (v_pipeline IS NULL OR NOT EXISTS (
          SELECT 1 FROM public.pipelines p WHERE p.id = v_pipeline AND p.organization_id = p_organization_id)) THEN
          v_skip := 'pipeline_not_found';
        END IF;
      ELSE
        v_pipeline := v_deal.pipeline_id;
      END IF;

      v_stage_id := NULLIF(r->>'pipeline_stage_id', '')::uuid;
      IF v_skip IS NULL AND v_stage_id IS NOT NULL THEN
        SELECT s.meaning INTO v_meaning FROM public.pipeline_stages s
         WHERE s.id = v_stage_id AND s.pipeline_id = v_pipeline AND s.organization_id = p_organization_id;
        IF v_meaning IS NULL THEN
          v_skip := 'stage_not_in_pipeline';
        END IF;
      END IF;

      v_status := lower(COALESCE(NULLIF(btrim(r->>'status'), ''),
                                 CASE v_deal.stage WHEN 'WON' THEN 'won' WHEN 'LOST' THEN 'lost' ELSE 'open' END));
      IF v_skip IS NULL AND v_status NOT IN ('open', 'won', 'lost') THEN
        v_skip := 'bad_status';
      END IF;

      v_currency := upper(NULLIF(btrim(r->>'currency'), ''));
      IF v_skip IS NULL AND v_currency IS NOT NULL AND v_currency !~ '^[A-Z]{3}$' THEN
        v_skip := 'bad_currency';
      END IF;

      IF v_skip IS NULL THEN
        BEGIN
          v_amount := NULLIF(btrim(r->>'amount'), '')::numeric(14, 2);
          IF v_amount < 0 OR v_amount = 'NaN'::numeric THEN
            v_skip := 'bad_amount';
          END IF;
        EXCEPTION WHEN invalid_text_representation OR numeric_value_out_of_range THEN
          v_skip := 'bad_amount';
        END;
      END IF;

      IF v_skip IS NULL AND v_id IS NOT NULL AND v_deal.id IS NULL THEN
        v_skip := 'deal_not_found';
      END IF;

      -- a deal the row names must be this connection's (or linked to none): never another connection's
      IF v_skip IS NULL AND NULLIF(r->>'deal_id', '') IS NOT NULL THEN
        IF v_link.sellton_id <> v_id THEN
          v_skip := 'deal_not_linked';
        ELSE
          SELECT COALESCE(bool_or(x.connection_id = p_connection_id AND x.tombstoned_at IS NULL), false),
                 COALESCE(bool_or(x.connection_id = p_connection_id AND x.tombstoned_at IS NOT NULL), false),
                 COALESCE(bool_or(x.connection_id <> p_connection_id), false)
            INTO v_here, v_dead, v_elsewhere
            FROM public.crm_external_ids x
           WHERE x.organization_id = p_organization_id AND x.object = 'deal' AND x.sellton_id = v_id;
          v_skip := CASE WHEN v_here THEN NULL WHEN v_dead THEN 'tombstoned' WHEN v_elsewhere THEN 'deal_not_linked' END;
        END IF;
      END IF;

      IF v_skip IS NULL AND v_status = 'open' THEN
        SELECT d.id INTO v_existing FROM public.deals d
         WHERE d.organization_id = p_organization_id AND d.company_id = v_company AND d.pipeline_id = v_pipeline
           AND d.closed_at IS NULL AND d.id IS DISTINCT FROM v_id
         LIMIT 1;
        IF v_existing IS NOT NULL THEN
          v_skip := 'open_deal_in_pipeline';
        END IF;
      END IF;

      IF v_skip IS NOT NULL THEN
        key := r->>'key'; deal_id := NULL; created := false; updated := false; skip_reason := v_skip;
        existing_deal_id := v_existing;
        RETURN NEXT; CONTINUE;
      END IF;

      -- 523 (B2): the owner, in this order: the row's owner when a member; the import's default owner; the connection's
      -- default owner; for a new deal, who ran the import when a member, else who connected when a member. A new deal with
      -- none of them is skipped (owner_missing). A deal that is there and whose row writes an owner nobody is paired with takes
      -- the defaults; without one it keeps its owner (a deal never lands without an owner; 503's U6 emptied it).
      v_from := NULL;
      v_owner := public.crm_member_or_null(p_organization_id, r->>'owner_user_id');
      v_writes_owner := v_id IS NULL OR (r ? 'owner_user_id' AND COALESCE((r->>'write_owner')::boolean, false));
      IF v_owner IS NULL AND v_writes_owner THEN
        v_owner := public.crm_member_or_null(p_organization_id, v_import_default);
        IF v_owner IS NOT NULL THEN v_from := 'import'; END IF;
        IF v_owner IS NULL THEN
          v_owner := public.crm_member_or_null(p_organization_id, v_conn_default);
          IF v_owner IS NOT NULL THEN v_from := 'connection'; END IF;
        END IF;
        IF v_owner IS NULL AND v_id IS NULL THEN
          v_owner := public.crm_member_or_null(p_organization_id, v_runner);
        END IF;
        IF v_owner IS NULL AND v_id IS NOT NULL THEN
          v_owner := v_deal.owner_user_id;
        END IF;
        IF v_owner IS NULL AND v_id IS NULL THEN
          key := r->>'key'; deal_id := NULL; created := false; updated := false; skip_reason := 'owner_missing';
          existing_deal_id := NULL;
          RETURN NEXT; CONTINUE;
        END IF;
        -- a deal that has this owner already is told once, not on every pull
        IF v_id IS NOT NULL AND v_deal.owner_user_id IS NOT DISTINCT FROM v_owner THEN
          v_from := NULL;
        END IF;
      END IF;
      v_people := COALESCE(NULLIF(r->'contact_ids', 'null'::jsonb), '[]'::jsonb);

      -- the main person: the first of the row's people who is linked to the company (349's activity scope)
      SELECT x.id::uuid INTO v_main
      FROM jsonb_array_elements_text(v_people) WITH ORDINALITY AS x(id, n)
      JOIN public.company_contacts cc
        ON cc.contact_id = x.id::uuid AND cc.company_id = v_company AND cc.organization_id = p_organization_id
      ORDER BY x.n LIMIT 1;

      v_stage := CASE v_status WHEN 'won' THEN 'WON' WHEN 'lost' THEN 'LOST' ELSE public.crm_meaning_stage(v_meaning) END;
      v_closed := NULLIF(r->>'closed_at', '')::timestamptz;

      -- the close reason: the row's code, else (a text without a code of this workspace) the CRM's own reason
      IF v_status <> 'open' THEN
        v_reason_text := left(NULLIF(btrim(r->>'close_reason_text'), ''), 2000);
        SELECT cr.id, cr.code INTO v_reason, v_reason_code FROM public.close_reasons cr
         WHERE cr.organization_id = p_organization_id AND cr.outcome = v_status
           AND cr.code = NULLIF(btrim(r->>'close_reason_code'), '');
        IF v_reason IS NULL AND v_reason_text IS NOT NULL THEN
          SELECT cr.id, cr.code INTO v_reason, v_reason_code FROM public.close_reasons cr
           WHERE cr.organization_id = p_organization_id AND cr.outcome = v_status AND cr.code = 'crm_reason';
        END IF;
      END IF;

      IF v_id IS NULL THEN
        INSERT INTO public.deals (
          organization_id, company_id, primary_contact_id, owner_user_id, name, stage, amount, currency,
          creation_source, source_kind, nurture_enabled, pipeline_id, pipeline_stage_id, expected_close_date,
          closed_at, closed_by, close_reason_id, close_reason_code, close_reason_text,
          created_at, stage_updated_at, last_activity_at
        ) VALUES (
          p_organization_id, v_company, v_main, v_owner,
          COALESCE(NULLIF(btrim(r->>'name'), ''), (SELECT c.name FROM public.companies c WHERE c.id = v_company)),
          COALESCE(v_stage, 'LEAD'), v_amount, COALESCE(v_currency, v_default_currency, 'USD'),
          'manual', 'crm_sync', false, v_pipeline, v_stage_id, NULLIF(r->>'expected_close_date', '')::date,
          CASE WHEN v_status <> 'open' THEN COALESCE(v_closed, now()) END,
          CASE WHEN v_status <> 'open' THEN 'crm_sync' END,
          v_reason, v_reason_code, v_reason_text,
          COALESCE(NULLIF(r->>'created_at', '')::timestamptz, now()),
          CASE WHEN v_status <> 'open' THEN COALESCE(v_closed, now()) ELSE now() END,
          COALESCE(CASE WHEN v_status <> 'open' THEN v_closed END, NULLIF(r->>'created_at', '')::timestamptz, now())
        ) RETURNING id INTO v_id;
        v_new := true;

        INSERT INTO public.crm_external_ids (organization_id, connection_id, object, sellton_id, remote_id, created_run_id,
                                             last_pulled_at)
        VALUES (p_organization_id, p_connection_id, 'deal', v_id, r->>'key', p_run_id, now())
        ON CONFLICT (connection_id, object, remote_id) DO UPDATE
          SET sellton_id = EXCLUDED.sellton_id, created_run_id = EXCLUDED.created_run_id, field_hash = NULL,
              remote_deleted_at = NULL, last_pulled_at = now(), updated_at = now();
      ELSE
        v_stage := COALESCE(v_stage,
                            CASE WHEN v_deal.stage IN ('WON', 'LOST') OR v_deal.pipeline_id IS DISTINCT FROM v_pipeline
                                 THEN 'LEAD' ELSE v_deal.stage END);
        v_changes := v_stage IS DISTINCT FROM v_deal.stage;
        -- "closed, no reason given" says nothing about a deal already closed: Sellton's own reason stays
        IF NOT v_changes AND v_reason_code = 'crm_reason' AND v_reason_text IS NULL THEN
          v_reason := NULL; v_reason_code := NULL;
        END IF;
        -- no code in the row: the code of a deal that stays closed the same way stays
        IF NOT v_changes AND NOT r ? 'close_reason_code' THEN
          v_reason := NULL; v_reason_code := NULL;
        END IF;

        -- closed_at is in the list although 349 sets it: 352 cancels the deal's tasks on UPDATE OF closed_at
        UPDATE public.deals d SET
          company_id = v_company,
          primary_contact_id = COALESCE(v_main, CASE WHEN d.company_id = v_company THEN d.primary_contact_id END),
          stage_contact_id = CASE WHEN d.company_id = v_company THEN d.stage_contact_id END,
          pipeline_id = v_pipeline,
          pipeline_stage_id = COALESCE(v_stage_id, CASE WHEN d.pipeline_id = v_pipeline THEN d.pipeline_stage_id END),
          stage = v_stage,
          closed_at = CASE WHEN v_status = 'open' THEN NULL ELSE COALESCE(d.closed_at, v_closed, now()) END,
          name = COALESCE(NULLIF(btrim(r->>'name'), ''), d.name),
          amount = CASE WHEN NOT r ? 'amount' OR EXISTS (SELECT 1 FROM public.deal_lines l WHERE l.deal_id = d.id)
                        THEN d.amount ELSE v_amount END,
          currency = COALESCE(v_currency, d.currency),
          expected_close_date = CASE WHEN r ? 'expected_close_date' THEN NULLIF(r->>'expected_close_date', '')::date
                                     ELSE d.expected_close_date END,
          owner_user_id = CASE WHEN r ? 'owner_user_id' AND COALESCE((r->>'write_owner')::boolean, false) THEN v_owner
                               ELSE d.owner_user_id END,
          closed_by = CASE WHEN v_status = 'open' THEN NULL WHEN v_changes THEN 'crm_sync' ELSE d.closed_by END,
          close_reason_id = CASE WHEN v_changes OR v_reason IS NOT NULL THEN v_reason ELSE d.close_reason_id END,
          close_reason_code = CASE WHEN v_changes OR v_reason IS NOT NULL THEN v_reason_code ELSE d.close_reason_code END,
          close_reason_text = CASE
            WHEN v_changes THEN v_reason_text
            WHEN NOT r ? 'close_reason_text' THEN d.close_reason_text
            WHEN NOT r ? 'close_reason_code' THEN COALESCE(v_reason_text, d.close_reason_text)
            WHEN v_reason IS NULL THEN d.close_reason_text
            WHEN d.close_reason_code = v_reason_code THEN COALESCE(v_reason_text, d.close_reason_text)
            ELSE v_reason_text END,
          close_competitor = CASE WHEN v_changes THEN NULL ELSE d.close_competitor END,
          close_contact_id = CASE WHEN v_changes THEN NULL ELSE d.close_contact_id END
        WHERE d.id = v_id;

        -- the remote's close time: after a close (349 wrote now()), or when it differs by more than an hour from a
        -- deal closed before (Sellton's own close, pushed, comes back a little later and is left alone)
        IF v_status <> 'open' AND v_closed IS NOT NULL THEN
          UPDATE public.deals d
             SET closed_at = v_closed,
                 stage_updated_at = CASE WHEN v_changes THEN v_closed ELSE d.stage_updated_at END
           WHERE d.id = v_id
             AND (v_changes OR abs(extract(epoch FROM d.closed_at - v_closed)) > 3600)
             AND d.closed_at IS DISTINCT FROM v_closed;
        END IF;
      END IF;

      INSERT INTO public.deal_people (deal_id, organization_id, contact_id, role, added_by)
      SELECT v_id, p_organization_id, ct.id, 'other', 'crm_sync'
      FROM (SELECT DISTINCT x.id::uuid AS id FROM jsonb_array_elements_text(v_people) AS x(id)) wanted
      JOIN public.contacts ct ON ct.id = wanted.id AND ct.organization_id = p_organization_id
      -- 460's main-person trigger has added the main person as 'system': the pull made that row too
      ON CONFLICT (deal_id, contact_id) DO UPDATE SET added_by = 'crm_sync'
        WHERE v_new AND deal_people.added_by = 'system';

      v_labels := CASE WHEN r->'label_ids' = 'null'::jsonb THEN '[]'::jsonb ELSE r->'label_ids' END;
      IF jsonb_typeof(v_labels) = 'array' THEN
        DELETE FROM public.deal_label_links k
         WHERE k.deal_id = v_id AND k.organization_id = p_organization_id AND NOT (v_labels ? k.label_id::text);
        INSERT INTO public.deal_label_links (deal_id, label_id, organization_id)
        SELECT v_id, l.id, p_organization_id
        FROM (SELECT DISTINCT x.id::uuid AS id FROM jsonb_array_elements_text(v_labels) AS x(id)) wanted
        JOIN public.deal_labels l ON l.id = wanted.id AND l.organization_id = p_organization_id
        ON CONFLICT DO NOTHING;
      END IF;

      -- 523 (B2): the row took a default owner: one issue on the run (M sends the admins one notice per run)
      IF v_from IS NOT NULL THEN
        INSERT INTO public.crm_sync_issues (organization_id, connection_id, run_id, object, remote_id, kind, reason, sellton_id)
        VALUES (p_organization_id, p_connection_id, p_run_id, 'deal', r->>'key', 'owner_defaulted',
                public.crm_owner_defaulted_reason(v_from, COALESCE(NULLIF(btrim(r->>'owner_remote_id'), ''),
                                                                   NULLIF(btrim(r->>'owner_user_id'), '')), v_owner),
                v_id);
      END IF;

      v_touched := v_touched || v_id;
      IF v_status = 'won' THEN
        v_won := v_won || v_company;
      END IF;
      key := r->>'key'; deal_id := v_id; created := v_new; updated := NOT v_new; skip_reason := NULL;
      existing_deal_id := NULL;
      RETURN NEXT;
    EXCEPTION WHEN OTHERS THEN
      GET STACKED DIAGNOSTICS v_state = RETURNED_SQLSTATE, v_detail = PG_EXCEPTION_DETAIL;
      v_existing := NULL;
      IF v_state = '23505' THEN
        SELECT d.id INTO v_existing FROM public.deals d
         WHERE d.organization_id = p_organization_id AND d.company_id = v_company AND d.pipeline_id = v_pipeline
           AND d.closed_at IS NULL AND d.id IS DISTINCT FROM v_id LIMIT 1;
      END IF;
      key := r->>'key'; deal_id := NULL; created := false; updated := false; existing_deal_id := v_existing;
      skip_reason := CASE WHEN v_existing IS NOT NULL THEN 'open_deal_in_pipeline'
                          ELSE left('refused:' || v_state || ':' || COALESCE(v_detail, ''), 120) END;
      RETURN NEXT;
    END;
  END LOOP;

  -- The sweep's clock: this connection's links of what was written, and of companies a win made customers (465).
  UPDATE public.crm_external_ids x SET last_pulled_at = now(), updated_at = now()
   WHERE x.connection_id = p_connection_id AND x.organization_id = p_organization_id
     AND x.object = 'deal' AND x.sellton_id = ANY (v_touched);
  UPDATE public.crm_external_ids x SET last_pulled_at = now(), updated_at = now()
    FROM public.companies c
   WHERE x.connection_id = p_connection_id AND x.organization_id = p_organization_id
     AND x.object = 'company' AND x.sellton_id = ANY (v_won)
     AND c.id = x.sellton_id AND c.updated_at = now();

  PERFORM set_config('app.crm_suppress_notifications', COALESCE(v_old_suppress, ''), true);
END;
$$;

REVOKE ALL ON FUNCTION public.crm_import_deals(text, uuid, jsonb) FROM PUBLIC, anon, authenticated;
GRANT EXECUTE ON FUNCTION public.crm_import_deals(text, uuid, jsonb) TO service_role;
REVOKE ALL ON FUNCTION public.crm_sync_deals(text, uuid, uuid, jsonb) FROM PUBLIC, anon, authenticated;
GRANT EXECUTE ON FUNCTION public.crm_sync_deals(text, uuid, uuid, jsonb) TO service_role;
DROP FUNCTION IF EXISTS public.crm_stale_default_issues(text, uuid, uuid, text, uuid, text, text, text);
DELETE FROM public.crm_sync_issues WHERE kind = 'owner_defaulted' AND reason LIKE '%default_owner_not_member%';

-- 504's body, unchanged
CREATE OR REPLACE FUNCTION public.project_contact_to_crm_deal(p_contact_id UUID)
RETURNS UUID
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = public, pg_temp
AS $$
DECLARE
  v_contact public.contacts;
  v_company_id UUID;
  v_company_name TEXT;
  v_company_owner_id TEXT;
  v_deal_stage TEXT;
  v_deal public.deals;
  v_source_campaign_id UUID;
  v_campaign_owner_id TEXT;
  v_default_amount NUMERIC(14, 2);
  v_default_currency TEXT := 'USD';
  v_deal_found BOOLEAN := FALSE;
  v_other_active_contact_exists BOOLEAN;
  v_replacement_contact_id UUID;
  -- 457
  v_is_deal_person BOOLEAN;
  v_in_deal_play BOOLEAN;
  v_person_name TEXT;
  v_reason_id UUID;
  v_reason_code TEXT;
  -- 462
  v_play_pipeline_id UUID;
  v_target_pipeline_id UUID;
  v_open_deals INTEGER := 0;
  v_source_pipeline_id UUID;
  -- 474 (D33): a deal linked to Pipedrive or HubSpot is never changed by this automation.
  v_synced BOOLEAN;
  v_new_owner TEXT;
BEGIN
  SELECT *
  INTO v_contact
  FROM public.contacts
  WHERE id = p_contact_id;

  IF NOT FOUND OR v_contact.pipeline_stage IS NULL THEN
    RETURN NULL;
  END IF;

  v_deal_stage := public.map_contact_stage_to_deal_stage(v_contact.pipeline_stage);

  -- CLOSED_WON deliberately maps to NULL: won is a manual-only deal decision.
  IF v_deal_stage IS NULL THEN
    RETURN NULL;
  END IF;

  SELECT cc.company_id, c.name, c.assigned_to_user_id
  INTO v_company_id, v_company_name, v_company_owner_id
  FROM public.company_contacts cc
  JOIN public.companies c
    ON c.id = cc.company_id
   AND c.organization_id = cc.organization_id
  WHERE cc.contact_id = v_contact.id
    AND cc.organization_id = v_contact.organization_id
  ORDER BY cc.created_at DESC NULLS LAST, cc.id DESC
  LIMIT 1;

  IF v_company_id IS NULL THEN
    RETURN NULL;
  END IF;

  -- Attribution is only accepted when there is exactly one campaign candidate.
  -- This avoids silently calling an arbitrary latest campaign the source.
  SELECT MAX(candidate.campaign_id::TEXT)::UUID, MAX(candidate.user_id)
  INTO v_source_campaign_id, v_campaign_owner_id
  FROM (
    SELECT DISTINCT cp.id AS campaign_id, cp.user_id
    FROM public.campaign_companies cc
    JOIN public.campaigns cp
      ON cp.id = cc.campaign_id
     AND cp.organization_id = cc.organization_id
    WHERE cc.company_id = v_company_id
      AND cc.organization_id = v_contact.organization_id
  ) candidate
  HAVING COUNT(*) = 1;

  SELECT os.default_deal_amount, COALESCE(os.default_deal_currency, 'USD')
  INTO v_default_amount, v_default_currency
  FROM public.organization_settings os
  WHERE os.organization_id = v_contact.organization_id;

  -- Assignment columns are soft references in several legacy producers. Only
  -- organization members may become deal owners.
  IF v_contact.assigned_to_user_id IS NOT NULL AND NOT EXISTS (
    SELECT 1
    FROM public.user_organizations uo
    WHERE uo.organization_id = v_contact.organization_id
      AND uo.user_id = v_contact.assigned_to_user_id
  ) THEN
    v_contact.assigned_to_user_id := NULL;
  END IF;

  IF v_company_owner_id IS NOT NULL AND NOT EXISTS (
    SELECT 1
    FROM public.user_organizations uo
    WHERE uo.organization_id = v_contact.organization_id
      AND uo.user_id = v_company_owner_id
  ) THEN
    v_company_owner_id := NULL;
  END IF;

  IF v_campaign_owner_id IS NOT NULL AND NOT EXISTS (
    SELECT 1
    FROM public.user_organizations uo
    WHERE uo.organization_id = v_contact.organization_id
      AND uo.user_id = v_campaign_owner_id
  ) THEN
    v_campaign_owner_id := NULL;
  END IF;

  -- 462: the person's play and its pipeline (plan 4.3 step 2).
  SELECT cp.pipeline_id INTO v_play_pipeline_id
  FROM public.crm_contact_play(v_contact.organization_id, v_contact.id, NULL) cp;

  SELECT COUNT(*) INTO v_open_deals
  FROM public.deals d
  WHERE d.organization_id = v_contact.organization_id
    AND d.company_id = v_company_id
    AND d.closed_at IS NULL;

  -- 462: the company's open deal this person's change goes to, in plan 4.3 order.
  SELECT *
  INTO v_deal
  FROM public.deals d
  WHERE d.organization_id = v_contact.organization_id
    AND d.company_id = v_company_id
    AND d.closed_at IS NULL
  ORDER BY public.crm_deal_has_contact(d.id, v_contact.id) DESC,
           (d.pipeline_id = v_play_pipeline_id) DESC NULLS LAST,
           d.last_activity_at DESC NULLS LAST,
           d.stage_updated_at DESC NULLS LAST,
           d.id
  LIMIT 1
  FOR UPDATE;

  v_deal_found := FOUND;

  IF v_deal_stage = 'LOST' THEN
    IF NOT v_deal_found THEN
      RETURN NULL;
    END IF;

    -- 457 (C1): only a no from the deal's own people or the deal's own play acts on the deal.
    v_is_deal_person := public.crm_deal_has_contact(v_deal.id, v_contact.id);
    v_in_deal_play := v_deal.source_campaign_id IS NOT NULL AND (
      EXISTS (
        SELECT 1 FROM public.tasks t
        WHERE t.organization_id = v_contact.organization_id
          AND t.contact_id = v_contact.id
          AND t.campaign_id = v_deal.source_campaign_id
      )
      OR EXISTS (
        SELECT 1 FROM public.campaign_contacts j
        WHERE j.organization_id = v_contact.organization_id
          AND j.contact_id = v_contact.id
          AND j.campaign_id = v_deal.source_campaign_id
      )
    );
    v_person_name := COALESCE(
      NULLIF(BTRIM(v_contact.name), ''),
      NULLIF(BTRIM(CONCAT_WS(' ', v_contact.firstname, v_contact.lastname)), ''),
      'A person'
    );

    IF NOT (v_is_deal_person OR v_in_deal_play) THEN
      INSERT INTO public.deal_activities (
        deal_id, organization_id, activity_type, actor, actor_user_id, contact_id, title, metadata, bumps_last_activity
      ) VALUES (
        v_deal.id, v_deal.organization_id, 'reply_no', 'system', NULL, v_contact.id,
        LEFT(v_person_name || ' said no', 200),
        JSONB_BUILD_OBJECT('outside_deal', TRUE, 'contact_id', v_contact.id, 'deal_stage', v_deal.stage,
                           'contact_stage', v_contact.pipeline_stage),
        FALSE
      );
      RETURN v_deal.id;
    END IF;

    -- 462: once the company has two open deals, only a person of this deal keeps it open (350's rule otherwise).
    SELECT other_contact.id
    INTO v_replacement_contact_id
    FROM public.company_contacts cc
    JOIN public.contacts other_contact
      ON other_contact.id = cc.contact_id
     AND other_contact.organization_id = cc.organization_id
    WHERE cc.company_id = v_company_id
      AND cc.organization_id = v_contact.organization_id
      AND other_contact.id <> v_contact.id
      AND public.map_contact_stage_to_deal_stage(other_contact.pipeline_stage) IN (
        'LEAD',
        'MEETING_REQUESTED',
        'MEETING_BOOKED',
        'PRESENTATION',
        'NEGOTIATION',
        'AGREEMENT'
      )
      AND (v_open_deals <= 1 OR public.crm_deal_has_contact(v_deal.id, other_contact.id))
    ORDER BY public.crm_deal_stage_level(
      public.map_contact_stage_to_deal_stage(other_contact.pipeline_stage)
    ) DESC,
      GREATEST(other_contact.stage_updated_at, other_contact.last_incoming_email_at) DESC NULLS LAST,
      other_contact.id
    LIMIT 1;

    v_other_active_contact_exists := v_replacement_contact_id IS NOT NULL;

    v_synced := public.crm_deal_is_synced(v_deal.organization_id, v_deal.id);

    IF v_other_active_contact_exists AND v_deal.primary_contact_id = v_contact.id AND v_synced THEN
      -- 474 (D33): the main person stays; the owner is told once.
      PERFORM public.crm_sync_guard_record(v_deal, 'main_contact', v_contact.id, public.crm_sync_guard_title(
        'main_contact', (SELECT COALESCE(NULLIF(BTRIM(c.name), ''),
                                         NULLIF(BTRIM(CONCAT_WS(' ', c.firstname, c.lastname)), ''))
                         FROM public.contacts c WHERE c.id = v_replacement_contact_id)));
    ELSIF v_other_active_contact_exists AND v_deal.primary_contact_id = v_contact.id THEN
      PERFORM set_config('app.crm_actor', 'system', TRUE);
      PERFORM set_config('app.crm_actor_user_id', '', TRUE);
      PERFORM set_config('app.crm_contact_id', v_contact.id::TEXT, TRUE);

      UPDATE public.deals
      SET primary_contact_id = v_replacement_contact_id
      WHERE id = v_deal.id
      RETURNING * INTO v_deal;
    END IF;

    -- 457 (C2): from Meeting booked on, automation never closes; the owner decides.
    IF public.crm_deal_stage_level(v_deal.stage) >= public.crm_deal_stage_level('MEETING_BOOKED') THEN
      INSERT INTO public.deal_activities (
        deal_id, organization_id, activity_type, actor, actor_user_id, contact_id, title, metadata, bumps_last_activity
      ) VALUES (
        v_deal.id, v_deal.organization_id, 'reply_no', 'system', NULL, v_contact.id,
        LEFT(v_person_name || ' said no: decide', 200),
        JSONB_BUILD_OBJECT('needs_decision', TRUE, 'contact_id', v_contact.id, 'deal_stage', v_deal.stage,
                           'contact_stage', v_contact.pipeline_stage, 'deal_person', v_is_deal_person),
        FALSE
      );
      RETURN v_deal.id;
    END IF;

    IF v_other_active_contact_exists THEN
      INSERT INTO public.deal_activities (
        deal_id, organization_id, activity_type, actor, actor_user_id, contact_id, title, metadata, bumps_last_activity
      ) VALUES (
        v_deal.id, v_deal.organization_id, 'reply_no', 'system', NULL, v_contact.id,
        LEFT(v_person_name || ' said no', 200),
        JSONB_BUILD_OBJECT('other_person_active', TRUE, 'contact_id', v_contact.id, 'deal_stage', v_deal.stage,
                           'contact_stage', v_contact.pipeline_stage),
        FALSE
      );
      RETURN v_deal.id;
    END IF;

    -- An unsubscribe (the person's stage CLOSED_LOST) closes with its own system code; any other no with
    -- reply_not_interested.
    v_reason_code := CASE
      WHEN UPPER(COALESCE(v_contact.pipeline_stage, '')) = 'CLOSED_LOST' THEN 'reply_unsubscribe'
      ELSE 'reply_not_interested'
    END;

    -- 474 (D33): a linked deal is not closed by a reply; the owner is told once and closes it in the CRM.
    IF v_synced THEN
      -- The no stays on the timeline as kept open (457's details answer kept_open).
      INSERT INTO public.deal_activities (
        deal_id, organization_id, activity_type, actor, actor_user_id, contact_id, title, metadata, bumps_last_activity
      ) VALUES (
        v_deal.id, v_deal.organization_id, 'reply_no', 'system', NULL, v_contact.id,
        LEFT(v_person_name || ' said no', 200),
        JSONB_BUILD_OBJECT('crm_synced', TRUE, 'contact_id', v_contact.id, 'deal_stage', v_deal.stage,
                           'contact_stage', v_contact.pipeline_stage),
        FALSE
      );
      PERFORM public.crm_sync_guard_record(v_deal, 'reply_close', v_contact.id,
        public.crm_sync_guard_title('reply_close', v_person_name));
      RETURN v_deal.id;
    END IF;

    PERFORM public.ensure_crm_close_reasons(v_deal.organization_id);
    SELECT r.id INTO v_reason_id
    FROM public.close_reasons r
    WHERE r.organization_id = v_deal.organization_id
      AND r.outcome = 'lost'
      AND r.code = v_reason_code;

    PERFORM set_config('app.crm_actor', 'system', TRUE);
    PERFORM set_config('app.crm_actor_user_id', '', TRUE);
    PERFORM set_config('app.crm_contact_id', v_contact.id::TEXT, TRUE);

    UPDATE public.deals
    SET stage = 'LOST',
        stage_contact_id = v_contact.id,
        closed_by = 'reply',
        close_reason_code = v_reason_code,
        close_reason_id = v_reason_id,
        close_contact_id = v_contact.id
    WHERE id = v_deal.id
    RETURNING * INTO v_deal;

    UPDATE public.deal_activities activity
    SET metadata = activity.metadata || JSONB_BUILD_OBJECT(
      'close_reason_code', v_reason_code, 'closed_by', 'reply', 'contact_id', v_contact.id
    )
    WHERE activity.id = (
      SELECT candidate.id
      FROM public.deal_activities candidate
      WHERE candidate.deal_id = v_deal.id
        AND candidate.activity_type = 'stage_change'
        AND candidate.metadata->>'to' = 'LOST'
      ORDER BY candidate.created_at DESC, candidate.id DESC
      LIMIT 1
    );

    RETURN v_deal.id;
  END IF;

  -- 462: a positive stage of a person in a play goes to the deal of the play's pipeline (plan 4.4). When the deal
  -- found is not the person's own and sits in another pipeline, the deal of the play's pipeline is used, or made.
  -- A play pipeline that is not active gives the default pipeline (core plan 4.8: no new deal enters it).
  IF v_play_pipeline_id IS NOT NULL
     AND NOT (v_deal_found AND public.crm_deal_has_contact(v_deal.id, v_contact.id)) THEN
    SELECT CASE WHEN p.state = 'active' THEN p.id END INTO v_target_pipeline_id
    FROM public.pipelines p
    WHERE p.id = v_play_pipeline_id AND p.organization_id = v_contact.organization_id;
    v_target_pipeline_id := COALESCE(
      v_target_pipeline_id, public.ensure_crm_default_pipeline(v_contact.organization_id)
    );

    IF NOT v_deal_found OR v_deal.pipeline_id IS DISTINCT FROM v_target_pipeline_id THEN
      SELECT *
      INTO v_deal
      FROM public.deals d
      WHERE d.organization_id = v_contact.organization_id
        AND d.company_id = v_company_id
        AND d.pipeline_id = v_target_pipeline_id
        AND d.closed_at IS NULL
      FOR UPDATE;
      v_deal_found := FOUND;
    END IF;
  END IF;

  IF NOT v_deal_found THEN
    v_target_pipeline_id := COALESCE(
      v_target_pipeline_id, public.ensure_crm_default_pipeline(v_contact.organization_id)
    );

    -- 350's one-play attribution, kept only when that play sends its deals to this pipeline.
    IF v_source_campaign_id IS NOT NULL THEN
      SELECT COALESCE(cp.deal_pipeline_id, public.ensure_crm_default_pipeline(v_contact.organization_id))
      INTO v_source_pipeline_id
      FROM public.campaigns cp
      WHERE cp.id = v_source_campaign_id;
      IF v_source_pipeline_id IS DISTINCT FROM v_target_pipeline_id THEN
        v_source_campaign_id := NULL;
        v_campaign_owner_id := NULL;
      END IF;
    END IF;

    PERFORM set_config('app.crm_actor', 'system', TRUE);
    PERFORM set_config('app.crm_actor_user_id', '', TRUE);
    PERFORM set_config('app.crm_contact_id', v_contact.id::TEXT, TRUE);

    INSERT INTO public.deals (
      organization_id,
      company_id,
      primary_contact_id,
      stage_contact_id,
      source_campaign_id,
      owner_user_id,
      name,
      stage,
      amount,
      currency,
      creation_source,
      last_activity_at,
      pipeline_id
    ) VALUES (
      v_contact.organization_id,
      v_company_id,
      v_contact.id,
      v_contact.id,
      v_source_campaign_id,
      COALESCE(v_contact.assigned_to_user_id, v_company_owner_id, v_campaign_owner_id),
      v_company_name,
      v_deal_stage,
      v_default_amount,
      COALESCE(v_default_currency, 'USD'),
      'automatic',
      COALESCE(GREATEST(v_contact.stage_updated_at, v_contact.last_incoming_email_at), NOW()),
      v_target_pipeline_id
    )
    ON CONFLICT (organization_id, company_id, pipeline_id) WHERE closed_at IS NULL
    DO NOTHING
    RETURNING * INTO v_deal;

    IF v_deal.id IS NULL THEN
      SELECT *
      INTO v_deal
      FROM public.deals d
      WHERE d.organization_id = v_contact.organization_id
        AND d.company_id = v_company_id
        AND d.pipeline_id = v_target_pipeline_id
        AND d.closed_at IS NULL
      FOR UPDATE;
    END IF;
  END IF;

  IF v_deal.id IS NULL THEN
    RAISE EXCEPTION 'Unable to create or lock an open deal for company %', v_company_id;
  END IF;

  -- 474 (D33): a linked deal keeps its stage and owner; the owner is told once per change.
  IF public.crm_deal_is_synced(v_deal.organization_id, v_deal.id) THEN
    IF public.crm_deal_stage_level(v_deal_stage) > public.crm_deal_stage_level(v_deal.stage) THEN
      PERFORM public.crm_sync_guard_record(v_deal, 'stage', v_contact.id,
        public.crm_sync_guard_title('stage', COALESCE(
          (SELECT s.name FROM public.pipeline_stages s
           WHERE s.id = public.crm_pipeline_stage_for_meaning(v_deal.pipeline_id, public.crm_stage_meaning(v_deal_stage))),
          INITCAP(REPLACE(LOWER(v_deal_stage), '_', ' ')))));
    END IF;
    v_new_owner := COALESCE(v_contact.assigned_to_user_id, v_company_owner_id, v_campaign_owner_id);
    IF v_deal.owner_user_id IS NULL AND v_new_owner IS NOT NULL THEN
      PERFORM public.crm_sync_guard_record(v_deal, 'owner', v_contact.id, public.crm_sync_guard_title('owner',
        (SELECT NULLIF(BTRIM(u.email), '') FROM public."user" u WHERE u.id = v_new_owner)));
    END IF;
  ELSIF public.crm_deal_stage_level(v_deal_stage) > public.crm_deal_stage_level(v_deal.stage) THEN
    PERFORM set_config('app.crm_actor', 'system', TRUE);
    PERFORM set_config('app.crm_actor_user_id', '', TRUE);
    PERFORM set_config('app.crm_contact_id', v_contact.id::TEXT, TRUE);

    UPDATE public.deals
    SET stage = v_deal_stage,
        stage_contact_id = v_contact.id,
        owner_user_id = COALESCE(
          owner_user_id,
          v_contact.assigned_to_user_id,
          v_company_owner_id,
          v_campaign_owner_id
        ),
        source_campaign_id = COALESCE(source_campaign_id, v_source_campaign_id)
    WHERE id = v_deal.id
    RETURNING * INTO v_deal;
  ELSIF v_deal.owner_user_id IS NULL AND COALESCE(
    v_contact.assigned_to_user_id,
    v_company_owner_id,
    v_campaign_owner_id
  ) IS NOT NULL THEN
    PERFORM set_config('app.crm_actor', 'system', TRUE);
    PERFORM set_config('app.crm_actor_user_id', '', TRUE);
    PERFORM set_config('app.crm_contact_id', v_contact.id::TEXT, TRUE);

    UPDATE public.deals
    SET owner_user_id = COALESCE(
          v_contact.assigned_to_user_id,
          v_company_owner_id,
          v_campaign_owner_id
        ),
        source_campaign_id = COALESCE(source_campaign_id, v_source_campaign_id)
    WHERE id = v_deal.id
    RETURNING * INTO v_deal;
  END IF;

  RETURN v_deal.id;
END;
$$;

REVOKE ALL ON FUNCTION public.project_contact_to_crm_deal(uuid) FROM PUBLIC, anon, authenticated;
GRANT EXECUTE ON FUNCTION public.project_contact_to_crm_deal(uuid) TO service_role;

DROP FUNCTION IF EXISTS public.crm_deals_for_user(text, text);
DROP FUNCTION IF EXISTS public.crm_member_left(text, text);
DROP FUNCTION IF EXISTS public.crm_take_person_back(text, uuid, uuid, text, boolean);
DROP FUNCTION IF EXISTS public.crm_give_person(text, uuid, uuid, text, text, uuid, boolean);
DROP FUNCTION IF EXISTS public.crm_remove_collaborator(text, uuid, text, text);
DROP FUNCTION IF EXISTS public.crm_add_collaborator(text, uuid, text, text);
DROP FUNCTION IF EXISTS public.crm_holder_activity(uuid, text, text, text, uuid, text, jsonb);
DROP FUNCTION IF EXISTS public.crm_cancel_for_holder_change(text, uuid, text, uuid[], uuid);
DROP FUNCTION IF EXISTS public.crm_holder_for_task(text, uuid);
DROP FUNCTION IF EXISTS public.crm_holder_of(text, uuid, uuid);
DROP FUNCTION IF EXISTS public.crm_person_open_deal(text, uuid, uuid);
DROP FUNCTION IF EXISTS public.crm_named_sender_of(text, uuid);
DROP FUNCTION IF EXISTS public.crm_member_display_name(text, text);

DELETE FROM public.deal_activities
 WHERE activity_type IN ('collaborator_added', 'collaborator_removed', 'person_given', 'person_taken_back');
DO $$
DECLARE
  v_types text[];
BEGIN
  SELECT array_agg(m.t[1] ORDER BY m.n) INTO v_types
    FROM pg_constraint c, regexp_matches(pg_get_constraintdef(c.oid), '''([a-z_0-9]+)''', 'g') WITH ORDINALITY AS m(t, n)
   WHERE c.conrelid = 'public.deal_activities'::regclass AND c.conname = 'deal_activities_type_check'
     AND NOT m.t[1] = ANY (ARRAY['collaborator_added', 'collaborator_removed', 'person_given', 'person_taken_back']);
  ALTER TABLE public.deal_activities DROP CONSTRAINT IF EXISTS deal_activities_type_check_back;
  EXECUTE format('ALTER TABLE public.deal_activities ADD CONSTRAINT deal_activities_type_check_back CHECK (activity_type IN (%s)) NOT VALID',
                 (SELECT string_agg(quote_literal(t), ', ' ORDER BY n) FROM unnest(v_types) WITH ORDINALITY AS u(t, n)));
  ALTER TABLE public.deal_activities VALIDATE CONSTRAINT deal_activities_type_check_back;
  ALTER TABLE public.deal_activities DROP CONSTRAINT deal_activities_type_check;
  ALTER TABLE public.deal_activities RENAME CONSTRAINT deal_activities_type_check_back TO deal_activities_type_check;
END;
$$;

DROP TABLE IF EXISTS public.person_holders;
DROP TABLE IF EXISTS public.deal_collaborators;
