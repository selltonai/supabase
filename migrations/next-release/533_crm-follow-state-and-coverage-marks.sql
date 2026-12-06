-- ============================================================
-- Migration: 533_crm-follow-state-and-coverage-marks
-- Date:      2026-12-06
-- Purpose:   CRM deal owner, cut 3, lane DB-3, items 1 and 2 (CONTRACT_CRM_OWNER_CUT3_2026_12_06.md sections 1 and 2;
--            plan decisions F1, F2, F4, I3).
--              1. deals.two_at_once (F1): the deal may follow two people of the deal in one week.
--              2. deal_follow_state (F2, F4): the person nurture follows on a deal, pinned by a member or moved by nurture.
--              3. deal_marks (I3): coverage marks. Computed (single_threaded, no_decision_maker) by crm_refresh_deal_marks;
--                 from a signal (champion_left, person_left, new_decision_maker) by crm_add_deal_mark.
--              4. deal_people.left_at: a signal said the person left. A person with left_at is never followed.
--              5. crm_nurture_contact_of(org, company, main person, deal) reads deal_follow_state first; crm_account_map
--                 (527's body, one line marked 533) calls it with d.id. The 3-argument form (524) stays as it is for callers
--                 that have no deal (it cannot read a deal's state; a default argument would make 3-argument calls ambiguous).
--              6. crm_set_followed, crm_set_two_at_once, crm_company_followups, crm_deal_engagement (helper),
--                 crm_refresh_deal_marks, crm_add_deal_mark, crm_clear_deal_mark, crm_deal_coverage.
--            Activity types followed_changed and two_at_once_changed join the deal_activities check.
-- Projects:  selltonai-database/supabase (owner); selltonai-modal (M-3: rotation, pace, marks refresh, signal marks);
--            selltonai (W-3: coverage marks, followed person, two at once).
-- Contract:  Additive tables and columns; every function service role only; the functions that take a member re-check
--            membership (the app checks rights first). New overload crm_nurture_contact_of(text, uuid, uuid, uuid);
--            524's crm_nurture_contact_of(text, uuid, uuid) is unchanged.
-- Depends:   349 (deals, deal_activities), 459 (deal_people), 501 (crm_member_or_null), 524, 526 (crm_holder_activity),
--            527 (crm_account_map).
-- Rollback:  rollback/533_crm-follow-state-and-coverage-marks.rollback.sql
-- ============================================================

SET LOCAL lock_timeout = '10s';

-- ------------------------------------------------------------
-- 1. Tables and columns (contract section 1)
-- ------------------------------------------------------------
-- F1: off by default; on, nurture may follow followed_contact_id and second_contact_id of this deal in one week.
ALTER TABLE public.deals ADD COLUMN IF NOT EXISTS two_at_once boolean NOT NULL DEFAULT false;
COMMENT ON COLUMN public.deals.two_at_once IS
  '533 (F1): nurture may follow two people of this deal in the same week (deal_follow_state.second_contact_id). crm_set_two_at_once.';

-- A signal said this person left the company (crm_add_deal_mark, champion_left or person_left). Never followed after that.
ALTER TABLE public.deal_people ADD COLUMN IF NOT EXISTS left_at timestamptz;
COMMENT ON COLUMN public.deal_people.left_at IS
  '533 (I3): set when a signal says the person left (crm_add_deal_mark). A person with left_at is never followed.';

-- F2, F4: one row per deal. No row = today's rule (crm_nurture_contact_of). pinned = a member picked the person
-- (crm_set_followed); else nurture wrote it (reason main or a rotation reason). changed_by NULL = Sellton.
CREATE TABLE IF NOT EXISTS public.deal_follow_state (
  deal_id             uuid PRIMARY KEY REFERENCES public.deals(id) ON DELETE CASCADE,
  organization_id     text NOT NULL REFERENCES public.organization(id) ON DELETE CASCADE,
  followed_contact_id uuid REFERENCES public.contacts(id) ON DELETE CASCADE,
  second_contact_id   uuid REFERENCES public.contacts(id) ON DELETE SET NULL,
  -- the person followed before the last change, so the app can name them ("{person} went quiet"); NULL on a new row
  previous_contact_id uuid REFERENCES public.contacts(id) ON DELETE SET NULL,
  pinned              boolean NOT NULL DEFAULT false,
  reason              text,
  changed_at          timestamptz NOT NULL DEFAULT now(),
  changed_by          text,
  CONSTRAINT deal_follow_state_reason_check CHECK (
    reason IS NULL OR reason IN ('main', 'pinned', 'rotated_quiet', 'rotated_no', 'rotated_left', 'signal_restart')),
  CONSTRAINT deal_follow_state_second_check CHECK (second_contact_id IS NULL OR second_contact_id IS DISTINCT FROM followed_contact_id)
);
CREATE INDEX IF NOT EXISTS idx_deal_follow_state_org ON public.deal_follow_state (organization_id);
COMMENT ON TABLE public.deal_follow_state IS
  '533 (F1, F2, F4): the person nurture follows on a deal. Read by crm_nurture_contact_of; a member pins with crm_set_followed; '
  'Modal nurture writes the rotation (reason main, rotated_quiet, rotated_no, rotated_left, signal_restart).';

-- previous_contact_id is kept by the database, not by each writer: an update that changes followed_contact_id stores the
-- old person in previous_contact_id, whoever writes it (crm_set_followed or Modal's rotation). A new row (also the first
-- row after a pin is cleared, which deletes the row) starts with NULL. An update that keeps the person keeps the value.
CREATE OR REPLACE FUNCTION public.keep_deal_follow_previous()
RETURNS trigger
LANGUAGE plpgsql
SET search_path = public, pg_temp
AS $$
BEGIN
  IF TG_OP = 'INSERT' THEN
    NEW.previous_contact_id := NULL;
  ELSIF NEW.followed_contact_id IS DISTINCT FROM OLD.followed_contact_id THEN
    NEW.previous_contact_id := OLD.followed_contact_id;
  ELSE
    NEW.previous_contact_id := OLD.previous_contact_id;
  END IF;
  RETURN NEW;
END;
$$;
REVOKE ALL ON FUNCTION public.keep_deal_follow_previous() FROM PUBLIC, anon, authenticated;
DROP TRIGGER IF EXISTS trg_deal_follow_previous ON public.deal_follow_state;
CREATE TRIGGER trg_deal_follow_previous
  BEFORE INSERT OR UPDATE ON public.deal_follow_state
  FOR EACH ROW EXECUTE FUNCTION public.keep_deal_follow_previous();

-- I3: coverage marks. One open row per (deal, mark, contact); a cleared row stays as history.
CREATE TABLE IF NOT EXISTS public.deal_marks (
  id               uuid PRIMARY KEY DEFAULT gen_random_uuid(),
  deal_id          uuid NOT NULL REFERENCES public.deals(id) ON DELETE CASCADE,
  organization_id  text NOT NULL REFERENCES public.organization(id) ON DELETE CASCADE,
  mark             text NOT NULL,
  contact_id       uuid REFERENCES public.contacts(id) ON DELETE CASCADE,
  source           text NOT NULL DEFAULT 'computed',
  source_signal_id text,
  created_at       timestamptz NOT NULL DEFAULT now(),
  cleared_at       timestamptz,
  CONSTRAINT deal_marks_mark_check CHECK (
    mark IN ('single_threaded', 'no_decision_maker', 'champion_left', 'person_left', 'new_decision_maker')),
  CONSTRAINT deal_marks_source_check CHECK (source IN ('computed', 'signal'))
);
-- the contact is part of the key; NULL (a computed mark, a new decision maker) counts as one value
CREATE UNIQUE INDEX IF NOT EXISTS uq_deal_marks_open
  ON public.deal_marks (deal_id, mark, COALESCE(contact_id, '00000000-0000-0000-0000-000000000000'::uuid))
  WHERE cleared_at IS NULL;
CREATE INDEX IF NOT EXISTS idx_deal_marks_org_open ON public.deal_marks (organization_id, mark) WHERE cleared_at IS NULL;
COMMENT ON TABLE public.deal_marks IS
  '533 (I3): coverage marks. single_threaded, no_decision_maker: source computed, opened and cleared by crm_refresh_deal_marks. '
  'champion_left, person_left, new_decision_maker: source signal, crm_add_deal_mark; cleared by hand only (crm_clear_deal_mark).';

REVOKE ALL ON TABLE public.deal_follow_state, public.deal_marks FROM anon, authenticated;
GRANT ALL ON TABLE public.deal_follow_state, public.deal_marks TO service_role;
ALTER TABLE public.deal_follow_state ENABLE ROW LEVEL SECURITY;
ALTER TABLE public.deal_marks ENABLE ROW LEVEL SECURITY;

-- Activity types: the list the deal_activities check holds now, and two more (526's way: read from the constraint so that
-- no type of another migration is lost; the rollback takes the two out the same way).
DO $$
DECLARE
  v_types text[];
BEGIN
  SELECT array_agg(m.t[1] ORDER BY m.n) INTO v_types
    FROM pg_constraint c, regexp_matches(pg_get_constraintdef(c.oid), '''([a-z_0-9]+)''', 'g') WITH ORDINALITY AS m(t, n)
   WHERE c.conrelid = 'public.deal_activities'::regclass AND c.conname = 'deal_activities_type_check';
  IF v_types IS NULL THEN
    RAISE EXCEPTION '533: deal_activities_type_check not found';
  END IF;
  IF v_types @> ARRAY['followed_changed', 'two_at_once_changed'] THEN
    RETURN;   -- applied before: nothing to change
  END IF;
  SELECT v_types || array_agg(x.t ORDER BY x.n) INTO v_types
    FROM unnest(ARRAY['followed_changed', 'two_at_once_changed']) WITH ORDINALITY AS x(t, n)
   WHERE NOT x.t = ANY (v_types);
  ALTER TABLE public.deal_activities DROP CONSTRAINT IF EXISTS deal_activities_type_check_v12_next;
  EXECUTE format('ALTER TABLE public.deal_activities ADD CONSTRAINT deal_activities_type_check_v12_next CHECK (activity_type IN (%s)) NOT VALID',
                 (SELECT string_agg(quote_literal(t), ', ' ORDER BY n) FROM unnest(v_types) WITH ORDINALITY AS u(t, n)));
  ALTER TABLE public.deal_activities VALIDATE CONSTRAINT deal_activities_type_check_v12_next;
  ALTER TABLE public.deal_activities DROP CONSTRAINT deal_activities_type_check;
  ALTER TABLE public.deal_activities RENAME CONSTRAINT deal_activities_type_check_v12_next TO deal_activities_type_check;
END;
$$;

-- ------------------------------------------------------------
-- 2. Who is followed (contract section 2, first item; section 3 "Who is followed")
-- ------------------------------------------------------------
-- The person nurture follows on a deal (the deal's form; 524's 3-argument form stays for callers with no deal). With a
-- deal_follow_state row: the row's person (the pinned person, else
-- the followed person), when still on the deal (a deal_people row, or the main person with no deal_people row) and without
-- left_at. Only with no row does it use today's rule (524, Modal _resolve_contact): the main person when a live person of the
-- company, else the most advanced live person. A row whose person is no longer valid also falls back to today's rule, so a
-- person who left is never returned while nurture has not rotated yet. With p_deal_id, people with left_at on that deal are
-- never chosen by today's rule either. p_deal_id NULL answers as 524.
CREATE OR REPLACE FUNCTION public.crm_nurture_contact_of(
  p_organization_id text, p_company_id uuid, p_primary_contact_id uuid, p_deal_id uuid
)
RETURNS uuid
LANGUAGE sql
STABLE
SECURITY DEFINER
SET search_path = public, pg_temp
AS $$
  WITH state AS (
    SELECT s.followed_contact_id AS id
      FROM public.deal_follow_state s
     WHERE p_deal_id IS NOT NULL AND s.deal_id = p_deal_id AND s.organization_id = p_organization_id
       AND s.followed_contact_id IS NOT NULL
       AND (EXISTS (SELECT 1 FROM public.deal_people dp
                     WHERE dp.deal_id = s.deal_id AND dp.contact_id = s.followed_contact_id AND dp.left_at IS NULL)
            OR (s.followed_contact_id = p_primary_contact_id
                AND NOT EXISTS (SELECT 1 FROM public.deal_people dp
                                 WHERE dp.deal_id = s.deal_id AND dp.contact_id = s.followed_contact_id)))
  ), people AS (
    SELECT DISTINCT ct.id, ct.created_at, upper(COALESCE(ct.pipeline_stage, '')) AS stage
      FROM public.company_contacts cc
      JOIN public.contacts ct ON ct.id = cc.contact_id AND ct.organization_id = p_organization_id
     WHERE cc.company_id = p_company_id AND cc.organization_id = p_organization_id
       AND NOT EXISTS (SELECT 1 FROM public.deal_people dp
                        WHERE p_deal_id IS NOT NULL AND dp.deal_id = p_deal_id AND dp.contact_id = ct.id
                          AND dp.left_at IS NOT NULL)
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
    (SELECT state.id FROM state),
    (SELECT l.id FROM live l WHERE l.id = p_primary_contact_id),
    (SELECT l.id FROM live l ORDER BY l.level DESC, l.created_at, l.id LIMIT 1))
$$;
REVOKE ALL ON FUNCTION public.crm_nurture_contact_of(text, uuid, uuid, uuid) FROM PUBLIC, anon, authenticated;
GRANT EXECUTE ON FUNCTION public.crm_nurture_contact_of(text, uuid, uuid, uuid) TO service_role;
COMMENT ON FUNCTION public.crm_nurture_contact_of(text, uuid, uuid, uuid) IS
  '533 (F2): the person nurture follows on a deal: deal_follow_state first (still on the deal, no left_at), else 524''s rule.';

-- The account map's followed (527's body; one line marked 533 passes the deal id).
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
                THEN public.crm_nurture_contact_of(p_organization_id, p_company_id, d.primary_contact_id, d.id) END AS followed_contact_id,   -- 533: the deal's follow state first
           fs.reason AS follow_reason, fs.pinned AS follow_pinned, fs.previous_contact_id AS follow_previous_contact_id,   -- 533
           fs.second_contact_id AS follow_second_contact_id, d.two_at_once   -- 533
      FROM public.deals d
      LEFT JOIN public.deal_follow_state fs ON fs.deal_id = d.id   -- 533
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
               'primary_contact_id', od.primary_contact_id, 'followed_contact_id', od.followed_contact_id,
               -- 533: the follow state for the words "Followed now: {person}, {reason}" (NULL when the deal has no row)
               'follow_reason', od.follow_reason, 'follow_pinned', od.follow_pinned,
               'previous_contact_id', od.follow_previous_contact_id, 'second_contact_id', od.follow_second_contact_id,
               'two_at_once', od.two_at_once)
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

