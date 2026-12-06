-- ============================================================
-- Migration: 475_crm-next-nurture-writes
-- Date:      2026-12-02
-- Purpose:   CRM build, the writes of deals.next_nurture_at for lane M's M-7 (A to Z plan 9.3, C67; contract 6.2).
--            A plain PostgREST write of next_nurture_at moves deals.updated_at, so I-12's undo (485, "untouched since
--            the import" = updated_at <= finished_at) would keep every imported deal, and seeding the open deals of a
--            workspace would touch all of them. Both functions keep updated_at with 461's app.crm_keep_updated_at,
--            as 466's claim does.
--              1. set_crm_deal_next_nurture(p_organization_id, p_items jsonb) returns integer: items
--                 [{deal_id, next_nurture_at (timestamptz or null)}], 1 to 500, each deal once; only open deals of
--                 the workspace are written (another workspace's id or a closed deal changes nothing); returns the
--                 rows written. Bad input: 22023 DETAIL items_invalid, HINT {index, field} (or {field: items}).
--              2. seed_crm_next_nurture(p_organization_id, p_now, p_limit default 500) returns integer: up to p_limit
--                 open deals of the workspace with nurture_enabled and next_nurture_at NULL get p_now (oldest deal
--                 first, FOR UPDATE SKIP LOCKED); returns the count; call again until it returns 0. Bad input: 22023
--                 DETAIL input_invalid.
-- Projects:  selltonai-database/supabase (owner); selltonai-modal M-7 calls both with the service role.
-- Contract:  Additive. Two functions; no column, no index (460's idx_deals_next_nurture_due and the workspace filter
--            serve them), no data change.
-- Depends:   460 (next_nurture_at), 461 (prepare_crm_deal_update keeps updated_at while app.crm_keep_updated_at is
--            on and the stage is unchanged), 466 (same switch pattern).
-- Rollback:  rollback/475_crm-next-nurture-writes.rollback.sql
-- ============================================================

SET LOCAL lock_timeout = '10s';

CREATE OR REPLACE FUNCTION public.set_crm_deal_next_nurture(p_organization_id TEXT, p_items JSONB)
RETURNS INTEGER
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = public, pg_temp
AS $$
DECLARE
  v_keep TEXT := current_setting('app.crm_keep_updated_at', TRUE);
  v_item JSONB;
  v_index INTEGER := 0;
  v_ids UUID[] := ARRAY[]::UUID[];
  v_ats TIMESTAMPTZ[] := ARRAY[]::TIMESTAMPTZ[];
  v_at TIMESTAMPTZ;
  v_count INTEGER;
BEGIN
  IF NULLIF(BTRIM(COALESCE(p_organization_id, '')), '') IS NULL THEN
    RAISE EXCEPTION 'A workspace is required' USING ERRCODE = '22023', DETAIL = 'items_invalid',
      HINT = JSONB_BUILD_OBJECT('field', 'organization_id')::TEXT;
  END IF;
  IF p_items IS NULL OR JSONB_TYPEOF(p_items) <> 'array'
     OR JSONB_ARRAY_LENGTH(p_items) < 1 OR JSONB_ARRAY_LENGTH(p_items) > 500 THEN
    RAISE EXCEPTION 'Items must be a JSON array of 1 to 500' USING ERRCODE = '22023', DETAIL = 'items_invalid',
      HINT = JSONB_BUILD_OBJECT('field', 'items')::TEXT;
  END IF;

  FOR v_item IN SELECT value FROM JSONB_ARRAY_ELEMENTS(p_items) LOOP
    IF JSONB_TYPEOF(v_item) <> 'object' OR v_item - ARRAY['deal_id', 'next_nurture_at'] <> '{}'::JSONB
       OR NOT (v_item ? 'next_nurture_at') THEN
      RAISE EXCEPTION 'An item is {deal_id, next_nurture_at}' USING ERRCODE = '22023', DETAIL = 'items_invalid',
        HINT = JSONB_BUILD_OBJECT('index', v_index, 'field', 'item')::TEXT;
    END IF;
    IF JSONB_TYPEOF(v_item->'deal_id') IS DISTINCT FROM 'string'
       OR (v_item->>'deal_id') !~* '^[0-9a-f]{8}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{12}$'
       OR (v_item->>'deal_id')::UUID = ANY (v_ids) THEN
      RAISE EXCEPTION 'deal_id must be a deal id, once' USING ERRCODE = '22023', DETAIL = 'items_invalid',
        HINT = JSONB_BUILD_OBJECT('index', v_index, 'field', 'deal_id')::TEXT;
    END IF;

    IF v_item->'next_nurture_at' = 'null'::JSONB THEN
      v_at := NULL;
    ELSIF JSONB_TYPEOF(v_item->'next_nurture_at') = 'string' THEN
      BEGIN
        v_at := (v_item->>'next_nurture_at')::TIMESTAMPTZ;
      EXCEPTION WHEN OTHERS THEN
        RAISE EXCEPTION 'next_nurture_at must be a time or null' USING ERRCODE = '22023', DETAIL = 'items_invalid',
          HINT = JSONB_BUILD_OBJECT('index', v_index, 'field', 'next_nurture_at')::TEXT;
      END;
      IF v_at IN ('infinity'::TIMESTAMPTZ, '-infinity'::TIMESTAMPTZ) THEN
        RAISE EXCEPTION 'next_nurture_at must be a time or null' USING ERRCODE = '22023', DETAIL = 'items_invalid',
          HINT = JSONB_BUILD_OBJECT('index', v_index, 'field', 'next_nurture_at')::TEXT;
      END IF;
    ELSE
      RAISE EXCEPTION 'next_nurture_at must be a time or null' USING ERRCODE = '22023', DETAIL = 'items_invalid',
        HINT = JSONB_BUILD_OBJECT('index', v_index, 'field', 'next_nurture_at')::TEXT;
    END IF;

    v_ids := v_ids || (v_item->>'deal_id')::UUID;
    v_ats := v_ats || v_at;
    v_index := v_index + 1;
  END LOOP;

  -- Bookkeeping, not a change a person made: updated_at stays (461's switch).
  PERFORM set_config('app.crm_keep_updated_at', 'on', TRUE);

  UPDATE public.deals d
  SET next_nurture_at = w.at
  FROM UNNEST(v_ids, v_ats) AS w(id, at)
  WHERE d.id = w.id
    AND d.organization_id = p_organization_id
    AND d.closed_at IS NULL
    AND d.next_nurture_at IS DISTINCT FROM w.at;
  GET DIAGNOSTICS v_count = ROW_COUNT;

  PERFORM set_config('app.crm_keep_updated_at', COALESCE(v_keep, ''), TRUE);
  RETURN v_count;
END;
$$;

CREATE OR REPLACE FUNCTION public.seed_crm_next_nurture(
  p_organization_id TEXT,
  p_now TIMESTAMPTZ,
  p_limit INTEGER DEFAULT 500
)
RETURNS INTEGER
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = public, pg_temp
AS $$
DECLARE
  v_keep TEXT := current_setting('app.crm_keep_updated_at', TRUE);
  v_count INTEGER;
BEGIN
  IF NULLIF(BTRIM(COALESCE(p_organization_id, '')), '') IS NULL OR p_now IS NULL
     OR p_now IN ('infinity'::TIMESTAMPTZ, '-infinity'::TIMESTAMPTZ)
     OR p_limit IS NULL OR p_limit < 1 OR p_limit > 500 THEN
    RAISE EXCEPTION 'Workspace, p_now and a limit of 1 to 500 are required'
      USING ERRCODE = '22023', DETAIL = 'input_invalid';
  END IF;

  PERFORM set_config('app.crm_keep_updated_at', 'on', TRUE);

  WITH todo AS (
    SELECT d.id
    FROM public.deals d
    WHERE d.organization_id = p_organization_id
      AND d.next_nurture_at IS NULL
      AND d.closed_at IS NULL
      AND d.nurture_enabled
    ORDER BY d.created_at, d.id
    LIMIT p_limit
    FOR UPDATE OF d SKIP LOCKED
  )
  UPDATE public.deals d
  SET next_nurture_at = p_now
  FROM todo
  WHERE d.id = todo.id;
  GET DIAGNOSTICS v_count = ROW_COUNT;

  PERFORM set_config('app.crm_keep_updated_at', COALESCE(v_keep, ''), TRUE);
  RETURN v_count;
END;
$$;

COMMENT ON FUNCTION public.set_crm_deal_next_nurture(TEXT, JSONB) IS
  '475 (M-7): writes next_nurture_at of up to 500 open deals of one workspace, keeping updated_at; returns the rows written.';
COMMENT ON FUNCTION public.seed_crm_next_nurture(TEXT, TIMESTAMPTZ, INTEGER) IS
  '475 (M-7): gives p_now to up to p_limit open, nurture_enabled deals of one workspace without next_nurture_at, keeping updated_at; returns the count.';

REVOKE ALL ON FUNCTION public.set_crm_deal_next_nurture(TEXT, JSONB) FROM PUBLIC, anon, authenticated;
REVOKE ALL ON FUNCTION public.seed_crm_next_nurture(TEXT, TIMESTAMPTZ, INTEGER) FROM PUBLIC, anon, authenticated;
GRANT EXECUTE ON FUNCTION public.set_crm_deal_next_nurture(TEXT, JSONB) TO service_role;
GRANT EXECUTE ON FUNCTION public.seed_crm_next_nurture(TEXT, TIMESTAMPTZ, INTEGER) TO service_role;
