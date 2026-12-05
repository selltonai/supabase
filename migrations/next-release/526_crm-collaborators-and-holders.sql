-- ============================================================
-- Migration: 526_crm-collaborators-and-holders
-- Date:      2026-12-05
-- Purpose:   CRM deal owner, cut 2, lane DB-2 (CONTRACT_CRM_OWNER_CUT2_2026_12_05.md sections 1 and 2; plan A2, A6, C1 to C3,
--            D1 to D6). Collaborators and the holder of a person.
--              1. deal_collaborators and person_holders (one lasting holder per person at a company; one row per task for a
--                 give for that task only). Service role only.
--              2. Activity types collaborator_added, collaborator_removed, person_given, person_taken_back.
--              3. crm_holder_of, crm_holder_for_task, crm_add_collaborator, crm_remove_collaborator, crm_give_person,
--                 crm_take_person_back, crm_member_left, crm_deals_for_user, and their helpers. Each change writes a deal
--                 activity; notices are sent by Modal and the app (contract 6).
--              4. project_contact_to_crm_deal (504's body, one expression): the guard's "would have made X the owner" names
--                 the member by user_profiles.display_name of the workspace, else the email's local part
--                 (crm_member_display_name). 474 read first_name and last_name, which public."user" does not have; 504 used
--                 the whole email.
-- Projects:  selltonai-database/supabase (owner); selltonai-modal (M-2: tasks to crm_holder_for_task, recreate_for);
--            selltonai (W-2: rights, the deal list scope "mine and helping" from crm_deals_for_user, the give screens).
-- Contract:  Two tables, four activity types, new functions; one function replaced with the same signature.
-- Depends:   349, 459, 471 (pipeline_nurture_prefs), 486 (activity types), 501 (crm_member_or_null), 504, 228/247 (user_profiles).
-- Rollback:  rollback/526_crm-collaborators-and-holders.rollback.sql
-- ============================================================

SET LOCAL lock_timeout = '10s';

-- 1. Tables (contract 1).
CREATE TABLE IF NOT EXISTS public.deal_collaborators (
  deal_id         uuid NOT NULL REFERENCES public.deals(id) ON DELETE CASCADE,
  organization_id text NOT NULL REFERENCES public.organization(id) ON DELETE CASCADE,
  user_id         text NOT NULL REFERENCES public."user"(id) ON DELETE CASCADE,
  added_by        text,
  created_at      timestamptz NOT NULL DEFAULT now(),
  PRIMARY KEY (deal_id, user_id)
);
CREATE INDEX IF NOT EXISTS idx_deal_collaborators_org_user ON public.deal_collaborators (organization_id, user_id);
COMMENT ON TABLE public.deal_collaborators IS
  '526 (A2, D1 to D6): members who help on a deal besides its owner. crm_add_collaborator, crm_remove_collaborator.';

CREATE TABLE IF NOT EXISTS public.person_holders (
  id              uuid PRIMARY KEY DEFAULT gen_random_uuid(),
  organization_id text NOT NULL REFERENCES public.organization(id) ON DELETE CASCADE,
  company_id      uuid NOT NULL REFERENCES public.companies(id) ON DELETE CASCADE,
  contact_id      uuid NOT NULL REFERENCES public.contacts(id) ON DELETE CASCADE,
  user_id         text NOT NULL,
  given_by        text,
  task_only_id    uuid REFERENCES public.tasks(id) ON DELETE CASCADE,
  created_at      timestamptz NOT NULL DEFAULT now()
);
-- one lasting holder per person at a company; one row per task for a give for that task only
CREATE UNIQUE INDEX IF NOT EXISTS uq_person_holders_lasting
  ON public.person_holders (organization_id, company_id, contact_id) WHERE task_only_id IS NULL;
CREATE UNIQUE INDEX IF NOT EXISTS uq_person_holders_task ON public.person_holders (task_only_id) WHERE task_only_id IS NOT NULL;
CREATE INDEX IF NOT EXISTS idx_person_holders_org_user ON public.person_holders (organization_id, user_id);
COMMENT ON TABLE public.person_holders IS
  '526 (C1 to C3): who holds a person of a company. task_only_id NULL: the lasting holder; set: for that task only. crm_holder_of.';

REVOKE ALL ON TABLE public.deal_collaborators, public.person_holders FROM anon, authenticated;
GRANT ALL ON TABLE public.deal_collaborators, public.person_holders TO service_role;
ALTER TABLE public.deal_collaborators ENABLE ROW LEVEL SECURITY;
ALTER TABLE public.person_holders ENABLE ROW LEVEL SECURITY;

-- 2. Activity types: the list the deal_activities check holds now (484's on stage), and four more. Read from the
--    constraint so that no type of another migration is lost; the rollback takes the four out the same way.
DO $$
DECLARE
  v_types text[];
BEGIN
  SELECT array_agg(m.t ORDER BY m.n) INTO v_types
    FROM pg_constraint c, regexp_matches(pg_get_constraintdef(c.oid), '''([a-z_0-9]+)''', 'g') WITH ORDINALITY AS m(t, n)
   WHERE c.conrelid = 'public.deal_activities'::regclass AND c.conname = 'deal_activities_type_check';
  IF v_types IS NULL THEN
    RAISE EXCEPTION '526: deal_activities_type_check not found';
  END IF;
  SELECT v_types || array_agg(x.t ORDER BY x.n) INTO v_types
    FROM unnest(ARRAY['collaborator_added', 'collaborator_removed', 'person_given', 'person_taken_back']) WITH ORDINALITY AS x(t, n)
   WHERE NOT x.t = ANY (v_types);
  ALTER TABLE public.deal_activities DROP CONSTRAINT IF EXISTS deal_activities_type_check_v11_next;
  EXECUTE format('ALTER TABLE public.deal_activities ADD CONSTRAINT deal_activities_type_check_v11_next CHECK (activity_type IN (%s)) NOT VALID',
                 (SELECT string_agg(quote_literal(t), ', ' ORDER BY n) FROM unnest(v_types) WITH ORDINALITY AS u(t, n)));
  ALTER TABLE public.deal_activities VALIDATE CONSTRAINT deal_activities_type_check_v11_next;
  ALTER TABLE public.deal_activities DROP CONSTRAINT deal_activities_type_check;
  ALTER TABLE public.deal_activities RENAME CONSTRAINT deal_activities_type_check_v11_next TO deal_activities_type_check;
END;
$$;

-- 3. Helpers.
-- A member's name for words a person reads: user_profiles.display_name of this workspace, else the email's local part.
CREATE OR REPLACE FUNCTION public.crm_member_display_name(p_organization_id text, p_user_id text)
RETURNS text
LANGUAGE plpgsql
STABLE
SECURITY DEFINER
SET search_path = public, pg_temp
AS $$
DECLARE
  v_name text;
BEGIN
  BEGIN
    SELECT NULLIF(btrim(up.display_name), '') INTO v_name FROM public.user_profiles up
     WHERE up.user_id = p_user_id AND up.organization_id = p_organization_id
     ORDER BY NULLIF(btrim(up.display_name), '') NULLS LAST LIMIT 1;
  EXCEPTION WHEN undefined_table OR undefined_column THEN
    v_name := NULL;   -- a database without user_profiles.display_name: the email's local part; a name never fails the caller
  END;
  RETURN COALESCE(v_name,
    (SELECT NULLIF(btrim(split_part(u.email, '@', 1)), '') FROM public."user" u WHERE u.id = p_user_id));
END;
$$;

-- The pipeline's named sender (471, C59) of a deal, when a member.
CREATE OR REPLACE FUNCTION public.crm_named_sender_of(p_organization_id text, p_pipeline_id uuid)
RETURNS text
LANGUAGE sql
STABLE
SECURITY DEFINER
SET search_path = public, pg_temp
AS $$
  SELECT public.crm_member_or_null(p_organization_id, np.sender_user_id)
    FROM public.pipeline_nurture_prefs np
   WHERE np.pipeline_id = p_pipeline_id AND np.organization_id = p_organization_id AND np.sender_mode = 'named_user'
$$;

-- The company's open deal that holds the person (main person or a deal_people row); the newest last_activity_at counts.
CREATE OR REPLACE FUNCTION public.crm_person_open_deal(p_organization_id text, p_company_id uuid, p_contact_id uuid)
RETURNS public.deals
LANGUAGE sql
STABLE
SECURITY DEFINER
SET search_path = public, pg_temp
AS $$
  SELECT d.* FROM public.deals d
   WHERE d.organization_id = p_organization_id AND d.company_id = p_company_id AND d.closed_at IS NULL
     AND (d.primary_contact_id = p_contact_id
          OR EXISTS (SELECT 1 FROM public.deal_people dp WHERE dp.deal_id = d.id AND dp.contact_id = p_contact_id))
   ORDER BY d.last_activity_at DESC, d.created_at DESC, d.id
   LIMIT 1
$$;

-- 4. Who holds a person (contract 2). NULL when the person is on no open deal of the company.
CREATE OR REPLACE FUNCTION public.crm_holder_of(p_organization_id text, p_company_id uuid, p_contact_id uuid)
RETURNS text
LANGUAGE plpgsql
STABLE
SECURITY DEFINER
SET search_path = public, pg_temp
AS $$
DECLARE
  v_deal public.deals := public.crm_person_open_deal(p_organization_id, p_company_id, p_contact_id);
BEGIN
  IF v_deal.id IS NULL THEN
    RETURN NULL;
  END IF;
  RETURN COALESCE(
    (SELECT public.crm_member_or_null(p_organization_id, h.user_id) FROM public.person_holders h
      WHERE h.organization_id = p_organization_id AND h.company_id = p_company_id AND h.contact_id = p_contact_id
        AND h.task_only_id IS NULL),
    public.crm_named_sender_of(p_organization_id, v_deal.pipeline_id),
    v_deal.owner_user_id);
END;
$$;

CREATE OR REPLACE FUNCTION public.crm_holder_for_task(p_organization_id text, p_task_id uuid)
RETURNS text
LANGUAGE plpgsql
STABLE
SECURITY DEFINER
SET search_path = public, pg_temp
AS $$
DECLARE
  v_contact uuid;
  v_company uuid;
  v_only text;
BEGIN
  SELECT t.contact_id, COALESCE(d.company_id, t.company_id) INTO v_contact, v_company
    FROM public.tasks t LEFT JOIN public.deals d ON d.id = t.deal_id AND d.organization_id = p_organization_id
   WHERE t.id = p_task_id AND t.organization_id = p_organization_id;
  IF NOT FOUND THEN
    RETURN NULL;
  END IF;
  SELECT public.crm_member_or_null(p_organization_id, h.user_id) INTO v_only FROM public.person_holders h
   WHERE h.task_only_id = p_task_id AND h.organization_id = p_organization_id;
  IF v_only IS NOT NULL THEN
    RETURN v_only;
  END IF;
  IF v_contact IS NULL OR v_company IS NULL THEN
    RETURN NULL;
  END IF;
  RETURN public.crm_holder_of(p_organization_id, v_company, v_contact);
END;
$$;

-- 5. Cancel a member's open tasks about people of a company, each marked for the person's new holder (contract 2).
--    Open = pending, in_progress, in_review ('scheduled' is a send already queued and is left alone). Tasks of a deal of
--    that company, or of no deal and that company.
CREATE OR REPLACE FUNCTION public.crm_cancel_for_holder_change(
  p_organization_id text, p_company_id uuid, p_user_id text, p_contact_ids uuid[], p_only_task uuid DEFAULT NULL
) RETURNS uuid[]
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = public, pg_temp
AS $$
DECLARE
  v_ids uuid[] := '{}';
  r record;
  v_for text;
BEGIN
  FOR r IN
    SELECT t.id, t.contact_id, d.owner_user_id AS deal_owner
      FROM public.tasks t LEFT JOIN public.deals d ON d.id = t.deal_id AND d.organization_id = p_organization_id
     WHERE t.organization_id = p_organization_id AND t.assigned_to_user_id = p_user_id
       AND t.contact_id = ANY (COALESCE(p_contact_ids, '{}'))
       AND t.status::text IN ('pending', 'in_progress', 'in_review')
       AND (d.company_id = p_company_id OR (t.deal_id IS NULL AND t.company_id = p_company_id))
       AND (p_only_task IS NULL OR t.id = p_only_task)
     FOR UPDATE OF t
  LOOP
    v_for := COALESCE(public.crm_holder_for_task(p_organization_id, r.id), r.deal_owner);
    UPDATE public.tasks t
       SET status = 'cancelled', updated_at = now(),
           metadata = COALESCE(t.metadata, '{}'::jsonb)
                      || jsonb_build_object('cancel_reason', 'holder_changed', 'recreate_for', v_for)
     WHERE t.id = r.id;
    v_ids := v_ids || r.id;
  END LOOP;
  RETURN v_ids;
END;
$$;

CREATE OR REPLACE FUNCTION public.crm_holder_activity(
  p_deal_id uuid, p_organization_id text, p_type text, p_actor_user_id text, p_contact_id uuid, p_title text, p_meta jsonb
) RETURNS void
LANGUAGE sql
SECURITY DEFINER
SET search_path = public, pg_temp
AS $$
  INSERT INTO public.deal_activities (deal_id, organization_id, activity_type, actor, actor_user_id, contact_id, title, metadata,
                                      bumps_last_activity)
  VALUES (p_deal_id, p_organization_id, p_type, CASE WHEN p_actor_user_id IS NULL THEN 'system' ELSE 'user' END,
          p_actor_user_id,
          (SELECT p_contact_id WHERE p_contact_id IS NOT NULL AND EXISTS (
             SELECT 1 FROM public.company_contacts cc JOIN public.deals d ON d.id = p_deal_id
              WHERE cc.organization_id = p_organization_id AND cc.company_id = d.company_id AND cc.contact_id = p_contact_id)),
          p_title, COALESCE(p_meta, '{}'::jsonb), false)
$$;

-- 6. Collaborators (contract 2). The functions re-check membership; the app checks rights first.
CREATE OR REPLACE FUNCTION public.crm_add_collaborator(
  p_organization_id text, p_deal_id uuid, p_user_id text, p_actor_user_id text
) RETURNS boolean
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = public, pg_temp
AS $$
DECLARE
  v_deal public.deals;
  v_user text := public.crm_member_or_null(p_organization_id, p_user_id);
  v_new boolean;
BEGIN
  SELECT * INTO v_deal FROM public.deals d WHERE d.id = p_deal_id AND d.organization_id = p_organization_id;
  IF v_deal.id IS NULL THEN
    RAISE EXCEPTION 'crm_add_collaborator: no such deal in this workspace' USING ERRCODE = 'P0002', DETAIL = 'deal_not_found';
  END IF;
  IF v_user IS NULL THEN
    RAISE EXCEPTION 'crm_add_collaborator: not a member' USING ERRCODE = '22023', DETAIL = 'not_a_member';
  END IF;
  IF p_actor_user_id IS NOT NULL AND public.crm_member_or_null(p_organization_id, p_actor_user_id) IS NULL THEN
    RAISE EXCEPTION 'crm_add_collaborator: the actor is not a member' USING ERRCODE = '22023', DETAIL = 'actor_not_a_member';
  END IF;
  IF v_deal.owner_user_id = v_user THEN
    RETURN false;   -- the owner is no collaborator of their own deal
  END IF;
  INSERT INTO public.deal_collaborators (deal_id, organization_id, user_id, added_by)
  VALUES (p_deal_id, p_organization_id, v_user, p_actor_user_id)
  ON CONFLICT (deal_id, user_id) DO NOTHING
  RETURNING true INTO v_new;
  IF v_new THEN
    PERFORM public.crm_holder_activity(p_deal_id, p_organization_id, 'collaborator_added', p_actor_user_id, NULL,
      'Collaborator added', jsonb_build_object('user_id', v_user));
  END IF;
  RETURN COALESCE(v_new, false);
END;
$$;

-- A remove for one deal; p_leaving: the user leaves the workspace (no "still on another deal" exception).
CREATE OR REPLACE FUNCTION public.crm_remove_collaborator_one(
  p_organization_id text, p_deal public.deals, p_user_id text, p_actor_user_id text, p_leaving boolean
) RETURNS jsonb
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = public, pg_temp
AS $$
DECLARE
  v_gone boolean;
  v_people uuid[] := '{}';
  v_cancelled uuid[] := '{}';
BEGIN
  DELETE FROM public.deal_collaborators c WHERE c.deal_id = p_deal.id AND c.user_id = p_user_id RETURNING true INTO v_gone;
  IF v_gone THEN
    PERFORM public.crm_holder_activity(p_deal.id, p_organization_id, 'collaborator_removed', p_actor_user_id, NULL,
      'Collaborator removed', jsonb_build_object('user_id', p_user_id));
  END IF;
  -- the user's people at this company go back, unless the user is still on another open deal there
  IF p_leaving OR NOT EXISTS (
       SELECT 1 FROM public.deals d
        WHERE d.organization_id = p_organization_id AND d.company_id = p_deal.company_id AND d.closed_at IS NULL
          AND d.id <> p_deal.id
          AND (d.owner_user_id = p_user_id
               OR EXISTS (SELECT 1 FROM public.deal_collaborators c WHERE c.deal_id = d.id AND c.user_id = p_user_id))) THEN
    WITH gone AS (
      DELETE FROM public.person_holders h
       WHERE h.organization_id = p_organization_id AND h.company_id = p_deal.company_id AND h.user_id = p_user_id
      RETURNING h.contact_id)
    SELECT COALESCE(array_agg(DISTINCT gone.contact_id), '{}') INTO v_people FROM gone;
    v_cancelled := public.crm_cancel_for_holder_change(p_organization_id, p_deal.company_id, p_user_id, v_people);
  END IF;
  RETURN jsonb_build_object('cancelled_task_ids', to_jsonb(v_cancelled), 'people', to_jsonb(v_people));
END;
$$;

CREATE OR REPLACE FUNCTION public.crm_remove_collaborator(
  p_organization_id text, p_deal_id uuid, p_user_id text, p_actor_user_id text
) RETURNS jsonb
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = public, pg_temp
AS $$
DECLARE
  v_deal public.deals;
BEGIN
  SELECT * INTO v_deal FROM public.deals d WHERE d.id = p_deal_id AND d.organization_id = p_organization_id FOR UPDATE;
  IF v_deal.id IS NULL THEN
    RAISE EXCEPTION 'crm_remove_collaborator: no such deal in this workspace' USING ERRCODE = 'P0002', DETAIL = 'deal_not_found';
  END IF;
  IF p_actor_user_id IS NOT NULL AND public.crm_member_or_null(p_organization_id, p_actor_user_id) IS NULL THEN
    RAISE EXCEPTION 'crm_remove_collaborator: the actor is not a member' USING ERRCODE = '22023', DETAIL = 'actor_not_a_member';
  END IF;
  RETURN public.crm_remove_collaborator_one(p_organization_id, v_deal, p_user_id, p_actor_user_id, false);
END;
$$;

-- 7. Give and take back (contract 2).
CREATE OR REPLACE FUNCTION public.crm_give_person(
  p_organization_id text, p_company_id uuid, p_contact_id uuid, p_user_id text, p_actor_user_id text, p_task_id uuid DEFAULT NULL
) RETURNS jsonb
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = public, pg_temp
AS $$
DECLARE
  v_user text := public.crm_member_or_null(p_organization_id, p_user_id);
  v_deal public.deals := public.crm_person_open_deal(p_organization_id, p_company_id, p_contact_id);
  v_old text;
  v_cancelled uuid[] := '{}';
  v_added uuid[] := '{}';
  d record;
BEGIN
  IF v_deal.id IS NULL THEN
    RAISE EXCEPTION 'crm_give_person: the person is on no open deal of this company in this workspace'
      USING ERRCODE = 'P0002', DETAIL = 'person_not_on_open_deal';
  END IF;
  IF v_user IS NULL THEN
    RAISE EXCEPTION 'crm_give_person: not a member' USING ERRCODE = '22023', DETAIL = 'not_a_member';
  END IF;
  IF p_actor_user_id IS NOT NULL AND public.crm_member_or_null(p_organization_id, p_actor_user_id) IS NULL THEN
    RAISE EXCEPTION 'crm_give_person: the actor is not a member' USING ERRCODE = '22023', DETAIL = 'actor_not_a_member';
  END IF;
  -- one give at a time per person
  PERFORM pg_advisory_xact_lock(hashtext('crm_person_holder:' || p_organization_id || ':' || p_company_id || ':' || p_contact_id));

  IF p_task_id IS NOT NULL THEN
    IF NOT EXISTS (SELECT 1 FROM public.tasks t WHERE t.id = p_task_id AND t.organization_id = p_organization_id
                     AND t.contact_id = p_contact_id) THEN
      RAISE EXCEPTION 'crm_give_person: the task is not about this person' USING ERRCODE = '22023', DETAIL = 'task_not_about_person';
    END IF;
    v_old := public.crm_holder_for_task(p_organization_id, p_task_id);
    INSERT INTO public.person_holders (organization_id, company_id, contact_id, user_id, given_by, task_only_id)
    VALUES (p_organization_id, p_company_id, p_contact_id, v_user, p_actor_user_id, p_task_id)
    ON CONFLICT (task_only_id) WHERE task_only_id IS NOT NULL
      DO UPDATE SET user_id = EXCLUDED.user_id, given_by = EXCLUDED.given_by, created_at = now();
    IF v_old IS DISTINCT FROM v_user THEN
      v_cancelled := public.crm_cancel_for_holder_change(p_organization_id, p_company_id,
        (SELECT t.assigned_to_user_id FROM public.tasks t WHERE t.id = p_task_id), ARRAY[p_contact_id], p_task_id);
    END IF;
  ELSE
    v_old := public.crm_holder_of(p_organization_id, p_company_id, p_contact_id);
    INSERT INTO public.person_holders (organization_id, company_id, contact_id, user_id, given_by)
    VALUES (p_organization_id, p_company_id, p_contact_id, v_user, p_actor_user_id)
    ON CONFLICT (organization_id, company_id, contact_id) WHERE task_only_id IS NULL
      DO UPDATE SET user_id = EXCLUDED.user_id, given_by = EXCLUDED.given_by, created_at = now();
    IF v_old IS NOT NULL AND v_old IS DISTINCT FROM v_user THEN
      v_cancelled := public.crm_cancel_for_holder_change(p_organization_id, p_company_id, v_old, ARRAY[p_contact_id]);
    END IF;
  END IF;

  -- A2: the receiver helps on every open deal at the company that holds the person; each such deal tells it
  FOR d IN
    SELECT x.id, x.owner_user_id FROM public.deals x
     WHERE x.organization_id = p_organization_id AND x.company_id = p_company_id AND x.closed_at IS NULL
       AND (x.primary_contact_id = p_contact_id
            OR EXISTS (SELECT 1 FROM public.deal_people dp WHERE dp.deal_id = x.id AND dp.contact_id = p_contact_id))
     ORDER BY x.created_at, x.id
  LOOP
    IF d.owner_user_id IS DISTINCT FROM v_user AND public.crm_add_collaborator(p_organization_id, d.id, v_user, p_actor_user_id) THEN
      v_added := v_added || d.id;
    END IF;
    PERFORM public.crm_holder_activity(d.id, p_organization_id, 'person_given', p_actor_user_id, p_contact_id, 'Person given',
      jsonb_strip_nulls(jsonb_build_object('user_id', v_user, 'from_user_id', v_old, 'task_id', p_task_id)));
  END LOOP;
  RETURN jsonb_build_object('cancelled_task_ids', to_jsonb(v_cancelled), 'people', jsonb_build_array(p_contact_id),
                            'added_to_deals', to_jsonb(v_added), 'holder', v_user);
END;
$$;

CREATE OR REPLACE FUNCTION public.crm_take_person_back(
  p_organization_id text, p_company_id uuid, p_contact_id uuid, p_actor_user_id text
) RETURNS jsonb
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = public, pg_temp
AS $$
DECLARE
  v_old text;
  v_cancelled uuid[] := '{}';
  d record;
BEGIN
  IF NOT EXISTS (SELECT 1 FROM public.companies c WHERE c.id = p_company_id AND c.organization_id = p_organization_id) THEN
    RAISE EXCEPTION 'crm_take_person_back: no such company in this workspace' USING ERRCODE = 'P0002', DETAIL = 'company_not_found';
  END IF;
  IF p_actor_user_id IS NOT NULL AND public.crm_member_or_null(p_organization_id, p_actor_user_id) IS NULL THEN
    RAISE EXCEPTION 'crm_take_person_back: the actor is not a member' USING ERRCODE = '22023', DETAIL = 'actor_not_a_member';
  END IF;
  PERFORM pg_advisory_xact_lock(hashtext('crm_person_holder:' || p_organization_id || ':' || p_company_id || ':' || p_contact_id));
  DELETE FROM public.person_holders h
   WHERE h.organization_id = p_organization_id AND h.company_id = p_company_id AND h.contact_id = p_contact_id
     AND h.task_only_id IS NULL
  RETURNING h.user_id INTO v_old;
  IF v_old IS NOT NULL THEN
    v_cancelled := public.crm_cancel_for_holder_change(p_organization_id, p_company_id, v_old, ARRAY[p_contact_id]);
    FOR d IN
      SELECT x.id FROM public.deals x
       WHERE x.organization_id = p_organization_id AND x.company_id = p_company_id AND x.closed_at IS NULL
         AND (x.primary_contact_id = p_contact_id
              OR EXISTS (SELECT 1 FROM public.deal_people dp WHERE dp.deal_id = x.id AND dp.contact_id = p_contact_id))
    LOOP
      PERFORM public.crm_holder_activity(d.id, p_organization_id, 'person_taken_back', p_actor_user_id, p_contact_id,
        'Person taken back', jsonb_build_object('from_user_id', v_old));
    END LOOP;
  END IF;
  RETURN jsonb_build_object('cancelled_task_ids', to_jsonb(v_cancelled),
                            'people', CASE WHEN v_old IS NULL THEN '[]'::jsonb ELSE jsonb_build_array(p_contact_id) END,
                            'holder', public.crm_holder_of(p_organization_id, p_company_id, p_contact_id));
END;
$$;

-- 8. A member leaves (D5): every deal of the workspace as a remove, summed; all their holder rows go.
CREATE OR REPLACE FUNCTION public.crm_member_left(p_organization_id text, p_user_id text)
RETURNS jsonb
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = public, pg_temp
AS $$
DECLARE
  d public.deals;
  v_one jsonb;
  v_cancelled uuid[] := '{}';
  v_people uuid[] := '{}';
  c record;
BEGIN
  IF NOT EXISTS (SELECT 1 FROM public.organization o WHERE o.id = p_organization_id) THEN
    RAISE EXCEPTION 'crm_member_left: no such workspace' USING ERRCODE = 'P0002', DETAIL = 'workspace_not_found';
  END IF;
  FOR d IN
    SELECT x.* FROM public.deals x
     WHERE x.organization_id = p_organization_id
       AND EXISTS (SELECT 1 FROM public.deal_collaborators cl WHERE cl.deal_id = x.id AND cl.user_id = p_user_id)
     ORDER BY x.id FOR UPDATE
  LOOP
    v_one := public.crm_remove_collaborator_one(p_organization_id, d, p_user_id, NULL, true);
    v_cancelled := v_cancelled || ARRAY(SELECT jsonb_array_elements_text(v_one->'cancelled_task_ids')::uuid);
    v_people := v_people || ARRAY(SELECT jsonb_array_elements_text(v_one->'people')::uuid);
  END LOOP;
  -- holder rows at companies where the user helped on no deal
  FOR c IN
    SELECT h.company_id, array_agg(DISTINCT h.contact_id) AS people FROM public.person_holders h
     WHERE h.organization_id = p_organization_id AND h.user_id = p_user_id GROUP BY h.company_id
  LOOP
    DELETE FROM public.person_holders h WHERE h.organization_id = p_organization_id AND h.user_id = p_user_id
       AND h.company_id = c.company_id;
    v_cancelled := v_cancelled || public.crm_cancel_for_holder_change(p_organization_id, c.company_id, p_user_id, c.people);
    v_people := v_people || c.people;
  END LOOP;
  RETURN jsonb_build_object('cancelled_task_ids', COALESCE((SELECT jsonb_agg(DISTINCT x) FROM unnest(v_cancelled) x), '[]'::jsonb),
                            'people', COALESCE((SELECT jsonb_agg(DISTINCT x) FROM unnest(v_people) x), '[]'::jsonb));
END;
$$;

-- 9. The deals a user may open (contract 3, A6): owned, helped on, or sent for as the pipeline's named sender.
CREATE OR REPLACE FUNCTION public.crm_deals_for_user(p_organization_id text, p_user_id text)
RETURNS SETOF uuid
LANGUAGE sql
STABLE
SECURITY DEFINER
SET search_path = public, pg_temp
AS $$
  SELECT d.id FROM public.deals d WHERE d.organization_id = p_organization_id AND d.owner_user_id = p_user_id
  UNION
  SELECT c.deal_id FROM public.deal_collaborators c WHERE c.organization_id = p_organization_id AND c.user_id = p_user_id
  UNION
  SELECT d.id FROM public.deals d
    JOIN public.pipeline_nurture_prefs np ON np.pipeline_id = d.pipeline_id AND np.organization_id = p_organization_id
   WHERE d.organization_id = p_organization_id AND np.sender_mode = 'named_user' AND np.sender_user_id = p_user_id
$$;

-- 10. The guard's owner name (504's body; the one expression marked 526).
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
        public.crm_member_display_name(v_deal.organization_id, v_new_owner)));   -- 526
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