-- ------------------------------------------------------------
-- 3. Pick the followed person and the two-at-once switch (contract section 2; F1, F4)
-- ------------------------------------------------------------
-- A member pins the person nurture follows on a deal. The person must be on the deal (a deal_people row, or the main person
-- with no deal_people row) and must not have left (left_at). Writes the state with pinned true and reason pinned, and the
-- activity followed_changed. p_contact_id NULL clears the pin: the state row is deleted, so crm_nurture_contact_of uses
-- today's rule until the next nurture run writes the state again (contract: "the next nurture run decides").
-- Returns true when something changed. The app checks the actor's right (owner or admin) first; here only membership.
CREATE OR REPLACE FUNCTION public.crm_set_followed(
  p_organization_id text, p_deal_id uuid, p_contact_id uuid, p_actor_user_id text
) RETURNS boolean
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = public, pg_temp
AS $$
DECLARE
  v_deal public.deals;
  v_prev public.deal_follow_state;
  v_on_deal boolean;
BEGIN
  SELECT * INTO v_deal FROM public.deals d WHERE d.id = p_deal_id AND d.organization_id = p_organization_id FOR UPDATE;
  IF v_deal.id IS NULL THEN
    RAISE EXCEPTION 'crm_set_followed: no such deal in this workspace' USING ERRCODE = 'P0002', DETAIL = 'deal_not_found';
  END IF;
  IF p_actor_user_id IS NOT NULL AND public.crm_member_or_null(p_organization_id, p_actor_user_id) IS NULL THEN
    RAISE EXCEPTION 'crm_set_followed: the actor is not a member' USING ERRCODE = '22023', DETAIL = 'actor_not_a_member';
  END IF;
  SELECT * INTO v_prev FROM public.deal_follow_state s WHERE s.deal_id = p_deal_id;

  IF p_contact_id IS NULL THEN
    IF v_prev.deal_id IS NULL THEN
      RETURN false;
    END IF;
    DELETE FROM public.deal_follow_state s WHERE s.deal_id = p_deal_id;
    PERFORM public.crm_holder_activity(p_deal_id, p_organization_id, 'followed_changed', p_actor_user_id, NULL,
      'Followed person cleared',
      jsonb_build_object('contact_id', NULL, 'previous_contact_id', v_prev.followed_contact_id, 'pinned', false));
    RETURN true;
  END IF;

  -- on the deal and not left (contract: "the contact must be on the deal, without left_at")
  SELECT CASE
           WHEN EXISTS (SELECT 1 FROM public.deal_people dp WHERE dp.deal_id = p_deal_id AND dp.contact_id = p_contact_id)
             THEN EXISTS (SELECT 1 FROM public.deal_people dp
                           WHERE dp.deal_id = p_deal_id AND dp.contact_id = p_contact_id AND dp.left_at IS NULL)
           ELSE p_contact_id = v_deal.primary_contact_id
         END
    INTO v_on_deal;
  IF NOT COALESCE(v_on_deal, false) THEN
    RAISE EXCEPTION 'crm_set_followed: the person is not on the deal or has left' USING ERRCODE = '22023',
      DETAIL = CASE WHEN EXISTS (SELECT 1 FROM public.deal_people dp WHERE dp.deal_id = p_deal_id AND dp.contact_id = p_contact_id)
                    THEN 'contact_left' ELSE 'contact_not_on_deal' END;
  END IF;
  IF v_prev.pinned AND v_prev.followed_contact_id = p_contact_id THEN
    RETURN false;   -- already pinned on this person
  END IF;

  INSERT INTO public.deal_follow_state (deal_id, organization_id, followed_contact_id, second_contact_id, pinned, reason,
                                        changed_at, changed_by)
  VALUES (p_deal_id, p_organization_id, p_contact_id, NULL, true, 'pinned', now(), p_actor_user_id)
  ON CONFLICT (deal_id) DO UPDATE
     SET followed_contact_id = EXCLUDED.followed_contact_id,
         -- the second person stays unless it is the newly pinned one
         second_contact_id = NULLIF(public.deal_follow_state.second_contact_id, EXCLUDED.followed_contact_id),
         pinned = true, reason = 'pinned', changed_at = now(), changed_by = p_actor_user_id;
  PERFORM public.crm_holder_activity(p_deal_id, p_organization_id, 'followed_changed', p_actor_user_id, p_contact_id,
    'Followed person changed',
    jsonb_build_object('contact_id', p_contact_id, 'previous_contact_id', v_prev.followed_contact_id, 'pinned', true));
  RETURN true;
