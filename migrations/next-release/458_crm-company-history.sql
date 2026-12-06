-- ============================================================
-- Migration: 458_crm-company-history
-- Date:      2026-12-01
-- Purpose:   CRM build DB-3 (PLAN_SELLTON_CRM_CORE_2026_11_30 C6, C7, C39; contract docs/CONTRACT_CRM.md 3.5).
--            Function crm_company_history(org, company, exclude_deal, limit 3, years 3): the company's earlier closed
--            deals, newest first, each with outcome, month, close reason (code, label, text cut to 300), competitor,
--            closed_by, the free-text stage reason of 367 when there is one, the main person, the owner, and the
--            owner's last 3 notes on that deal's people (pinned first, 300 characters each, written before the close
--            plus one day; any member's when the deal has no owner). One read for the deal writer, the deal and
--            customer signal writers (M-2) and the drawer's "Earlier deals" (W-2); no Strategist change (Borce 2026-12-01).
-- Projects:  selltonai-database/supabase (owner); selltonai-modal (M-2) and selltonai (W-2) call it. Cold play
--            writers never call it (C6, C10).
-- Contract:  Additive: one read-only function. No table, column, trigger or data change.
-- Depends:   349, 367 (deal notes in contact_notes), 452 (idx_deals_company_closed_at), 456 (close columns).
-- Rollback:  rollback/458_crm-company-history.rollback.sql
-- ============================================================

SET LOCAL lock_timeout = '10s';

CREATE OR REPLACE FUNCTION public.crm_company_history(
  p_organization_id TEXT,
  p_company_id UUID,
  p_exclude_deal_id UUID DEFAULT NULL,
  p_limit INTEGER DEFAULT 3,
  p_years INTEGER DEFAULT 3
)
RETURNS JSONB
LANGUAGE sql
STABLE
SECURITY DEFINER
SET search_path = public, pg_temp
AS $$
  WITH params AS (
    SELECT LEAST(GREATEST(COALESCE(p_limit, 3), 1), 10) AS lim,
           LEAST(GREATEST(COALESCE(p_years, 3), 1), 10) AS yrs
  ),
  closed AS (
    SELECT d.*
    FROM public.deals d, params
    WHERE d.organization_id = p_organization_id
      AND d.company_id = p_company_id
      AND d.closed_at IS NOT NULL
      AND d.stage IN ('WON', 'LOST')
      AND d.closed_at >= NOW() - MAKE_INTERVAL(years => params.yrs)
      AND (p_exclude_deal_id IS NULL OR d.id <> p_exclude_deal_id)
    ORDER BY d.closed_at DESC, d.id DESC
    LIMIT (SELECT lim FROM params)
  ),
  items AS (
    SELECT
      d.closed_at,
      d.id,
      JSONB_BUILD_OBJECT(
        'deal_id', d.id,
        'name', d.name,
        'offer', d.name,
        'outcome', LOWER(d.stage),
        'closed_at', d.closed_at,
        'closed_month', TO_CHAR(d.closed_at AT TIME ZONE 'UTC', 'YYYY-MM'),
        'close_reason_code', d.close_reason_code,
        'close_reason_label', COALESCE(reason_by_id.label, reason_by_code.label),
        'close_reason_text', LEFT(d.close_reason_text, 300),
        'competitor', d.close_competitor,
        'closed_by', d.closed_by,
        'stage_reason', LEFT(stage_reason.reason, 300),
        'main_contact_id', d.primary_contact_id,
        'main_contact_name', COALESCE(
          NULLIF(BTRIM(main_contact.name), ''),
          NULLIF(BTRIM(CONCAT_WS(' ', main_contact.firstname, main_contact.lastname)), '')
        ),
        'owner_user_id', d.owner_user_id,
        'notes', COALESCE(deal_notes.notes, '[]'::JSONB)
      ) AS item
    FROM closed d
    LEFT JOIN public.close_reasons reason_by_id
      ON reason_by_id.id = d.close_reason_id
    LEFT JOIN public.close_reasons reason_by_code
      ON reason_by_code.organization_id = d.organization_id
     AND reason_by_code.outcome = LOWER(d.stage)
     AND reason_by_code.code = d.close_reason_code
    LEFT JOIN public.contacts main_contact
      ON main_contact.id = d.primary_contact_id
    LEFT JOIN LATERAL (
      SELECT a.metadata->>'reason' AS reason
      FROM public.deal_activities a
      WHERE a.deal_id = d.id
        AND a.activity_type = 'stage_change'
        AND a.metadata->>'to' = d.stage
        AND NULLIF(BTRIM(a.metadata->>'reason'), '') IS NOT NULL
      ORDER BY a.created_at DESC, a.id DESC
      LIMIT 1
    ) stage_reason ON TRUE
    LEFT JOIN LATERAL (
      SELECT JSONB_AGG(
               JSONB_BUILD_OBJECT(
                 'created_at', n.created_at,
                 'content', LEFT(n.content, 300),
                 'contact_id', n.contact_id,
                 'is_pinned', n.is_pinned,
                 'user_id', n.user_id
               )
               ORDER BY n.is_pinned DESC, n.created_at DESC, n.id DESC
             ) AS notes
      FROM (
        SELECT note.*
        FROM public.contact_notes note
        WHERE note.organization_id = d.organization_id
          AND note.contact_id IN (
            SELECT person.id
            FROM UNNEST(ARRAY[d.primary_contact_id, d.stage_contact_id, d.close_contact_id]) AS person(id)
            WHERE person.id IS NOT NULL
            UNION
            SELECT a.contact_id FROM public.deal_activities a WHERE a.deal_id = d.id AND a.contact_id IS NOT NULL
            UNION
            SELECT t.contact_id FROM public.tasks t WHERE t.deal_id = d.id AND t.contact_id IS NOT NULL
          )
          AND note.created_at <= d.closed_at + INTERVAL '1 day'
          AND (d.owner_user_id IS NULL OR note.user_id = d.owner_user_id)
          AND NULLIF(BTRIM(note.content), '') IS NOT NULL
        ORDER BY note.is_pinned DESC, note.created_at DESC, note.id DESC
        LIMIT 3
      ) n
    ) deal_notes ON TRUE
  )
  SELECT COALESCE(JSONB_AGG(items.item ORDER BY items.closed_at DESC, items.id DESC), '[]'::JSONB)
  FROM items;
$$;

COMMENT ON FUNCTION public.crm_company_history(TEXT, UUID, UUID, INTEGER, INTEGER) IS
  '458 (CRM DB-3): up to p_limit (1 to 10, default 3) closed deals of the company within p_years (1 to 10, default 3), newest first, with reason, competitor, main person and the owner''s last 3 notes on the deal''s people (300 characters each). A JSON array; [] when none.';

REVOKE ALL ON FUNCTION public.crm_company_history(TEXT, UUID, UUID, INTEGER, INTEGER) FROM PUBLIC, anon, authenticated;
GRANT EXECUTE ON FUNCTION public.crm_company_history(TEXT, UUID, UUID, INTEGER, INTEGER) TO service_role;
