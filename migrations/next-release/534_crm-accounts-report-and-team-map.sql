-- ============================================================
-- Migration: 534_crm-accounts-report-and-team-map
-- Date:      2026-12-06
-- Purpose:   CRM deal owner, cut 3, lane DB-3, item 3 (CONTRACT_CRM_OWNER_CUT3_2026_12_06.md section 2; plan I4, I5).
--              1. crm_accounts_report: one line per company with an open deal: its deals, owners, collaborators, people,
--                 engagement, roles covered, last touch, last reply and open marks. A member sees the deals of
--                 crm_deals_for_user (own, helping, named sender); p_all (the app passes it for admins and view-all) sees all.
--              2. crm_team_map: who of the team last touched whom, by which channel and when. Never any message text.
-- Projects:  selltonai-database/supabase (owner); selltonai (W-3: Reports, accounts and team map).
-- Contract:  Two new read functions, service role only. Read only.
-- Depends:   524 (crm_member_touches), 526 (deal_collaborators, crm_deals_for_user), 533 (deal_marks, crm_deal_engagement).
-- Rollback:  rollback/534_crm-accounts-report-and-team-map.rollback.sql
-- ============================================================

SET LOCAL lock_timeout = '10s';

-- I4. The accounts report. p_user_id must be a member (re-checked here; the app checks rights first). Deals in scope: open
-- deals with a company, of crm_deals_for_user(p_user_id) unless p_all, narrowed by p_owner (owner user id), p_pipeline_id and
-- p_mark (an open mark of that kind on the deal). One line per company of those deals, by company name, paged by p_limit
-- (1 to 200, default 50) and p_offset (0 or more); the details are read for the page only.
--   deal_ids, owner_user_ids, collaborator_user_ids: of the deals in scope at that company;
--   people, engaged, roles_covered: crm_deal_engagement over those deals (each person once);
--   last_touch {user_id, channel, at}: the newest touch by a member with any person of the company (crm_member_touches,
--     not an inbound message);
--   last_reply {at, channel, class}: the newest inbound message of a person of the company; class is the person's
--     last_reply_sentiment when that reply is their last_reply_at (within an hour, as the account map 527);
--   marks: the open marks of those deals [{id, deal_id, mark, contact_id, created_at}].
CREATE OR REPLACE FUNCTION public.crm_accounts_report(
  p_organization_id text,
  p_user_id         text,
  p_all             boolean,
  p_owner           text,
  p_pipeline_id     uuid,
  p_mark            text,
  p_limit           integer,
  p_offset          integer
) RETURNS jsonb
LANGUAGE plpgsql
STABLE
SECURITY DEFINER
SET search_path = public, pg_temp
AS $$
DECLARE
  v_limit integer := COALESCE(p_limit, 50);
  v_offset integer := COALESCE(p_offset, 0);
  v_deals uuid[];
  v_people uuid[];
  v_out jsonb;