END;
$$;

-- F1: the owner or an admin turns "two at once" on or off (the app checks the right; here only membership). Writes the
-- activity two_at_once_changed when the value changes. Off clears deal_follow_state.second_contact_id, so a second person is
-- never followed on a deal that no longer allows it. Returns the value now set.
CREATE OR REPLACE FUNCTION public.crm_set_two_at_once(
  p_organization_id text, p_deal_id uuid, p_on boolean, p_actor_user_id text
) RETURNS boolean
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = public, pg_temp
AS $$
DECLARE
  v_old boolean;
  v_new boolean := COALESCE(p_on, false);
BEGIN
  SELECT d.two_at_once INTO v_old FROM public.deals d
   WHERE d.id = p_deal_id AND d.organization_id = p_organization_id FOR UPDATE;
  IF NOT FOUND THEN
    RAISE EXCEPTION 'crm_set_two_at_once: no such deal in this workspace' USING ERRCODE = 'P0002', DETAIL = 'deal_not_found';
  END IF;
  IF p_actor_user_id IS NOT NULL AND public.crm_member_or_null(p_organization_id, p_actor_user_id) IS NULL THEN
    RAISE EXCEPTION 'crm_set_two_at_once: the actor is not a member' USING ERRCODE = '22023', DETAIL = 'actor_not_a_member';
  END IF;
  IF v_old = v_new THEN
    RETURN v_new;
  END IF;
  UPDATE public.deals d SET two_at_once = v_new WHERE d.id = p_deal_id;
  IF NOT v_new THEN
    UPDATE public.deal_follow_state s SET second_contact_id = NULL WHERE s.deal_id = p_deal_id AND s.second_contact_id IS NOT NULL;
  END IF;
  PERFORM public.crm_holder_activity(p_deal_id, p_organization_id, 'two_at_once_changed', p_actor_user_id, NULL,
    CASE WHEN v_new THEN 'Two at once on' ELSE 'Two at once off' END, jsonb_build_object('on', v_new));
  RETURN v_new;
