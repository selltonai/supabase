-- ============================================================
-- Migration: 524_crm-account-map-and-touches
-- Date:      2026-12-05
-- Purpose:   CRM deal owner, cut 1, lane DB-1, decisions I1, I2 and I6 of PLAN_CRM_DEAL_OWNER_AND_COLLABORATORS_2026_12_05.md
--            (CONTRACT_CRM_OWNER_CUT1_2026_12_05.md sections 2 and 3). Read only, no table, from data Sellton holds today.
--              1. crm_member_touches(org, contact_ids): every touch of a member with a person: deal_activities (email, LinkedIn,
--                 call; the member is the actor, else the deal's owner), linkedin_messages through their linkedin_threads (the
--                 thread's owner), linkedin_threads' last message, conversations' last message (the conversation's user).
--              2. crm_nurture_contact_of(org, company, main person): the person nurture follows on a deal. Modal
--                 deal_nurture_service.py _resolve_contact: the main person when a person of the company and live; else the
--                 most advanced live person of the company. Live = pipeline_stage not CLOSED_WON, CLOSED_LOST, NOT_INTERESTED.
--                 Advanced = deal_stages.py CONTACT_TO_DEAL_STAGE and DEAL_STAGE_LEVELS; a stage with no mapping ranks below
--                 every mapped one. Equal rank: Modal takes the first row the database returns (no order); here the oldest
--                 person, then the id.
--              3. crm_account_map(org, company): the company's open deals and people (contract section 2).
--              4. crm_person_touches(org, company, contact_ids, days): per person the members with a chat or a first-degree
--                 mark and their last touch; the members' touches at the company within the days (contract section 3).
--            Every read is limited to the workspace. The app checks who may see the company before it calls.
-- Projects:  selltonai-database/supabase (owner); selltonai (W-1: the account map, the warm path, the collision line);
--            selltonai-modal (M-1 may read crm_person_touches for the collision warning).
-- Contract:  Four new functions, service role only.
-- Depends:   349 (deal_activities), 459 and 460 (deal_people, deals.pipeline_id), 254, 257, 259 (LinkedIn), 272 and 335
--            (contacts.linkedin_signals), 250 (contacts.last_reply_at, last_reply_sentiment).
-- Rollback:  rollback/524_crm-account-map-and-touches.rollback.sql
-- ============================================================

SET LOCAL lock_timeout = '10s';