REVOKE ALL ON FUNCTION public.crm_member_display_name(text, text) FROM PUBLIC, anon, authenticated;
GRANT EXECUTE ON FUNCTION public.crm_member_display_name(text, text) TO service_role;
REVOKE ALL ON FUNCTION public.crm_named_sender_of(text, uuid) FROM PUBLIC, anon, authenticated;
GRANT EXECUTE ON FUNCTION public.crm_named_sender_of(text, uuid) TO service_role;
REVOKE ALL ON FUNCTION public.crm_person_open_deal(text, uuid, uuid) FROM PUBLIC, anon, authenticated;
GRANT EXECUTE ON FUNCTION public.crm_person_open_deal(text, uuid, uuid) TO service_role;
REVOKE ALL ON FUNCTION public.crm_holder_of(text, uuid, uuid) FROM PUBLIC, anon, authenticated;
GRANT EXECUTE ON FUNCTION public.crm_holder_of(text, uuid, uuid) TO service_role;
REVOKE ALL ON FUNCTION public.crm_holder_for_task(text, uuid) FROM PUBLIC, anon, authenticated;
GRANT EXECUTE ON FUNCTION public.crm_holder_for_task(text, uuid) TO service_role;
REVOKE ALL ON FUNCTION public.crm_cancel_for_holder_change(text, uuid, text, uuid[], uuid) FROM PUBLIC, anon, authenticated;
GRANT EXECUTE ON FUNCTION public.crm_cancel_for_holder_change(text, uuid, text, uuid[], uuid) TO service_role;
REVOKE ALL ON FUNCTION public.crm_holder_activity(uuid, text, text, text, uuid, text, jsonb) FROM PUBLIC, anon, authenticated;
GRANT EXECUTE ON FUNCTION public.crm_holder_activity(uuid, text, text, text, uuid, text, jsonb) TO service_role;
REVOKE ALL ON FUNCTION public.crm_add_collaborator(text, uuid, text, text) FROM PUBLIC, anon, authenticated;
GRANT EXECUTE ON FUNCTION public.crm_add_collaborator(text, uuid, text, text) TO service_role;
REVOKE ALL ON FUNCTION public.crm_remove_collaborator_one(text, public.deals, text, text, boolean) FROM PUBLIC, anon, authenticated;
GRANT EXECUTE ON FUNCTION public.crm_remove_collaborator_one(text, public.deals, text, text, boolean) TO service_role;
REVOKE ALL ON FUNCTION public.crm_remove_collaborator(text, uuid, text, text) FROM PUBLIC, anon, authenticated;
GRANT EXECUTE ON FUNCTION public.crm_remove_collaborator(text, uuid, text, text) TO service_role;
REVOKE ALL ON FUNCTION public.crm_give_person(text, uuid, uuid, text, text, uuid) FROM PUBLIC, anon, authenticated;
GRANT EXECUTE ON FUNCTION public.crm_give_person(text, uuid, uuid, text, text, uuid) TO service_role;
REVOKE ALL ON FUNCTION public.crm_take_person_back(text, uuid, uuid, text) FROM PUBLIC, anon, authenticated;
GRANT EXECUTE ON FUNCTION public.crm_take_person_back(text, uuid, uuid, text) TO service_role;
REVOKE ALL ON FUNCTION public.crm_member_left(text, text) FROM PUBLIC, anon, authenticated;
GRANT EXECUTE ON FUNCTION public.crm_member_left(text, text) TO service_role;
REVOKE ALL ON FUNCTION public.crm_deals_for_user(text, text) FROM PUBLIC, anon, authenticated;
GRANT EXECUTE ON FUNCTION public.crm_deals_for_user(text, text) TO service_role;
REVOKE ALL ON FUNCTION public.project_contact_to_crm_deal(uuid) FROM PUBLIC, anon, authenticated;
GRANT EXECUTE ON FUNCTION public.project_contact_to_crm_deal(uuid) TO service_role;