END;
$$;

-- ------------------------------------------------------------
-- 4. Pace (contract section 2; F1): the nurture follow-ups at one company
-- ------------------------------------------------------------
-- The nurture follow-up tasks created at a company within p_days (1 to 30), across all the workspace's deals at that
-- company, any status except cancelled: [{deal_id, contact_id, task_id, at}], newest first. A nurture follow-up is a task of
-- a deal whose metadata.source is deal_nurture and that carries metadata.nurture_cycle (Modal deal_nurture_service writes
-- both on every drafted follow-up; the cold decide task carries no cycle and is no follow-up). Modal reads it with p_days 7
-- before a follow-up: a row for another person blocks this week's follow-up (skip_reason company_pace).
CREATE OR REPLACE FUNCTION public.crm_company_followups(p_organization_id text, p_company_id uuid, p_days integer DEFAULT 7)
RETURNS jsonb
LANGUAGE plpgsql
STABLE
SECURITY DEFINER
SET search_path = public, pg_temp
AS $$
DECLARE
  v_days integer := COALESCE(p_days, 7);
  v_out jsonb;
BEGIN
  IF v_days < 1 OR v_days > 30 THEN
    RAISE EXCEPTION 'crm_company_followups: days from 1 to 30' USING ERRCODE = '22023', DETAIL = 'days_out_of_range';
  END IF;
  IF NOT EXISTS (SELECT 1 FROM public.companies c WHERE c.id = p_company_id AND c.organization_id = p_organization_id) THEN
    RAISE EXCEPTION 'crm_company_followups: no such company in this workspace' USING ERRCODE = 'P0002', DETAIL = 'company_not_found';
  END IF;
  SELECT COALESCE(jsonb_agg(jsonb_build_object('deal_id', t.deal_id, 'contact_id', t.contact_id, 'task_id', t.id,
                                               'at', t.created_at) ORDER BY t.created_at DESC, t.id), '[]'::jsonb)
    INTO v_out
    FROM public.deals d
    JOIN public.tasks t ON t.deal_id = d.id AND t.organization_id = p_organization_id
   WHERE d.organization_id = p_organization_id AND d.company_id = p_company_id
     AND t.created_at >= now() - make_interval(days => v_days)
     AND t.status::text <> 'cancelled'
     AND t.metadata->>'source' = 'deal_nurture' AND t.metadata ? 'nurture_cycle';
  RETURN v_out;
