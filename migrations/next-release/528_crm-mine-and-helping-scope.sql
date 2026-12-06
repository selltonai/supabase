-- ============================================================
-- Migration: 528_crm-mine-and-helping-scope
-- Date:      2026-12-05
-- Purpose:   CRM deal owner, cut 2, lane DB-2, from lane W (app PR #1101): the board and attention functions scoped a member
--            by owner only, so a collaborator or a pipeline's named sender did not see the deals they help on there.
--            Every existing signature is kept (a new parameter with a default would make two functions one call can match).
--              1. crm_pipeline_attention and crm_attention_counts (513), same signatures: when p_owner_user_id equals p_user_id
--                 (a member's own view), the deals that member owns OR crm_deals_for_user (526: helps on, named sender). An
--                 owner filter for another person (an admin's) stays that owner; no owner (admin, view-all) unchanged.
--              2. dismiss_crm_attention (513), same signature: p_only_own means own or helping.
--              3. crm_board_columns_mine(org, pipeline, user, campaign, search, status): the board's columns for a member's
--                 "mine and helping" scope. crm_board_columns (473) is unchanged and stays the admin's and owner filter's.
--              crm_deal_health (468) takes deal ids and has no owner scope: unchanged.
-- Projects:  selltonai-database/supabase (owner); selltonai (W-2: a member's board calls crm_board_columns_mine; the attention
--            calls pass p_owner_user_id = p_user_id for a member).
-- Contract:  CONTRACT_CRM_OWNER_CUT2_2026_12_05.md section 3 (the deal list scope "mine and helping"). One new function.
-- Depends:   473, 513, 526.
-- Rollback:  rollback/528_crm-mine-and-helping-scope.rollback.sql (513's bodies)
-- ============================================================

SET LOCAL lock_timeout = '10s';

CREATE OR REPLACE FUNCTION public.crm_board_columns_mine(
  p_organization_id TEXT,
  p_pipeline_id UUID,
  p_user_id TEXT,
  p_campaign_id UUID DEFAULT NULL,
  p_search TEXT DEFAULT NULL,
  p_status TEXT DEFAULT 'all'
)
RETURNS TABLE (column_key TEXT, deal_count INTEGER, currency TEXT, amount_sum NUMERIC)
LANGUAGE plpgsql
STABLE
SECURITY DEFINER
SET search_path = public, pg_temp
AS $$
DECLARE
  v_status TEXT := COALESCE(NULLIF(BTRIM(p_status), ''), 'all');
  v_search TEXT := NULLIF(BTRIM(COALESCE(p_search, '')), '');
  v_owner TEXT := NULLIF(BTRIM(COALESCE(p_user_id, '')), '');
BEGIN
  IF v_owner IS NULL THEN
    RAISE EXCEPTION 'A person is required' USING ERRCODE = '22023', DETAIL = 'input_invalid';
  END IF;
  IF v_status NOT IN ('all', 'open', 'closed') THEN
    RAISE EXCEPTION 'status must be all, open or closed' USING ERRCODE = '22023', DETAIL = 'status_invalid';
  END IF;

  IF NOT EXISTS (
    SELECT 1 FROM public.pipelines p WHERE p.id = p_pipeline_id AND p.organization_id = p_organization_id
  ) THEN
    RAISE EXCEPTION 'Pipeline not found' USING ERRCODE = 'P0002', DETAIL = 'pipeline_not_found';
  END IF;

  IF v_search IS NOT NULL THEN
    v_search := '%' || REPLACE(REPLACE(REPLACE(v_search, '\', '\\'), '%', '\%'), '_', '\_') || '%';
  END IF;

  RETURN QUERY
  SELECT CASE WHEN d.stage IN ('WON', 'LOST') THEN d.stage ELSE d.pipeline_stage_id::TEXT END,
         COUNT(*)::INTEGER,
         d.currency,
         COALESCE(SUM(d.amount), 0)::NUMERIC
  FROM public.deals d
  WHERE d.organization_id = p_organization_id
    AND d.pipeline_id = p_pipeline_id
    AND (d.owner_user_id = v_owner OR d.id IN (SELECT public.crm_deals_for_user(p_organization_id, v_owner)))   -- 528
    AND (p_campaign_id IS NULL OR d.source_campaign_id = p_campaign_id)
    AND (v_search IS NULL OR d.name ILIKE v_search ESCAPE '\')
    AND (v_status = 'all'
         OR (v_status = 'open' AND d.closed_at IS NULL)
         OR (v_status = 'closed' AND d.closed_at IS NOT NULL))
  GROUP BY 1, 3
  ORDER BY 1, 3;
END;
$$;

CREATE OR REPLACE FUNCTION public.crm_pipeline_attention(
  p_organization_id TEXT,
  p_pipeline_id UUID,
  p_user_id TEXT,
  p_owner_user_id TEXT DEFAULT NULL,
  p_reason TEXT DEFAULT NULL,
  p_after_activity TIMESTAMPTZ DEFAULT NULL,
  p_after_id UUID DEFAULT NULL,
  p_limit INTEGER DEFAULT 25
)
RETURNS TABLE (
  deal_id UUID,
  name TEXT,
  company_id UUID,
  company_name TEXT,
  owner_user_id TEXT,
  stage TEXT,
  pipeline_stage_id UUID,
  amount NUMERIC,
  currency TEXT,
  last_activity_at TIMESTAMPTZ,
  reasons TEXT[],
  facts JSONB
)
LANGUAGE plpgsql
STABLE
SECURITY DEFINER
SET search_path = public, pg_temp
SET jit = off
AS $$
#variable_conflict use_column
DECLARE
  v_ids UUID[];
BEGIN
  IF NULLIF(BTRIM(COALESCE(p_organization_id, '')), '') IS NULL OR p_pipeline_id IS NULL
     OR NULLIF(BTRIM(COALESCE(p_user_id, '')), '') IS NULL
     OR p_limit IS NULL OR p_limit < 1 OR p_limit > 100
     OR (p_after_activity IS NULL) <> (p_after_id IS NULL)
     OR (p_reason IS NOT NULL AND p_reason NOT IN ('health_at_risk', 'close_date_passed', 'no_reply', 'no_activity',
                                                   'no_main_person', 'goal_empty')) THEN
    RAISE EXCEPTION 'Workspace, pipeline, person and a limit of 1 to 100 are required'
      USING ERRCODE = '22023', DETAIL = 'input_invalid';
  END IF;
  IF NOT EXISTS (SELECT 1 FROM public.pipelines p WHERE p.id = p_pipeline_id AND p.organization_id = p_organization_id) THEN
    RAISE EXCEPTION 'Pipeline not found' USING ERRCODE = 'P0002', DETAIL = 'pipeline_not_found';
  END IF;

  -- The page first, then its facts.
  SELECT COALESCE(ARRAY_AGG(q.deal_id), '{}') INTO v_ids
  FROM (
    SELECT a.deal_id
    FROM public.crm_attention_deals a
    WHERE a.organization_id = p_organization_id
      AND a.pipeline_id = p_pipeline_id
      AND CARDINALITY(a.reasons) > 0
      AND (p_owner_user_id IS NULL OR a.owner_user_id = p_owner_user_id
           -- 528: a member's own view (owner = the viewer) also has the deals they help on or send for
           OR (p_owner_user_id = p_user_id AND a.deal_id IN (SELECT public.crm_deals_for_user(p_organization_id, p_user_id))))
      AND (p_reason IS NULL OR p_reason = ANY (a.reasons))
      AND (p_after_id IS NULL OR (a.last_activity_at, a.deal_id) > (p_after_activity, p_after_id))
      AND NOT EXISTS (
        SELECT 1 FROM public.crm_attention_dismissals x
        WHERE x.user_id = p_user_id AND x.deal_id = a.deal_id AND x.dismissed_until > NOW()
      )
    ORDER BY a.last_activity_at, a.deal_id
    LIMIT p_limit
  ) q;

  RETURN QUERY
  SELECT d.id, d.name::TEXT, d.company_id, c.name::TEXT, d.owner_user_id, d.stage::TEXT, d.pipeline_stage_id,
         d.amount::NUMERIC, d.currency::TEXT, d.last_activity_at, a.reasons,
         JSONB_BUILD_OBJECT(
           'days_since_activity', FLOOR(EXTRACT(EPOCH FROM (NOW() - d.last_activity_at)) / 86400),
           'no_activity_days', a.no_activity_days,
           'days_since_we_wrote', FLOOR(EXTRACT(EPOCH FROM (NOW() - d.last_outbound_at)) / 86400),
           'no_reply_days', a.no_reply_days,
           'expected_close_date', d.expected_close_date,
           'days_past_close', CASE WHEN d.expected_close_date < CURRENT_DATE THEN CURRENT_DATE - d.expected_close_date END,
           'health', h.facts
         )
  FROM public.deals d
  JOIN public.crm_attention_deals a ON a.deal_id = d.id
  LEFT JOIN public.companies c ON c.id = d.company_id AND c.organization_id = d.organization_id
  LEFT JOIN public.crm_deal_health(p_organization_id, v_ids) h ON h.deal_id = d.id
  WHERE d.id = ANY (v_ids) AND d.organization_id = p_organization_id
  ORDER BY d.last_activity_at, d.id;
END;
$$;

CREATE OR REPLACE FUNCTION public.crm_attention_counts(
  p_organization_id TEXT,
  p_user_id TEXT,
  p_owner_user_id TEXT DEFAULT NULL,
  p_pipeline_id UUID DEFAULT NULL
)
RETURNS TABLE (pipeline_id UUID, mode TEXT, deal_count INTEGER, more BOOLEAN)
LANGUAGE plpgsql
STABLE
SECURITY DEFINER
SET search_path = public, pg_temp
SET jit = off
AS $$
#variable_conflict use_column
BEGIN
  IF NULLIF(BTRIM(COALESCE(p_organization_id, '')), '') IS NULL OR NULLIF(BTRIM(COALESCE(p_user_id, '')), '') IS NULL THEN
    RAISE EXCEPTION 'Workspace and person are required' USING ERRCODE = '22023', DETAIL = 'input_invalid';
  END IF;

  RETURN QUERY
  SELECT p.id, p.mode, LEAST(n.found, 1000)::INTEGER, n.found > 1000
  FROM public.pipelines p
  CROSS JOIN LATERAL (
    SELECT COUNT(*) AS found
    FROM (
      SELECT 1
      FROM public.crm_attention_deals a
      WHERE a.organization_id = p_organization_id
        AND a.pipeline_id = p.id
        AND CARDINALITY(a.reasons) > 0
        AND (p_owner_user_id IS NULL OR a.owner_user_id = p_owner_user_id
             -- 528: a member's own view (owner = the viewer) also has the deals they help on or send for
             OR (p_owner_user_id = p_user_id AND a.deal_id IN (SELECT public.crm_deals_for_user(p_organization_id, p_user_id))))
        AND NOT EXISTS (
          SELECT 1 FROM public.crm_attention_dismissals x
          WHERE x.user_id = p_user_id AND x.deal_id = a.deal_id AND x.dismissed_until > NOW()
        )
      LIMIT 1001
    ) capped
  ) n
  WHERE p.organization_id = p_organization_id
    AND p.state <> 'archived'
    AND p.mode <> 'monitor'
    AND (p_pipeline_id IS NULL OR p.id = p_pipeline_id)
  ORDER BY p.is_default DESC, p.sort_order, p.name;
END;
$$;

CREATE OR REPLACE FUNCTION public.dismiss_crm_attention(
  p_organization_id TEXT,
  p_deal_id UUID,
  p_user_id TEXT,
  p_only_own BOOLEAN DEFAULT TRUE,
  p_undo BOOLEAN DEFAULT FALSE
)
RETURNS TIMESTAMPTZ
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = public, pg_temp
AS $$
DECLARE
  v_until TIMESTAMPTZ := NOW() + INTERVAL '7 days';
BEGIN
  IF NOT EXISTS (
    SELECT 1 FROM public.user_organizations uo
    WHERE uo.organization_id = p_organization_id AND uo.user_id = p_user_id
  ) THEN
    RAISE EXCEPTION 'Only a person of the workspace sets a deal aside' USING ERRCODE = '23514', DETAIL = 'person_required';
  END IF;
  IF NOT EXISTS (
    SELECT 1 FROM public.deals d
    WHERE d.id = p_deal_id AND d.organization_id = p_organization_id
      AND (NOT COALESCE(p_only_own, TRUE) OR d.owner_user_id = p_user_id
           OR d.id IN (SELECT public.crm_deals_for_user(p_organization_id, p_user_id)))   -- 528: own or helping
  ) THEN
    RAISE EXCEPTION 'Deal not found' USING ERRCODE = 'P0002', DETAIL = 'deal_not_found';
  END IF;

  DELETE FROM public.crm_attention_dismissals x
  WHERE x.user_id = p_user_id
    AND ((x.deal_id = p_deal_id AND p_undo) OR (x.organization_id = p_organization_id AND x.dismissed_until <= NOW()));
  IF p_undo THEN
    RETURN NULL;
  END IF;

  INSERT INTO public.crm_attention_dismissals (organization_id, user_id, deal_id, dismissed_until)
  VALUES (p_organization_id, p_user_id, p_deal_id, v_until)
  ON CONFLICT (user_id, deal_id) DO UPDATE SET dismissed_until = EXCLUDED.dismissed_until;
  RETURN v_until;
END;
$$;

REVOKE ALL ON FUNCTION public.crm_board_columns_mine(TEXT, UUID, TEXT, UUID, TEXT, TEXT) FROM PUBLIC, anon, authenticated;
GRANT EXECUTE ON FUNCTION public.crm_board_columns_mine(TEXT, UUID, TEXT, UUID, TEXT, TEXT) TO service_role;
REVOKE ALL ON FUNCTION public.crm_pipeline_attention(TEXT, UUID, TEXT, TEXT, TEXT, TIMESTAMPTZ, UUID, INTEGER) FROM PUBLIC, anon, authenticated;
GRANT EXECUTE ON FUNCTION public.crm_pipeline_attention(TEXT, UUID, TEXT, TEXT, TEXT, TIMESTAMPTZ, UUID, INTEGER) TO service_role;
REVOKE ALL ON FUNCTION public.crm_attention_counts(TEXT, TEXT, TEXT, UUID) FROM PUBLIC, anon, authenticated;
GRANT EXECUTE ON FUNCTION public.crm_attention_counts(TEXT, TEXT, TEXT, UUID) TO service_role;
REVOKE ALL ON FUNCTION public.dismiss_crm_attention(TEXT, UUID, TEXT, BOOLEAN, BOOLEAN) FROM PUBLIC, anon, authenticated;
GRANT EXECUTE ON FUNCTION public.dismiss_crm_attention(TEXT, UUID, TEXT, BOOLEAN, BOOLEAN) TO service_role;
COMMENT ON FUNCTION public.crm_board_columns_mine(TEXT, UUID, TEXT, UUID, TEXT, TEXT) IS
  '528: crm_board_columns (473) for a member''s scope: the deals the member owns, helps on or sends for as the named sender.';