BEGIN
  IF v_limit < 1 OR v_limit > 200 THEN
    RAISE EXCEPTION 'crm_accounts_report: limit from 1 to 200' USING ERRCODE = '22023', DETAIL = 'limit_out_of_range';
  END IF;
  IF v_offset < 0 THEN
    RAISE EXCEPTION 'crm_accounts_report: offset 0 or more' USING ERRCODE = '22023', DETAIL = 'offset_out_of_range';
  END IF;
  IF public.crm_member_or_null(p_organization_id, p_user_id) IS NULL THEN
    RAISE EXCEPTION 'crm_accounts_report: not a member' USING ERRCODE = '22023', DETAIL = 'not_a_member';
  END IF;
  IF p_mark IS NOT NULL AND p_mark NOT IN ('single_threaded', 'no_decision_maker', 'champion_left', 'person_left',
                                            'new_decision_maker') THEN
    RAISE EXCEPTION 'crm_accounts_report: unknown mark' USING ERRCODE = '22023', DETAIL = 'unknown_mark';
  END IF;

  -- the page of companies first, then only their deals (no temporary table: the function stays read only)
  WITH scope AS (
    SELECT d.id, d.company_id
      FROM public.deals d
     WHERE d.organization_id = p_organization_id AND d.closed_at IS NULL AND d.company_id IS NOT NULL
       AND (COALESCE(p_all, false) OR d.id IN (SELECT public.crm_deals_for_user(p_organization_id, p_user_id)))
       AND (p_owner IS NULL OR d.owner_user_id = p_owner)
       AND (p_pipeline_id IS NULL OR d.pipeline_id = p_pipeline_id)
       AND (p_mark IS NULL OR EXISTS (SELECT 1 FROM public.deal_marks m
                                       WHERE m.deal_id = d.id AND m.mark = p_mark AND m.cleared_at IS NULL))
  ), page AS (
    SELECT c.id FROM public.companies c
     WHERE c.organization_id = p_organization_id AND c.id IN (SELECT scope.company_id FROM scope)
     ORDER BY c.name NULLS LAST, c.id
     LIMIT v_limit OFFSET v_offset
  )
  SELECT COALESCE(array_agg(s.id), '{}') INTO v_deals FROM scope s JOIN page ON page.id = s.company_id;

  SELECT COALESCE(array_agg(DISTINCT cc.contact_id), '{}') INTO v_people
    FROM public.company_contacts cc
   WHERE cc.organization_id = p_organization_id
     AND cc.company_id IN (SELECT d.company_id FROM public.deals d WHERE d.id = ANY (v_deals));

  WITH s AS (
    SELECT d.id AS deal_id, d.company_id, d.owner_user_id FROM public.deals d WHERE d.id = ANY (v_deals)
  ), eng AS (
    SELECT e.*, s.company_id FROM public.crm_deal_engagement(p_organization_id, v_deals) e
      JOIN s ON s.deal_id = e.deal_id
  ), cp AS (
    SELECT DISTINCT cc.company_id, cc.contact_id FROM public.company_contacts cc
     WHERE cc.organization_id = p_organization_id AND cc.contact_id = ANY (v_people)
       AND cc.company_id IN (SELECT s.company_id FROM s)
  ), t AS (
    SELECT cp.company_id, x.* FROM public.crm_member_touches(p_organization_id, v_people) x
      JOIN cp ON cp.contact_id = x.contact_id
  ), last_touch AS (
    SELECT DISTINCT ON (t.company_id) t.company_id, t.user_id, t.channel, t.at
      FROM t WHERE t.direction IS DISTINCT FROM 'inbound'
     ORDER BY t.company_id, t.at DESC, t.counted DESC
  ), reply AS (
    SELECT DISTINCT ON (r.company_id) r.company_id, r.at, r.channel,
           CASE WHEN ct.last_reply_at IS NOT NULL AND abs(extract(epoch FROM r.at - ct.last_reply_at)) <= 3600
                THEN ct.last_reply_sentiment END AS class
      FROM (SELECT t.company_id, t.contact_id, t.at, t.channel FROM t WHERE t.direction = 'inbound'
            UNION ALL
            SELECT cp.company_id, ct2.id, ct2.last_reply_at, NULL FROM cp JOIN public.contacts ct2 ON ct2.id = cp.contact_id
             WHERE ct2.last_reply_at IS NOT NULL) r
      JOIN public.contacts ct ON ct.id = r.contact_id
     ORDER BY r.company_id, r.at DESC, r.channel NULLS LAST
  )
  SELECT COALESCE(jsonb_agg(jsonb_build_object(
           'company_id', c.id,
           'company_name', c.name,
           'deal_ids', (SELECT jsonb_agg(s.deal_id ORDER BY s.deal_id) FROM s WHERE s.company_id = c.id),
           'owner_user_ids', COALESCE((SELECT jsonb_agg(DISTINCT s.owner_user_id) FROM s
                                        WHERE s.company_id = c.id AND s.owner_user_id IS NOT NULL), '[]'::jsonb),
           'collaborator_user_ids', COALESCE((SELECT jsonb_agg(DISTINCT dc.user_id) FROM public.deal_collaborators dc
                                               JOIN s ON s.deal_id = dc.deal_id
                                              WHERE s.company_id = c.id), '[]'::jsonb),
           'people', (SELECT count(DISTINCT e.contact_id) FROM eng e WHERE e.company_id = c.id),
           'engaged', (SELECT count(DISTINCT e.contact_id) FROM eng e WHERE e.company_id = c.id AND e.engaged),
           'roles_covered', COALESCE((SELECT jsonb_agg(r.role ORDER BY array_position(
                                         ARRAY['decision_maker', 'champion', 'influencer', 'user', 'other', 'blocker'], r.role))
                                        FROM (SELECT DISTINCT e.role FROM eng e WHERE e.company_id = c.id AND e.engaged) r),
                                     '[]'::jsonb),
           'last_touch', (SELECT jsonb_build_object('user_id', lt.user_id, 'channel', lt.channel, 'at', lt.at)
                            FROM last_touch lt WHERE lt.company_id = c.id),
           'last_reply', (SELECT jsonb_build_object('at', rp.at, 'channel', rp.channel, 'class', rp.class)
                            FROM reply rp WHERE rp.company_id = c.id),
           'marks', COALESCE((SELECT jsonb_agg(jsonb_build_object('id', m.id, 'deal_id', m.deal_id, 'mark', m.mark,
                                                                  'contact_id', m.contact_id, 'created_at', m.created_at)
                                               ORDER BY m.created_at, m.id)
                                FROM public.deal_marks m JOIN s ON s.deal_id = m.deal_id
                               WHERE s.company_id = c.id AND m.cleared_at IS NULL), '[]'::jsonb))
         ORDER BY c.name NULLS LAST, c.id), '[]'::jsonb)
    INTO v_out
    FROM public.companies c
   WHERE c.organization_id = p_organization_id AND c.id IN (SELECT s.company_id FROM s);
  RETURN v_out;