END;
$$;

-- ------------------------------------------------------------
-- 5. Engagement and coverage marks (contract section 2; I3)
-- ------------------------------------------------------------
-- The people of deals and whether each is engaged. p_deal_ids NULL = every open deal of the workspace; else those deals
-- (open or not). People of a deal = its deal_people rows without left_at, plus the main person when they have no deal_people
-- row (role other). Engaged = within the last 90 days an inbound message from that person on any channel (contacts.last_reply_at,
-- contacts.last_incoming_email_at, an email_in or linkedin_in deal activity, an inbound LinkedIn message or a thread whose last
-- message came in), or a completed call or meeting task with them (completed_at, else updated_at). Engagement is the
-- person's, whatever deal or member it came through. One read per source for the whole set, no loop per deal.
CREATE OR REPLACE FUNCTION public.crm_deal_engagement(p_organization_id text, p_deal_ids uuid[] DEFAULT NULL)
RETURNS TABLE (deal_id uuid, contact_id uuid, role text, engaged boolean)
LANGUAGE sql
STABLE
SECURITY DEFINER
SET search_path = public, pg_temp
AS $$
  WITH deals_in AS (
    SELECT d.id, d.primary_contact_id FROM public.deals d
     WHERE d.organization_id = p_organization_id
       AND ((p_deal_ids IS NULL AND d.closed_at IS NULL) OR d.id = ANY (p_deal_ids))
  ), people AS (
    SELECT dp.deal_id, dp.contact_id, dp.role
      FROM public.deal_people dp JOIN deals_in di ON di.id = dp.deal_id
     WHERE dp.left_at IS NULL
    UNION
    SELECT di.id, di.primary_contact_id, 'other'
      FROM deals_in di
     WHERE di.primary_contact_id IS NOT NULL
       AND NOT EXISTS (SELECT 1 FROM public.deal_people dp WHERE dp.deal_id = di.id AND dp.contact_id = di.primary_contact_id)
  ), ids AS (
    SELECT DISTINCT p.contact_id FROM people p
  ), engaged AS (
    SELECT ct.id FROM public.contacts ct JOIN ids ON ids.contact_id = ct.id
     WHERE ct.organization_id = p_organization_id
       AND GREATEST(ct.last_reply_at, ct.last_incoming_email_at) >= now() - interval '90 days'
    UNION
    SELECT a.contact_id FROM public.deal_activities a JOIN ids ON ids.contact_id = a.contact_id
     WHERE a.organization_id = p_organization_id AND a.activity_type IN ('email_in', 'linkedin_in')
       AND a.created_at >= now() - interval '90 days'
    UNION
    SELECT t.contact_id FROM public.linkedin_threads t JOIN ids ON ids.contact_id = t.contact_id
      JOIN public.linkedin_messages m ON m.unipile_chat_id = t.unipile_chat_id AND m.organization_id = p_organization_id
     WHERE t.organization_id = p_organization_id AND m.direction = 'inbound' AND m.occurred_at >= now() - interval '90 days'
    UNION
    SELECT t.contact_id FROM public.linkedin_threads t JOIN ids ON ids.contact_id = t.contact_id
     WHERE t.organization_id = p_organization_id AND t.last_direction = 'inbound'
       AND t.last_message_at >= now() - interval '90 days'
    UNION
    SELECT tk.contact_id FROM public.tasks tk JOIN ids ON ids.contact_id = tk.contact_id
     WHERE tk.organization_id = p_organization_id AND tk.status::text = 'completed'
       AND tk.task_type::text IN ('call', 'meeting')
       AND COALESCE(tk.completed_at, tk.updated_at) >= now() - interval '90 days'
  )
  SELECT p.deal_id, p.contact_id, p.role, (e.id IS NOT NULL)
    FROM people p LEFT JOIN engaged e ON e.id = p.contact_id
