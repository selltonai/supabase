-- Reverses 529: 526's crm_cancel_for_holder_change and crm_member_left (a task with neither a deal nor a company is not
-- matched). Roll back Modal and the app first only if they rely on it; they do not.
SET LOCAL lock_timeout = '10s';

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
    SELECT t.id, COALESCE(public.crm_member_or_null(p_organization_id, ho.user_id), pr.holder, d.owner_user_id) AS new_holder
      FROM public.tasks t
      LEFT JOIN public.deals d ON d.id = t.deal_id AND d.organization_id = p_organization_id
      JOIN pairs pr ON pr.contact_id = t.contact_id
                   AND pr.company_id = CASE WHEN t.deal_id IS NULL THEN t.company_id ELSE d.company_id END
      LEFT JOIN public.person_holders ho ON ho.task_only_id = t.id AND ho.organization_id = p_organization_id
     WHERE t.organization_id = p_organization_id AND t.assigned_to_user_id = p_user_id
       AND t.status::text IN ('pending', 'in_progress', 'in_review')),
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