END;
$$;

-- I5. The team map: for each member and person, the member's last touch within p_days (1 to 365, default 90): user_id,
-- contact_id, contact_name, company_id, company_name (the person's company, the first by name), channel, last_touch_at,
-- direction ('outbound', 'inbound', or NULL for a conversation's last message). Newest first, paged by p_limit (1 to 1000,
-- default 200) and p_offset. Never any message text: only the sources' dates, directions and owners are read. Every member
-- may read it (the app checks membership); members only, people of this workspace only.
CREATE OR REPLACE FUNCTION public.crm_team_map(
  p_organization_id text, p_days integer DEFAULT 90, p_limit integer DEFAULT 200, p_offset integer DEFAULT 0
) RETURNS jsonb
LANGUAGE plpgsql
STABLE
SECURITY DEFINER
SET search_path = public, pg_temp
AS $$
DECLARE
  v_days integer := COALESCE(p_days, 90);
  v_limit integer := COALESCE(p_limit, 200);
  v_offset integer := COALESCE(p_offset, 0);
  v_since timestamptz;
  v_out jsonb;
BEGIN
  IF v_days < 1 OR v_days > 365 THEN
    RAISE EXCEPTION 'crm_team_map: days from 1 to 365' USING ERRCODE = '22023', DETAIL = 'days_out_of_range';
  END IF;
  IF v_limit < 1 OR v_limit > 1000 THEN
    RAISE EXCEPTION 'crm_team_map: limit from 1 to 1000' USING ERRCODE = '22023', DETAIL = 'limit_out_of_range';
  END IF;
  IF v_offset < 0 THEN
    RAISE EXCEPTION 'crm_team_map: offset 0 or more' USING ERRCODE = '22023', DETAIL = 'offset_out_of_range';
  END IF;
  v_since := now() - make_interval(days => v_days);

  -- each source read from its (workspace, date) index, as crm_person_touches (524)
  WITH touches AS (
    SELECT a.contact_id, COALESCE(a.actor_user_id, d.owner_user_id) AS user_id,
           CASE WHEN a.activity_type LIKE 'email%' THEN 'email' WHEN a.activity_type LIKE 'linkedin%' THEN 'linkedin'
                ELSE 'call' END AS channel,
           a.created_at AS at,
           CASE WHEN a.activity_type IN ('email_in', 'linkedin_in') THEN 'inbound' ELSE 'outbound' END AS direction
      FROM public.deal_activities a
      JOIN public.deals d ON d.id = a.deal_id AND d.organization_id = p_organization_id
     WHERE a.organization_id = p_organization_id AND a.created_at >= v_since AND a.contact_id IS NOT NULL
       AND a.activity_type IN ('email_out', 'email_in', 'linkedin_out', 'linkedin_in', 'call_connected')
    UNION ALL
    SELECT t.contact_id, t.owner_user_id, 'linkedin', m.occurred_at, m.direction
      FROM public.linkedin_messages m
      JOIN public.linkedin_threads t ON t.unipile_chat_id = m.unipile_chat_id AND t.organization_id = p_organization_id
     WHERE m.organization_id = p_organization_id AND m.occurred_at >= v_since AND t.contact_id IS NOT NULL
    UNION ALL
    SELECT t.contact_id, t.owner_user_id, 'linkedin', t.last_message_at, t.last_direction
      FROM public.linkedin_threads t
     WHERE t.organization_id = p_organization_id AND t.last_message_at >= v_since AND t.contact_id IS NOT NULL
    UNION ALL
    SELECT cv.contact_id, cv.user_id, COALESCE(cv.channel_type::text, 'email'), cv.last_message_at, NULL::text
      FROM public.conversations cv
     WHERE cv.organization_id = p_organization_id AND cv.last_message_at >= v_since
  ), latest AS (
    SELECT DISTINCT ON (x.user_id, x.contact_id) x.user_id, x.contact_id, x.channel, x.at, x.direction
      FROM touches x
     WHERE x.at <= now() + interval '1 minute'
       AND EXISTS (SELECT 1 FROM public.user_organizations uo
                    WHERE uo.organization_id = p_organization_id AND uo.user_id = x.user_id)
     ORDER BY x.user_id, x.contact_id, x.at DESC, x.direction NULLS LAST
  ), page AS (
    SELECT l.* FROM latest l
      JOIN public.contacts ct ON ct.id = l.contact_id AND ct.organization_id = p_organization_id
     ORDER BY l.at DESC, l.user_id, l.contact_id
     LIMIT v_limit OFFSET v_offset
  )
  SELECT COALESCE(jsonb_agg(jsonb_build_object(
           'user_id', p.user_id, 'contact_id', p.contact_id, 'contact_name', ct.name,
           'company_id', co.id, 'company_name', co.name,
           'channel', p.channel, 'last_touch_at', p.at, 'direction', p.direction)
         ORDER BY p.at DESC, p.user_id, p.contact_id), '[]'::jsonb)
    INTO v_out
    FROM page p
    JOIN public.contacts ct ON ct.id = p.contact_id
    LEFT JOIN LATERAL (
      SELECT c.id, c.name FROM public.company_contacts cc
        JOIN public.companies c ON c.id = cc.company_id AND c.organization_id = p_organization_id
       WHERE cc.organization_id = p_organization_id AND cc.contact_id = p.contact_id
       ORDER BY c.name NULLS LAST, c.id LIMIT 1) co ON true;
  RETURN v_out;
END;
$$;

REVOKE ALL ON FUNCTION public.crm_accounts_report(text, text, boolean, text, uuid, text, integer, integer)
  FROM PUBLIC, anon, authenticated;
GRANT EXECUTE ON FUNCTION public.crm_accounts_report(text, text, boolean, text, uuid, text, integer, integer) TO service_role;
REVOKE ALL ON FUNCTION public.crm_team_map(text, integer, integer, integer) FROM PUBLIC, anon, authenticated;
GRANT EXECUTE ON FUNCTION public.crm_team_map(text, integer, integer, integer) TO service_role;

COMMENT ON FUNCTION public.crm_accounts_report(text, text, boolean, text, uuid, text, integer, integer) IS
  '534 (I4): one line per company with an open deal in the caller''s scope (crm_deals_for_user, or all with p_all).';
COMMENT ON FUNCTION public.crm_team_map(text, integer, integer, integer) IS
  '534 (I5): each member''s last touch per person within 1 to 365 days; names, channel, date, direction; never text.';
