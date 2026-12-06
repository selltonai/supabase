\set ON_ERROR_STOP on

-- 529 (CRM deal owner, cut 2, stage QA Q17): a member's open task about a person that names neither a deal nor a company
-- (a LinkedIn reply task) is cancelled with recreate_for when the member's hold on that person ends: by remove, give, take
-- back and leaving. A disposable database only; everything rolls back.
BEGIN;
SET LOCAL TIME ZONE 'UTC';

INSERT INTO public.organization (id, name) VALUES ('org_q17', 'Q17');
INSERT INTO public."user" (id, email) VALUES ('q17_ada', 'ada@example.com'), ('q17_cy', 'cy@example.com'), ('q17_dan', 'dan@example.com');
INSERT INTO public.user_organizations (user_id, organization_id, role) VALUES
  ('q17_ada', 'org_q17', 'org:admin'), ('q17_cy', 'org_q17', 'org:member'), ('q17_dan', 'org_q17', 'org:member');

CREATE FUNCTION pg_temp.is(p_ok BOOLEAN, p_what TEXT) RETURNS VOID LANGUAGE plpgsql AS $$
BEGIN
  IF p_ok IS NOT TRUE THEN RAISE EXCEPTION 'failed: %', p_what; END IF;
END;
$$;
-- a reply task as the LinkedIn reply path writes it: the person only, no deal, no company
CREATE FUNCTION pg_temp.reply_task(p_contact uuid, p_user text) RETURNS uuid LANGUAGE sql AS $$
  INSERT INTO public.tasks (organization_id, title, status, contact_id, assigned_to_user_id, task_type)
  VALUES ('org_q17', 'Reply to Peter', 'pending', p_contact, p_user, 'review_reply') RETURNING id
$$;
CREATE FUNCTION pg_temp.cancelled_for(p_task uuid) RETURNS text LANGUAGE sql AS $$
  SELECT CASE WHEN t.status::text = 'cancelled' AND t.metadata->>'cancel_reason' = 'holder_changed' THEN t.metadata->>'recreate_for' END
    FROM public.tasks t WHERE t.id = p_task
$$;

DO $$
DECLARE
  a TEXT := 'org_q17';
  co UUID; co2 UUID; pipe UUID; peter UUID; d UUID; d2 UUID; t1 UUID; t2 UUID; t3 UUID; t_other UUID; r JSONB;
BEGIN
  pipe := public.ensure_crm_default_pipeline(a);
  INSERT INTO public.companies (organization_id, name) VALUES (a, 'Q17 GmbH') RETURNING id INTO co;
  INSERT INTO public.companies (organization_id, name) VALUES (a, 'Q17 Other') RETURNING id INTO co2;
  ALTER TABLE public.contacts DISABLE TRIGGER trg_sync_crm_deal_from_contact_stage;
  ALTER TABLE public.company_contacts DISABLE TRIGGER trg_sync_crm_deal_from_company_contact;
  INSERT INTO public.contacts (organization_id, name) VALUES (a, 'Peter') RETURNING id INTO peter;
  INSERT INTO public.company_contacts (organization_id, company_id, contact_id) VALUES (a, co, peter), (a, co2, peter);
  INSERT INTO public.deals (organization_id, company_id, name, stage, owner_user_id, currency, pipeline_id, source_kind, primary_contact_id)
  VALUES (a, co, 'Q17 deal', 'LEAD', 'q17_ada', 'EUR', pipe, 'manual', peter) RETURNING id INTO d;
  INSERT INTO public.deals (organization_id, company_id, name, stage, owner_user_id, currency, pipeline_id, source_kind, primary_contact_id)
  VALUES (a, co2, 'Q17 other deal', 'LEAD', 'q17_dan', 'EUR', pipe, 'manual', peter) RETURNING id INTO d2;
  ALTER TABLE public.contacts ENABLE TRIGGER trg_sync_crm_deal_from_contact_stage;
  ALTER TABLE public.company_contacts ENABLE TRIGGER trg_sync_crm_deal_from_company_contact;

  -- 1. remove: Cy holds Peter at Q17 GmbH and has a reply task with only the person on it
  PERFORM public.crm_give_person(a, co, peter, 'q17_cy', 'q17_ada', NULL, true);
  t1 := pg_temp.reply_task(peter, 'q17_cy');
  -- a task about Peter on the other company's deal is not Q17 GmbH's and stays
  INSERT INTO public.tasks (organization_id, title, status, contact_id, deal_id, company_id, assigned_to_user_id, task_type)
  VALUES (a, 'Other deal', 'pending', peter, d2, co2, 'q17_cy', 'nurture_reminder') RETURNING id INTO t_other;
  r := public.crm_remove_collaborator(a, d, 'q17_cy', 'q17_ada');
  PERFORM pg_temp.is(pg_temp.cancelled_for(t1) = 'q17_ada' AND r->'cancelled_task_ids' ? t1::text, 'Q17 remove: the reply task goes to the owner: ' || r::text);
  PERFORM pg_temp.is((SELECT status::text FROM public.tasks WHERE id = t_other) = 'pending', 'Q17 remove: another company''s deal task stays');

  -- 2. give: Cy has Peter again, then Peter is given to Dan; Cy's reply task follows to Dan
  PERFORM public.crm_give_person(a, co, peter, 'q17_cy', 'q17_ada', NULL, true);
  t2 := pg_temp.reply_task(peter, 'q17_cy');
  r := public.crm_give_person(a, co, peter, 'q17_dan', 'q17_ada', NULL, true);
  PERFORM pg_temp.is(pg_temp.cancelled_for(t2) = 'q17_dan', 'Q17 give: the reply task goes to the receiver: ' || r::text);

  -- 3. take back: Dan's reply task goes back to the owner
  t3 := pg_temp.reply_task(peter, 'q17_dan');
  r := public.crm_take_person_back(a, co, peter, 'q17_ada', true);
  PERFORM pg_temp.is(pg_temp.cancelled_for(t3) = 'q17_ada', 'Q17 take back: the reply task goes to the owner: ' || r::text);

  -- 4. leaving: Cy holds Peter at both companies, so the reply task matches twice and is cancelled once; the task on the
  --    other company's deal goes to that deal's owner
  PERFORM public.crm_give_person(a, co, peter, 'q17_cy', 'q17_ada', NULL, true);
  PERFORM public.crm_give_person(a, co2, peter, 'q17_cy', 'q17_ada', NULL, true);
  t1 := pg_temp.reply_task(peter, 'q17_cy');
  r := public.crm_member_left(a, 'q17_cy');
  PERFORM pg_temp.is(pg_temp.cancelled_for(t1) IN ('q17_ada', 'q17_dan') AND pg_temp.cancelled_for(t_other) = 'q17_dan'
                     AND jsonb_array_length(r->'cancelled_task_ids') = 2, 'Q17 leave: each task cancelled once: ' || r::text);
END;
$$;

ROLLBACK;