$$;

-- Opens and clears the computed marks of a workspace in one statement (contract: set-based, no loop per deal):
--   single_threaded   = exactly one person on the deal is engaged;
--   no_decision_maker = no engaged person on the deal has the role decision_maker (also when nobody is engaged).
-- Every open deal is computed; a computed mark of a deal that is no longer open, or no longer true, is cleared. Signal
-- marks (source signal) are never touched here. Returns the number of rows changed (opened + cleared). Modal runs it once
-- per workspace in each daily nurture run.
CREATE OR REPLACE FUNCTION public.crm_refresh_deal_marks(p_organization_id text)
RETURNS integer
LANGUAGE sql
VOLATILE
SECURITY DEFINER
SET search_path = public, pg_temp
AS $$
  WITH eng AS (
    SELECT * FROM public.crm_deal_engagement(p_organization_id, NULL)
  ), per AS (
    SELECT d.id AS deal_id,
           count(DISTINCT e.contact_id) FILTER (WHERE e.engaged) AS n_engaged,
           COALESCE(bool_or(e.engaged AND e.role = 'decision_maker'), false) AS has_dm
      FROM public.deals d
      LEFT JOIN eng e ON e.deal_id = d.id
     WHERE d.organization_id = p_organization_id AND d.closed_at IS NULL
     GROUP BY d.id
  ), want AS (
    SELECT per.deal_id, 'single_threaded'::text AS mark FROM per WHERE per.n_engaged = 1
    UNION ALL
    SELECT per.deal_id, 'no_decision_maker'::text FROM per WHERE NOT per.has_dm
  ), cleared AS (
    UPDATE public.deal_marks m SET cleared_at = now()
     WHERE m.organization_id = p_organization_id AND m.source = 'computed' AND m.cleared_at IS NULL
       AND NOT EXISTS (SELECT 1 FROM want w WHERE w.deal_id = m.deal_id AND w.mark = m.mark)
    RETURNING 1
  ), opened AS (
    INSERT INTO public.deal_marks (deal_id, organization_id, mark, contact_id, source)
    SELECT w.deal_id, p_organization_id, w.mark, NULL, 'computed'
      FROM want w
     WHERE NOT EXISTS (SELECT 1 FROM public.deal_marks m
                        WHERE m.deal_id = w.deal_id AND m.mark = w.mark AND m.contact_id IS NULL AND m.cleared_at IS NULL)
    ON CONFLICT DO NOTHING
    RETURNING 1
  )
  SELECT ((SELECT count(*) FROM cleared) + (SELECT count(*) FROM opened))::integer
$$;

-- A signal mark (I3): champion_left, person_left (a leadership_change signal naming a person on the deal) or
-- new_decision_maker (hire_executive, no person). Idempotent on (deal, mark, contact): an open row of the same key is
-- returned as it is. The two "left" marks need a person on the deal (a deal_people row, or the main person; a main person
-- with no row gets one, role other, so that left_at has a place) and set deal_people.left_at on this deal, so the person is
-- never followed again. Returns the mark's id.
CREATE OR REPLACE FUNCTION public.crm_add_deal_mark(
  p_organization_id text, p_deal_id uuid, p_mark text, p_contact_id uuid, p_source_signal_id text
) RETURNS uuid
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = public, pg_temp
AS $$
DECLARE
  v_deal public.deals;
  v_id uuid;
