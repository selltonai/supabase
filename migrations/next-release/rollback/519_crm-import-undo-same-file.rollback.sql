-- Reverses 519: 518's two functions. What an undo counted (counts.undo.also_imported) stays.
SET LOCAL lock_timeout = '10s';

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

DROP FUNCTION IF EXISTS public.crm_undo_also_imported(public.crm_imports, text, uuid[]);
