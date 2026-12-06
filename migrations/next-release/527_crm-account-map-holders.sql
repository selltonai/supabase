-- ============================================================
-- Migration: 527_crm-account-map-holders
-- Date:      2026-12-05
-- Purpose:   CRM deal owner, cut 2, lane DB-2, item 5: crm_account_map (525) returns the real holder. holder_user_id is
--            crm_holder_of (526: the lasting holder when a member, else the pipeline's named sender, else the owner of the
--            person's open deal with the newest activity; NULL on no open deal). New key task_only_holders: the person's open
--            tasks given for that task only, [{"task_id","user_id"}]. A person's deal (deal_id, role, main) is now the open
--            deal crm_holder_of counts: the newest activity (was: the deal they are main person of, else the oldest), so the
--            row's deal and holder agree. 525's body otherwise unchanged; marked "527".
-- Projects:  selltonai-database/supabase (owner); selltonai (W-2 shows the holder).
-- Contract:  CONTRACT_CRM_OWNER_CUT2_2026_12_05.md; cut 1 contract section 2's holder_user_id. Same signature.
-- Depends:   525, 526.
-- Rollback:  rollback/527_crm-account-map-holders.rollback.sql (525's body)
-- ============================================================

SET LOCAL lock_timeout = '10s';

CREATE OR REPLACE FUNCTION public.crm_account_map(p_organization_id text, p_company_id uuid)
RETURNS jsonb
LANGUAGE plpgsql
STABLE
SECURITY DEFINER
SET search_path = public, pg_temp
AS $$
DECLARE
  v_people uuid[];
  v_out jsonb;
BEGIN
  IF NOT EXISTS (SELECT 1 FROM public.companies c WHERE c.id = p_company_id AND c.organization_id = p_organization_id) THEN
    RAISE EXCEPTION 'crm_account_map: no such company in this workspace' USING ERRCODE = 'P0002', DETAIL = 'company_not_found';
  END IF;
  SELECT COALESCE(array_agg(DISTINCT cc.contact_id), '{}') INTO v_people
    FROM public.company_contacts cc
    JOIN public.contacts ct ON ct.id = cc.contact_id AND ct.organization_id = p_organization_id
   WHERE cc.company_id = p_company_id AND cc.organization_id = p_organization_id;

  WITH open_deals AS (
    SELECT d.id, d.name, d.owner_user_id, d.pipeline_id, d.primary_contact_id, d.created_at, d.last_activity_at,
           CASE WHEN COALESCE(d.nurture_enabled, false)
                THEN public.crm_nurture_contact_of(p_organization_id, p_company_id, d.primary_contact_id) END AS followed_contact_id
      FROM public.deals d
     WHERE d.organization_id = p_organization_id AND d.company_id = p_company_id AND d.closed_at IS NULL
  ), people AS (
    SELECT ct.id, ct.name, ct.headline, ct.linkedin_url, ct.last_reply_at, ct.last_reply_sentiment
      FROM public.contacts ct WHERE ct.id = ANY (v_people)
  ), place AS (
    SELECT DISTINCT ON (p.id) p.id AS contact_id, od.id AS deal_id, od.owner_user_id, dp.role,
           (od.primary_contact_id = p.id) AS is_main   -- 525
      FROM people p
      JOIN open_deals od ON od.primary_contact_id = p.id
        OR EXISTS (SELECT 1 FROM public.deal_people x WHERE x.deal_id = od.id AND x.contact_id = p.id)
      LEFT JOIN public.deal_people dp ON dp.deal_id = od.id AND dp.contact_id = p.id
     -- 527: the deal crm_holder_of counts (crm_person_open_deal): the newest activity, so place and holder agree
     ORDER BY p.id, od.last_activity_at DESC, od.created_at DESC, od.id
  ), t AS (
    SELECT * FROM public.crm_member_touches(p_organization_id, v_people)
  ), last_touch AS (
    SELECT DISTINCT ON (t.contact_id) t.contact_id, t.user_id, t.channel, t.at, t.direction
      FROM t ORDER BY t.contact_id, t.at DESC, t.counted DESC
  ), counts AS (
    SELECT t.contact_id,
           count(*) FILTER (WHERE t.counted AND t.direction = 'outbound') AS sent,
           count(*) FILTER (WHERE t.counted AND t.direction = 'inbound') AS received
      FROM t GROUP BY t.contact_id
  ), reply AS (
    SELECT DISTINCT ON (x.contact_id) x.contact_id, x.at, x.channel
      FROM (SELECT t.contact_id, t.at, t.channel FROM t WHERE t.direction = 'inbound'
            UNION ALL
            SELECT p.id, p.last_reply_at, NULL FROM people p WHERE p.last_reply_at IS NOT NULL) x
     ORDER BY x.contact_id, x.at DESC, x.channel NULLS LAST
  ), next_step AS (
    SELECT DISTINCT ON (tk.contact_id) tk.contact_id, tk.id, tk.task_type::text AS task_type, tk.due_date, tk.assigned_to_user_id
      FROM public.tasks tk
     WHERE tk.organization_id = p_organization_id AND tk.contact_id = ANY (v_people)
       AND tk.status::text IN ('pending', 'in_progress', 'scheduled', 'in_review')
     ORDER BY tk.contact_id, tk.due_date ASC NULLS LAST, tk.created_at, tk.id
  )
  SELECT jsonb_build_object(
    'deals', COALESCE((
      SELECT jsonb_agg(jsonb_build_object(
               'id', od.id, 'name', od.name, 'owner_user_id', od.owner_user_id, 'pipeline_id', od.pipeline_id,
               'primary_contact_id', od.primary_contact_id, 'followed_contact_id', od.followed_contact_id)
             ORDER BY od.created_at, od.id)
        FROM open_deals od), '[]'::jsonb),
    'people', COALESCE((
      SELECT jsonb_agg(jsonb_build_object(
               'contact_id', p.id, 'name', p.name, 'headline', p.headline, 'linkedin_url', p.linkedin_url,
               'role', pl.role,   -- 525: the deal_people role, NULL when the person has no deal_people row
               'main', COALESCE(pl.is_main, false),   -- 525: the main person of their open deal
               'on_deal', pl.deal_id IS NOT NULL, 'deal_id', pl.deal_id,
               -- 527 (cut 2): the real holder (crm_holder_of: lasting holder, named sender, owner), and the open tasks given
               -- to someone for that task only
               'holder_user_id', public.crm_holder_of(p_organization_id, p_company_id, p.id),
               'task_only_holders', COALESCE((
                  SELECT jsonb_agg(jsonb_build_object('task_id', h.task_only_id, 'user_id', h.user_id) ORDER BY h.created_at, h.task_only_id)
                    FROM public.person_holders h JOIN public.tasks tk ON tk.id = h.task_only_id
                   WHERE h.organization_id = p_organization_id AND h.company_id = p_company_id AND h.contact_id = p.id
                     AND h.task_only_id IS NOT NULL AND tk.status::text IN ('pending', 'in_progress', 'in_review', 'scheduled')),
                  '[]'::jsonb),
               'last_touch', CASE WHEN lt.contact_id IS NULL THEN NULL ELSE jsonb_build_object(
                  'user_id', lt.user_id, 'channel', lt.channel, 'at', lt.at, 'direction', lt.direction) END,
               'last_reply', CASE WHEN r.contact_id IS NULL THEN NULL ELSE jsonb_build_object(
                  'at', r.at, 'channel', r.channel,
                  'class', CASE WHEN p.last_reply_at IS NOT NULL AND r.at - p.last_reply_at <= interval '1 hour'
                                THEN p.last_reply_sentiment END) END,
               'sent', COALESCE(c.sent, 0), 'received', COALESCE(c.received, 0),
               'next_step', CASE WHEN n.contact_id IS NULL THEN NULL ELSE jsonb_build_object(
                  'task_id', n.id, 'task_type', n.task_type, 'due_date', n.due_date,
                  'assigned_to_user_id', n.assigned_to_user_id) END,
               'followed', EXISTS (SELECT 1 FROM open_deals od WHERE od.followed_contact_id = p.id))
             ORDER BY (pl.deal_id IS NOT NULL) DESC, p.name NULLS LAST, p.id)
        FROM people p
        LEFT JOIN place pl ON pl.contact_id = p.id
        LEFT JOIN last_touch lt ON lt.contact_id = p.id
        LEFT JOIN counts c ON c.contact_id = p.id
        LEFT JOIN reply r ON r.contact_id = p.id
        LEFT JOIN next_step n ON n.contact_id = p.id), '[]'::jsonb))
  INTO v_out;
  RETURN v_out;
END;
$$;

REVOKE ALL ON FUNCTION public.crm_account_map(text, uuid) FROM PUBLIC, anon, authenticated;
GRANT EXECUTE ON FUNCTION public.crm_account_map(text, uuid) TO service_role;