-- 1. Touches. direction 'outbound', 'inbound', or NULL (a conversation's last message). `counted`: a message counted once in
--    sent and received (LinkedIn from linkedin_messages, email from deal_activities); the thread and conversation summaries
--    and the deals' LinkedIn activities only date a touch.
CREATE OR REPLACE FUNCTION public.crm_member_touches(p_organization_id text, p_contact_ids uuid[])
RETURNS TABLE (contact_id uuid, user_id text, channel text, at timestamptz, direction text, counted boolean)
LANGUAGE sql
STABLE
SECURITY DEFINER
SET search_path = public, pg_temp
AS $$
  SELECT a.contact_id, COALESCE(a.actor_user_id, d.owner_user_id),
         CASE WHEN a.activity_type LIKE 'email%' THEN 'email' WHEN a.activity_type LIKE 'linkedin%' THEN 'linkedin' ELSE 'call' END,
         a.created_at,
         CASE WHEN a.activity_type IN ('email_in', 'linkedin_in') THEN 'inbound' ELSE 'outbound' END,
         a.activity_type IN ('email_in', 'email_out')
    FROM public.deal_activities a
    JOIN public.deals d ON d.id = a.deal_id AND d.organization_id = p_organization_id
   WHERE a.organization_id = p_organization_id AND a.contact_id = ANY (p_contact_ids)
     AND a.activity_type IN ('email_out', 'email_in', 'linkedin_out', 'linkedin_in', 'call_connected')
  UNION ALL
  SELECT t.contact_id, t.owner_user_id, 'linkedin', m.occurred_at, m.direction, true
    FROM public.linkedin_threads t
    JOIN public.linkedin_messages m ON m.unipile_chat_id = t.unipile_chat_id AND m.organization_id = p_organization_id
   WHERE t.organization_id = p_organization_id AND t.contact_id = ANY (p_contact_ids)
  UNION ALL
  SELECT t.contact_id, t.owner_user_id, 'linkedin', t.last_message_at, t.last_direction, false
    FROM public.linkedin_threads t
   WHERE t.organization_id = p_organization_id AND t.contact_id = ANY (p_contact_ids) AND t.last_message_at IS NOT NULL
  UNION ALL
  SELECT cv.contact_id, cv.user_id, COALESCE(cv.channel_type::text, 'email'), cv.last_message_at, NULL::text, false
    FROM public.conversations cv
   WHERE cv.organization_id = p_organization_id AND cv.contact_id = ANY (p_contact_ids) AND cv.last_message_at IS NOT NULL
$$;

-- 2. The person nurture follows (Modal _resolve_contact).
CREATE OR REPLACE FUNCTION public.crm_nurture_contact_of(p_organization_id text, p_company_id uuid, p_primary_contact_id uuid)
RETURNS uuid
LANGUAGE sql
STABLE
SECURITY DEFINER
SET search_path = public, pg_temp
AS $$
  WITH people AS (
    SELECT DISTINCT ct.id, ct.created_at, upper(COALESCE(ct.pipeline_stage, '')) AS stage
      FROM public.company_contacts cc
      JOIN public.contacts ct ON ct.id = cc.contact_id AND ct.organization_id = p_organization_id
     WHERE cc.company_id = p_company_id AND cc.organization_id = p_organization_id
  ), live AS (
    SELECT p.id, p.created_at,
           CASE p.stage WHEN 'LEAD' THEN 1 WHEN 'REENGAGEMENT' THEN 1 WHEN 'APPOINTMENT_REQUESTED' THEN 2
                        WHEN 'APPOINTMENT_CANCELLED' THEN 2 WHEN 'APPOINTMENT_SCHEDULED' THEN 3
                        WHEN 'PRESENTATION_SCHEDULED' THEN 4 WHEN 'CONTRACT_NEGOTIATIONS' THEN 5
                        WHEN 'AGREEMENT_IN_PRINCIPLE' THEN 6 ELSE -1 END AS level
      FROM people p
     WHERE p.stage NOT IN ('CLOSED_WON', 'CLOSED_LOST', 'NOT_INTERESTED')
  )
  SELECT COALESCE(
    (SELECT l.id FROM live l WHERE l.id = p_primary_contact_id),
    (SELECT l.id FROM live l ORDER BY l.level DESC, l.created_at, l.id LIMIT 1))
$$;

-- 3. The account map (contract section 2). deals: the company's open deals; followed_contact_id only when the deal's nurture is
--    on. people: every person of the company; the deal of a person is the open deal whose main person they are, else the oldest
--    open deal they are on; holder = that deal's owner (cut 1). next_step: the person's open task that is due first.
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
    SELECT d.id, d.name, d.owner_user_id, d.pipeline_id, d.primary_contact_id, d.created_at,
           CASE WHEN COALESCE(d.nurture_enabled, false)
                THEN public.crm_nurture_contact_of(p_organization_id, p_company_id, d.primary_contact_id) END AS followed_contact_id
      FROM public.deals d
     WHERE d.organization_id = p_organization_id AND d.company_id = p_company_id AND d.closed_at IS NULL
  ), people AS (
    SELECT ct.id, ct.name, ct.headline, ct.linkedin_url, ct.last_reply_at, ct.last_reply_sentiment
      FROM public.contacts ct WHERE ct.id = ANY (v_people)
  ), place AS (
    SELECT DISTINCT ON (p.id) p.id AS contact_id, od.id AS deal_id, od.owner_user_id, dp.role
      FROM people p
      JOIN open_deals od ON od.primary_contact_id = p.id
        OR EXISTS (SELECT 1 FROM public.deal_people x WHERE x.deal_id = od.id AND x.contact_id = p.id)
      LEFT JOIN public.deal_people dp ON dp.deal_id = od.id AND dp.contact_id = p.id
     ORDER BY p.id, (od.primary_contact_id = p.id) DESC, od.created_at, od.id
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
               'role', CASE WHEN pl.deal_id IS NOT NULL THEN COALESCE(pl.role, 'other') END,
               'on_deal', pl.deal_id IS NOT NULL, 'deal_id', pl.deal_id,
               'holder_user_id', pl.owner_user_id,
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

-- 4. Who is in touch with whom (contract section 3). Members of the workspace only. connected = a LinkedIn chat on the member's
--    account (linkedin_threads), or a first-degree mark read from the member's seat (contacts.linkedin_signals: network_distance
--    1 with network_distance_account_id of one of the member's linkedin_accounts, both of one read, as
--    linkedin-enrichment-merge.ts networkDistanceAppliesToAccount; an untagged mark names no seat and counts for nobody).
--    company_recent: per member and person of the company, the last touch within p_days (1 to 90, default 7) that the member
--    sent, or a conversation's last message; the newest 200, each source read from its (workspace, date) index. At most 200 people (22023 too_many_contacts); days outside 1 to 90: 22023
--    days_out_of_range.
CREATE OR REPLACE FUNCTION public.crm_person_touches(
  p_organization_id text,
  p_company_id      uuid,
  p_contact_ids     uuid[],
  p_days            integer DEFAULT 7
) RETURNS jsonb
LANGUAGE plpgsql
STABLE
SECURITY DEFINER
SET search_path = public, pg_temp
AS $$
DECLARE
  v_days integer := COALESCE(p_days, 7);
  v_ids uuid[];
  v_since timestamptz;
  v_people jsonb;
  v_recent jsonb;