BEGIN
  IF p_mark IS NULL OR p_mark NOT IN ('champion_left', 'person_left', 'new_decision_maker') THEN
    RAISE EXCEPTION 'crm_add_deal_mark: only champion_left, person_left or new_decision_maker' USING ERRCODE = '22023',
      DETAIL = 'unknown_mark';
  END IF;
  SELECT * INTO v_deal FROM public.deals d WHERE d.id = p_deal_id AND d.organization_id = p_organization_id FOR UPDATE;
  IF v_deal.id IS NULL THEN
    RAISE EXCEPTION 'crm_add_deal_mark: no such deal in this workspace' USING ERRCODE = 'P0002', DETAIL = 'deal_not_found';
  END IF;
  IF p_mark IN ('champion_left', 'person_left') THEN
    IF p_contact_id IS NULL OR NOT (
         EXISTS (SELECT 1 FROM public.deal_people dp WHERE dp.deal_id = p_deal_id AND dp.contact_id = p_contact_id)
         OR p_contact_id = v_deal.primary_contact_id) THEN
      -- contract section 3: a signal naming no deal person adds no left mark
      RAISE EXCEPTION 'crm_add_deal_mark: a left mark needs a person on the deal' USING ERRCODE = '22023',
        DETAIL = 'contact_not_on_deal';
    END IF;
    INSERT INTO public.deal_people (deal_id, organization_id, contact_id, role, added_by, left_at)
    VALUES (p_deal_id, p_organization_id, p_contact_id, 'other', 'system', now())
    ON CONFLICT (deal_id, contact_id) DO UPDATE SET left_at = COALESCE(public.deal_people.left_at, EXCLUDED.left_at);
  ELSIF p_contact_id IS NOT NULL AND NOT EXISTS (
          SELECT 1 FROM public.contacts ct WHERE ct.id = p_contact_id AND ct.organization_id = p_organization_id) THEN
    RAISE EXCEPTION 'crm_add_deal_mark: no such person in this workspace' USING ERRCODE = '22023', DETAIL = 'contact_not_found';
  END IF;

  SELECT m.id INTO v_id FROM public.deal_marks m
   WHERE m.deal_id = p_deal_id AND m.mark = p_mark AND m.contact_id IS NOT DISTINCT FROM p_contact_id AND m.cleared_at IS NULL;
  IF v_id IS NOT NULL THEN
    RETURN v_id;
  END IF;
  INSERT INTO public.deal_marks (deal_id, organization_id, mark, contact_id, source, source_signal_id)
  VALUES (p_deal_id, p_organization_id, p_mark, p_contact_id, 'signal', NULLIF(btrim(p_source_signal_id), ''))
  RETURNING id INTO v_id;
  RETURN v_id;
END;
$$;

-- Clears one open mark by hand (any source). A computed mark that is still true opens again at the next refresh. The actor
-- must be a member (the app checks the right first). Returns true when a row was cleared.
CREATE OR REPLACE FUNCTION public.crm_clear_deal_mark(p_organization_id text, p_mark_id uuid, p_actor_user_id text)
RETURNS boolean
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = public, pg_temp
AS $$
BEGIN
  IF p_actor_user_id IS NOT NULL AND public.crm_member_or_null(p_organization_id, p_actor_user_id) IS NULL THEN
    RAISE EXCEPTION 'crm_clear_deal_mark: the actor is not a member' USING ERRCODE = '22023', DETAIL = 'actor_not_a_member';
  END IF;
  UPDATE public.deal_marks m SET cleared_at = now()
   WHERE m.id = p_mark_id AND m.organization_id = p_organization_id AND m.cleared_at IS NULL;
  RETURN FOUND;
END;
$$;

-- Coverage of up to 200 deals of the workspace (board card and deal, W-3), in the order asked, each once; ids of other
-- workspaces are left out. people = people on the deal (crm_deal_engagement), engaged = how many of them are engaged,
-- roles_covered = the roles of the engaged people in the rotation's role order, marks = the open marks, oldest first,
-- follow = the deal_follow_state row (followed, second, previous person, reason, pinned, changed_at, changed_by) or NULL,
-- two_at_once = the deal's switch.
CREATE OR REPLACE FUNCTION public.crm_deal_coverage(p_organization_id text, p_deal_ids uuid[])
RETURNS jsonb
LANGUAGE plpgsql
STABLE
SECURITY DEFINER
SET search_path = public, pg_temp
AS $$
DECLARE
  v_ids uuid[];
  v_out jsonb;
