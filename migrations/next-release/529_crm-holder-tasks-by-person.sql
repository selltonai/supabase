-- ============================================================
-- Migration: 529_crm-holder-tasks-by-person
-- Date:      2026-12-06
-- Purpose:   CRM deal owner, cut 2, stage QA finding Q17. A member's open task about a person that names neither a deal nor
--            a company (a LinkedIn reply task) was not cancelled when the member's hold on that person ended, so it stayed
--            with them. Contract cut 2 section 2: remove, give, take back and leave cancel the user's open tasks "about those
--            people".
--              1. crm_cancel_for_holder_change (526), used by crm_remove_collaborator, crm_give_person and
--                 crm_take_person_back: such a task matches through tasks.contact_id and the person's company link
--                 (company_contacts); its recreate_for falls back to crm_holder_of for the person at that company.
--              2. crm_member_left (526): the same rule in its set-based cancel; one row per task.
--            A task about the person at ANOTHER company's deal is still left alone. Task metadata carries no contact id that
--            Sellton writes, so only tasks.contact_id is read. Same signatures; the changes are marked "529".
-- Projects:  selltonai-database/supabase (owner); selltonai-modal recreates the cancelled tasks as before.
-- Contract:  CONTRACT_CRM_OWNER_CUT2_2026_12_05.md section 2. No new object.
-- Depends:   526.
-- Rollback:  rollback/529_crm-holder-tasks-by-person.rollback.sql (526's bodies)
-- ============================================================

SET LOCAL lock_timeout = '10s';

-- 529 (QA Q17): a task belongs to the person through tasks.contact_id. Its company is the company of its deal; with no deal,
-- its own company; with neither (a LinkedIn reply task carries only the person), every company the person is linked to
-- (company_contacts), so such a task is cancelled with the person wherever it was created.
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
       AND (d.company_id = p_company_id
            OR (t.deal_id IS NULL AND t.company_id = p_company_id)
            -- 529 (Q17): a task with neither a deal nor a company, about a person of this company
            OR (t.deal_id IS NULL AND t.company_id IS NULL AND EXISTS (
                  SELECT 1 FROM public.company_contacts cc
                   WHERE cc.organization_id = p_organization_id AND cc.company_id = p_company_id AND cc.contact_id = t.contact_id)))
       AND (p_only_task IS NULL OR t.id = p_only_task)
     FOR UPDATE OF t
  LOOP
    -- 529: a task with no deal and no company has no holder of its own; the person's holder at this company counts
    v_for := COALESCE(public.crm_holder_for_task(p_organization_id, r.id),
                      public.crm_holder_of(p_organization_id, p_company_id, r.contact_id), r.deal_owner);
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

CREATE OR REPLACE FUNCTION public.crm_member_left(p_organization_id text, p_user_id text)
RETURNS jsonb
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = public, pg_temp
AS $$
-- Set-based (a member may help on thousands of deals): one delete of the collaborations with their activities, one delete
-- of the holder rows, one cancel of the tasks about those people with recreate_for in the same statement. The same result
-- as a remove on every deal the member helps on, plus every holder row of the member.
DECLARE
  v_companies uuid[];
  v_contacts uuid[];
  v_cancelled uuid[];
  v_conns uuid[];
BEGIN
  IF NOT EXISTS (SELECT 1 FROM public.organization o WHERE o.id = p_organization_id) THEN
    RAISE EXCEPTION 'crm_member_left: no such workspace' USING ERRCODE = 'P0002', DETAIL = 'workspace_not_found';
  END IF;

  -- 1. the collaborations, each told on its deal
  WITH gone AS (
    DELETE FROM public.deal_collaborators cl
     USING public.deals d
     WHERE cl.deal_id = d.id AND d.organization_id = p_organization_id AND cl.user_id = p_user_id
    RETURNING cl.deal_id)
  INSERT INTO public.deal_activities (deal_id, organization_id, activity_type, actor, actor_user_id, contact_id, title, metadata,
                                      bumps_last_activity)
  SELECT g.deal_id, p_organization_id, 'collaborator_removed', 'system', NULL, NULL, 'Collaborator removed',
         jsonb_build_object('user_id', p_user_id), false
    FROM gone g;

  -- 2. every holder row of the member (lasting and for one task); the pairs of company and person it held
  WITH gone AS (
    DELETE FROM public.person_holders h
     WHERE h.organization_id = p_organization_id AND h.user_id = p_user_id
    RETURNING h.company_id, h.contact_id),
  pairs AS (SELECT DISTINCT g.company_id, g.contact_id FROM gone g)
  SELECT COALESCE(array_agg(pairs.company_id), '{}'), COALESCE(array_agg(pairs.contact_id), '{}')
    INTO v_companies, v_contacts FROM pairs;

  -- 3. the member's open tasks about those people, cancelled for the person's holder now (computed once per person, after
  --    the delete above): a task-only holder of that task, else crm_holder_of, else the task's deal owner
  WITH pairs AS MATERIALIZED (   -- once per person, never per task
    SELECT u.company_id, u.contact_id, public.crm_holder_of(p_organization_id, u.company_id, u.contact_id) AS holder
      FROM unnest(v_companies, v_contacts) AS u(company_id, contact_id)),
  due AS (
    -- one row per task (a task with no deal and no company can match the person at two companies)
    SELECT DISTINCT ON (t.id) t.id,
           COALESCE(public.crm_member_or_null(p_organization_id, ho.user_id), pr.holder, d.owner_user_id) AS new_holder
      FROM public.tasks t
      LEFT JOIN public.deals d ON d.id = t.deal_id AND d.organization_id = p_organization_id
      JOIN pairs pr ON pr.contact_id = t.contact_id
                   AND (pr.company_id = d.company_id
                        OR (t.deal_id IS NULL AND t.company_id = pr.company_id)
                        -- 529 (Q17): a task with neither a deal nor a company, about a person of that company
                        OR (t.deal_id IS NULL AND t.company_id IS NULL AND EXISTS (
                              SELECT 1 FROM public.company_contacts cc
                               WHERE cc.organization_id = p_organization_id AND cc.company_id = pr.company_id
                                 AND cc.contact_id = t.contact_id)))
      LEFT JOIN public.person_holders ho ON ho.task_only_id = t.id AND ho.organization_id = p_organization_id
     WHERE t.organization_id = p_organization_id AND t.assigned_to_user_id = p_user_id
       AND t.status::text IN ('pending', 'in_progress', 'in_review')
     ORDER BY t.id, pr.company_id),
  done AS (
    UPDATE public.tasks t
       SET status = 'cancelled', updated_at = now(),
           metadata = COALESCE(t.metadata, '{}'::jsonb)
                      || jsonb_build_object('cancel_reason', 'holder_changed', 'recreate_for', due.new_holder)
      FROM due
     WHERE t.id = due.id
    RETURNING t.id)
  SELECT COALESCE(array_agg(done.id), '{}') INTO v_cancelled FROM done;

  -- 4. R1: the user is nobody's default owner any more; the connections cleared are returned (Modal tells the admins)
  WITH cleared AS (
    UPDATE public.crm_connections cn SET default_owner_user_id = NULL, updated_at = now()
     WHERE cn.organization_id = p_organization_id AND cn.default_owner_user_id = p_user_id
    RETURNING cn.id)
  SELECT COALESCE(array_agg(cleared.id ORDER BY cleared.id), '{}') INTO v_conns FROM cleared;
  UPDATE public.crm_imports i SET default_owner_user_id = NULL, updated_at = now()
   WHERE i.organization_id = p_organization_id AND i.default_owner_user_id = p_user_id AND i.status IN ('waiting', 'running');

  RETURN jsonb_build_object('cancelled_task_ids', COALESCE((SELECT jsonb_agg(DISTINCT x) FROM unnest(v_cancelled) x), '[]'::jsonb),
                            'people', COALESCE((SELECT jsonb_agg(DISTINCT x) FROM unnest(v_contacts) x), '[]'::jsonb),
                            'cleared_connection_ids', to_jsonb(v_conns));
END;
$$;

REVOKE ALL ON FUNCTION public.crm_cancel_for_holder_change(text, uuid, text, uuid[], uuid) FROM PUBLIC, anon, authenticated;
GRANT EXECUTE ON FUNCTION public.crm_cancel_for_holder_change(text, uuid, text, uuid[], uuid) TO service_role;
REVOKE ALL ON FUNCTION public.crm_member_left(text, text) FROM PUBLIC, anon, authenticated;
GRANT EXECUTE ON FUNCTION public.crm_member_left(text, text) TO service_role;