BEGIN
  IF COALESCE(cardinality(p_contact_ids), 0) > 200 THEN
    RAISE EXCEPTION 'crm_person_touches: at most 200 people' USING ERRCODE = '22023', DETAIL = 'too_many_contacts';
  END IF;
  IF v_days < 1 OR v_days > 90 THEN
    RAISE EXCEPTION 'crm_person_touches: days from 1 to 90' USING ERRCODE = '22023', DETAIL = 'days_out_of_range';
  END IF;
  IF p_company_id IS NOT NULL THEN
    IF NOT EXISTS (SELECT 1 FROM public.companies c WHERE c.id = p_company_id AND c.organization_id = p_organization_id) THEN
      RAISE EXCEPTION 'crm_person_touches: no such company in this workspace' USING ERRCODE = 'P0002', DETAIL = 'company_not_found';
    END IF;
  END IF;
  v_since := now() - make_interval(days => v_days);
  -- the asked people of this workspace, in the order asked, each once
  SELECT COALESCE(array_agg(x.id ORDER BY x.n), '{}') INTO v_ids
    FROM (SELECT DISTINCT ON (u.id) u.id, u.n FROM unnest(COALESCE(p_contact_ids, '{}')) WITH ORDINALITY AS u(id, n)
           JOIN public.contacts ct ON ct.id = u.id AND ct.organization_id = p_organization_id
          ORDER BY u.id, u.n) x;

  WITH members AS (
    SELECT DISTINCT uo.user_id FROM public.user_organizations uo WHERE uo.organization_id = p_organization_id
  ), t AS (
    SELECT * FROM public.crm_member_touches(p_organization_id, v_ids)
  ), chats AS (
    SELECT DISTINCT lt.contact_id, lt.owner_user_id AS user_id
      FROM public.linkedin_threads lt
     WHERE lt.organization_id = p_organization_id AND lt.contact_id = ANY (v_ids)
  ), marks AS (
    SELECT DISTINCT ct.id AS contact_id, la.user_id
      FROM public.contacts ct
      JOIN public.linkedin_accounts la
        ON la.organization_id = p_organization_id
       AND la.id::text = ct.linkedin_signals->'network_distance_account_id'->>'value'
     WHERE ct.id = ANY (v_ids) AND ct.organization_id = p_organization_id
       AND ct.linkedin_signals->'network_distance'->>'value' = '1'
       AND ct.linkedin_signals->'network_distance_account_id'->>'fetched_at'
           IS NOT DISTINCT FROM ct.linkedin_signals->'network_distance'->>'fetched_at'
  ), pairs AS (
    SELECT t.contact_id, t.user_id FROM t
    UNION SELECT chats.contact_id, chats.user_id FROM chats
    UNION SELECT marks.contact_id, marks.user_id FROM marks
  ), per AS (
    SELECT p.contact_id, p.user_id,
           (EXISTS (SELECT 1 FROM chats c WHERE c.contact_id = p.contact_id AND c.user_id = p.user_id)
            OR EXISTS (SELECT 1 FROM marks k WHERE k.contact_id = p.contact_id AND k.user_id = p.user_id)) AS connected,
           l.at, l.channel
      FROM pairs p
      JOIN members m ON m.user_id = p.user_id
      LEFT JOIN LATERAL (SELECT t.at, t.channel FROM t WHERE t.contact_id = p.contact_id AND t.user_id = p.user_id
                          ORDER BY t.at DESC LIMIT 1) l ON true
  )
  SELECT COALESCE(jsonb_agg(jsonb_build_object(
           'contact_id', i.id,
           'members', COALESCE((SELECT jsonb_agg(jsonb_build_object('user_id', per.user_id, 'connected', per.connected,
                                                                    'last_touch_at', per.at, 'channel', per.channel)
                                                 ORDER BY per.at DESC NULLS LAST, per.user_id)
                                  FROM per WHERE per.contact_id = i.id), '[]'::jsonb))
         ORDER BY i.n), '[]'::jsonb)
    INTO v_people
    FROM unnest(v_ids) WITH ORDINALITY AS i(id, n);

  -- company_recent: bounded by the days and by 200 rows a source, each read from its (workspace, date) index:
  -- deal_activities (organization_id, created_at), linkedin_messages (organization_id, occurred_at), linkedin_threads
  -- (organization_id, last_message_at), conversations (last_message_at); the person must be of the company.
  WITH touches AS (
    (SELECT a.contact_id, COALESCE(a.actor_user_id, d.owner_user_id) AS user_id,
            CASE WHEN a.activity_type LIKE 'email%' THEN 'email' WHEN a.activity_type LIKE 'linkedin%' THEN 'linkedin' ELSE 'call' END AS channel,
            a.created_at AS at
       FROM public.deal_activities a
       JOIN public.deals d ON d.id = a.deal_id AND d.organization_id = p_organization_id
      WHERE p_company_id IS NOT NULL AND a.organization_id = p_organization_id AND a.created_at >= v_since
        AND a.activity_type IN ('email_out', 'linkedin_out', 'call_connected')
        AND EXISTS (SELECT 1 FROM public.company_contacts cc WHERE cc.company_id = p_company_id
                      AND cc.contact_id = a.contact_id AND cc.organization_id = p_organization_id)
      ORDER BY a.created_at DESC LIMIT 200)
    UNION ALL
    (SELECT t.contact_id, t.owner_user_id, 'linkedin', m.occurred_at
       FROM public.linkedin_messages m
       JOIN public.linkedin_threads t ON t.unipile_chat_id = m.unipile_chat_id AND t.organization_id = p_organization_id
      WHERE p_company_id IS NOT NULL AND m.organization_id = p_organization_id AND m.occurred_at >= v_since
        AND m.direction = 'outbound'
        AND EXISTS (SELECT 1 FROM public.company_contacts cc WHERE cc.company_id = p_company_id
                      AND cc.contact_id = t.contact_id AND cc.organization_id = p_organization_id)
      ORDER BY m.occurred_at DESC LIMIT 200)
    UNION ALL
    (SELECT t.contact_id, t.owner_user_id, 'linkedin', t.last_message_at
       FROM public.linkedin_threads t
      WHERE p_company_id IS NOT NULL AND t.organization_id = p_organization_id AND t.last_message_at >= v_since
        AND t.last_direction = 'outbound'
        AND EXISTS (SELECT 1 FROM public.company_contacts cc WHERE cc.company_id = p_company_id
                      AND cc.contact_id = t.contact_id AND cc.organization_id = p_organization_id)
      ORDER BY t.last_message_at DESC LIMIT 200)
    UNION ALL
    (SELECT cv.contact_id, cv.user_id, COALESCE(cv.channel_type::text, 'email'), cv.last_message_at
       FROM public.conversations cv
      WHERE p_company_id IS NOT NULL AND cv.organization_id = p_organization_id AND cv.last_message_at >= v_since
        AND EXISTS (SELECT 1 FROM public.company_contacts cc WHERE cc.company_id = p_company_id
                      AND cc.contact_id = cv.contact_id AND cc.organization_id = p_organization_id)
      ORDER BY cv.last_message_at DESC LIMIT 200)
  ), latest AS (
    SELECT DISTINCT ON (x.user_id, x.contact_id) x.user_id, x.contact_id, x.at, x.channel
      FROM touches x
     WHERE x.at <= now() + interval '1 minute'
       AND EXISTS (SELECT 1 FROM public.user_organizations uo WHERE uo.organization_id = p_organization_id AND uo.user_id = x.user_id)
     ORDER BY x.user_id, x.contact_id, x.at DESC
  )
  SELECT COALESCE(jsonb_agg(jsonb_build_object('user_id', r.user_id, 'contact_id', r.contact_id, 'at', r.at, 'channel', r.channel)
                            ORDER BY r.at DESC, r.user_id, r.contact_id), '[]'::jsonb)
    INTO v_recent
    FROM (SELECT * FROM latest ORDER BY latest.at DESC LIMIT 200) r;

  RETURN jsonb_build_object('people', v_people, 'company_recent', v_recent);
END;
$$;

REVOKE ALL ON FUNCTION public.crm_member_touches(text, uuid[]) FROM PUBLIC, anon, authenticated;
GRANT EXECUTE ON FUNCTION public.crm_member_touches(text, uuid[]) TO service_role;
REVOKE ALL ON FUNCTION public.crm_nurture_contact_of(text, uuid, uuid) FROM PUBLIC, anon, authenticated;
GRANT EXECUTE ON FUNCTION public.crm_nurture_contact_of(text, uuid, uuid) TO service_role;
REVOKE ALL ON FUNCTION public.crm_account_map(text, uuid) FROM PUBLIC, anon, authenticated;
GRANT EXECUTE ON FUNCTION public.crm_account_map(text, uuid) TO service_role;
REVOKE ALL ON FUNCTION public.crm_person_touches(text, uuid, uuid[], integer) FROM PUBLIC, anon, authenticated;
GRANT EXECUTE ON FUNCTION public.crm_person_touches(text, uuid, uuid[], integer) TO service_role;