BEGIN
  IF COALESCE(cardinality(p_deal_ids), 0) > 200 THEN
    RAISE EXCEPTION 'crm_deal_coverage: at most 200 deals' USING ERRCODE = '22023', DETAIL = 'too_many_deals';
  END IF;
  SELECT COALESCE(array_agg(x.id ORDER BY x.n), '{}') INTO v_ids
    FROM (SELECT DISTINCT ON (u.id) u.id, u.n FROM unnest(COALESCE(p_deal_ids, '{}')) WITH ORDINALITY AS u(id, n)
            JOIN public.deals d ON d.id = u.id AND d.organization_id = p_organization_id
           ORDER BY u.id, u.n) x;
  WITH eng AS (
    SELECT * FROM public.crm_deal_engagement(p_organization_id, v_ids)
  )
  SELECT COALESCE(jsonb_agg(jsonb_build_object(
           'deal_id', i.id,
           'people', (SELECT count(DISTINCT e.contact_id) FROM eng e WHERE e.deal_id = i.id),
           'engaged', (SELECT count(DISTINCT e.contact_id) FROM eng e WHERE e.deal_id = i.id AND e.engaged),
           'roles_covered', COALESCE((SELECT jsonb_agg(r.role ORDER BY array_position(
                                         ARRAY['decision_maker', 'champion', 'influencer', 'user', 'other', 'blocker'], r.role))
                                        FROM (SELECT DISTINCT e.role FROM eng e WHERE e.deal_id = i.id AND e.engaged) r), '[]'::jsonb),
           'marks', COALESCE((SELECT jsonb_agg(jsonb_build_object('id', m.id, 'mark', m.mark, 'contact_id', m.contact_id,
                                                                  'created_at', m.created_at) ORDER BY m.created_at, m.id)
                                FROM public.deal_marks m WHERE m.deal_id = i.id AND m.cleared_at IS NULL), '[]'::jsonb),
           -- the follow state (NULL when the deal has no row): previous_contact_id names who went quiet or said no
           'follow', (SELECT jsonb_build_object('followed_contact_id', fs.followed_contact_id,
                                                'second_contact_id', fs.second_contact_id,
                                                'previous_contact_id', fs.previous_contact_id, 'reason', fs.reason,
                                                'pinned', fs.pinned, 'changed_at', fs.changed_at, 'changed_by', fs.changed_by)
                        FROM public.deal_follow_state fs WHERE fs.deal_id = i.id),
           'two_at_once', (SELECT d.two_at_once FROM public.deals d WHERE d.id = i.id))
         ORDER BY i.n), '[]'::jsonb)
    INTO v_out
    FROM unnest(v_ids) WITH ORDINALITY AS i(id, n);
  RETURN v_out;
END;
$$;

-- ------------------------------------------------------------
-- 6. Access: service role only on every function
-- ------------------------------------------------------------
DO $$
DECLARE
  v_fn text;
BEGIN
  FOREACH v_fn IN ARRAY ARRAY[
    'public.crm_set_followed(text, uuid, uuid, text)',
    'public.crm_set_two_at_once(text, uuid, boolean, text)',
    'public.crm_company_followups(text, uuid, integer)',
    'public.crm_deal_engagement(text, uuid[])',
    'public.crm_refresh_deal_marks(text)',
    'public.crm_add_deal_mark(text, uuid, text, uuid, text)',
    'public.crm_clear_deal_mark(text, uuid, text)',
    'public.crm_deal_coverage(text, uuid[])']
  LOOP
    EXECUTE format('REVOKE ALL ON FUNCTION %s FROM PUBLIC, anon, authenticated', v_fn);
    EXECUTE format('GRANT EXECUTE ON FUNCTION %s TO service_role', v_fn);
  END LOOP;
END;
$$;

COMMENT ON FUNCTION public.crm_set_followed(text, uuid, uuid, text) IS
  '533 (F4): pin the followed person of a deal (on the deal, no left_at); NULL clears the pin. Activity followed_changed.';
COMMENT ON FUNCTION public.crm_set_two_at_once(text, uuid, boolean, text) IS
  '533 (F1): turn two at once on or off on a deal. Activity two_at_once_changed.';
COMMENT ON FUNCTION public.crm_company_followups(text, uuid, integer) IS
  '533 (F1): nurture follow-up tasks at a company within 1 to 30 days, not cancelled: [{deal_id, contact_id, task_id, at}].';
COMMENT ON FUNCTION public.crm_deal_engagement(text, uuid[]) IS
  '533 (I3): the people of deals and whether each is engaged (inbound in 90 days, or a completed call or meeting).';
COMMENT ON FUNCTION public.crm_refresh_deal_marks(text) IS
  '533 (I3): set-based open and clear of single_threaded and no_decision_maker for a workspace; returns rows changed.';
COMMENT ON FUNCTION public.crm_add_deal_mark(text, uuid, text, uuid, text) IS
  '533 (I3): a signal mark (champion_left, person_left, new_decision_maker), idempotent; left marks set deal_people.left_at.';
COMMENT ON FUNCTION public.crm_clear_deal_mark(text, uuid, text) IS
  '533 (I3): clear one open mark by hand.';
COMMENT ON FUNCTION public.crm_deal_coverage(text, uuid[]) IS
  '533 (I3, F2): coverage of up to 200 deals: [{deal_id, people, engaged, roles_covered[], marks[], follow, two_at_once}].';
