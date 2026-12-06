\set ON_ERROR_STOP on

-- 536 and 537 (CRM deal owner, cut 3 QA, DB): a no keeps the deal's own people (plan F2, QA Q21 and S1), an automatic
-- deal always has an owner (QA S6), a new follow-state row keeps its previous person (QA S3).
-- A disposable database only; everything rolls back.
BEGIN;
SET LOCAL TIME ZONE 'UTC';

INSERT INTO public.organization (id, name) VALUES ('org_c3q_a', 'Cut3 QA A');
INSERT INTO public."user" (id, email) VALUES ('c3q_ada', 'ada@example.com'), ('c3q_bo', 'bo@example.com'),
  ('c3q_cy', 'cy@example.com'), ('c3q_out', 'out@example.com');
INSERT INTO public.user_organizations (user_id, organization_id, role) VALUES
  ('c3q_bo', 'org_c3q_a', 'org:member'), ('c3q_ada', 'org_c3q_a', 'org:admin'), ('c3q_cy', 'org_c3q_a', 'org:member');

CREATE FUNCTION pg_temp.is(p_ok BOOLEAN, p_what TEXT) RETURNS VOID LANGUAGE plpgsql AS $$
BEGIN
  IF p_ok IS NOT TRUE THEN RAISE EXCEPTION 'failed: %', p_what; END IF;
END;
$$;
CREATE TEMP TABLE k (k text PRIMARY KEY, id uuid) ON COMMIT DROP;
CREATE FUNCTION pg_temp.id(p_k TEXT) RETURNS UUID LANGUAGE sql AS $$ SELECT id FROM k WHERE k = p_k $$;

-- ------------------------------------------------------------------
-- Company Q: deal D (Bo) with CEO (decision maker, main, a play prospect at LEAD), CTO (champion, added by hand: no
-- contact stage), CFO (influencer, no stage), Dee (decision maker, on Do Not Contact). Ola is a live contact of the
-- company at LEAD who is not on the deal.
-- ------------------------------------------------------------------
DO $$
DECLARE
  a TEXT := 'org_c3q_a'; co UUID; ceo UUID; cto UUID; cfo UUID; dee UUID; ola UUID; d UUID;
BEGIN
  INSERT INTO public.companies (organization_id, name) VALUES (a, 'Q21 GmbH') RETURNING id INTO co;
  ALTER TABLE public.contacts DISABLE TRIGGER trg_sync_crm_deal_from_contact_stage;
  ALTER TABLE public.company_contacts DISABLE TRIGGER trg_sync_crm_deal_from_company_contact;
  INSERT INTO public.contacts (organization_id, name, pipeline_stage) VALUES (a, 'CEO', 'LEAD') RETURNING id INTO ceo;
  INSERT INTO public.contacts (organization_id, name) VALUES (a, 'CTO') RETURNING id INTO cto;
  INSERT INTO public.contacts (organization_id, name) VALUES (a, 'CFO') RETURNING id INTO cfo;
  INSERT INTO public.contacts (organization_id, name, pipeline_stage, do_not_contact) VALUES (a, 'Dee', 'LEAD', true) RETURNING id INTO dee;
  INSERT INTO public.contacts (organization_id, name, pipeline_stage) VALUES (a, 'Ola', 'LEAD') RETURNING id INTO ola;
  INSERT INTO public.company_contacts (organization_id, company_id, contact_id) VALUES
    (a, co, ceo), (a, co, cto), (a, co, cfo), (a, co, dee), (a, co, ola);
  INSERT INTO public.deals (organization_id, company_id, name, stage, owner_user_id, currency, pipeline_id, source_kind, primary_contact_id)
  VALUES (a, co, 'Deal Q21', 'LEAD', 'c3q_bo', 'EUR', public.ensure_crm_default_pipeline(a), 'manual', ceo) RETURNING id INTO d;
  UPDATE public.deal_people SET role = 'decision_maker' WHERE deal_id = d AND contact_id = ceo;
  INSERT INTO public.deal_people (deal_id, organization_id, contact_id, role, added_by) VALUES
    (d, a, cto, 'champion', 'user'), (d, a, cfo, 'influencer', 'user'), (d, a, dee, 'decision_maker', 'user');
  ALTER TABLE public.contacts ENABLE TRIGGER trg_sync_crm_deal_from_contact_stage;
  ALTER TABLE public.company_contacts ENABLE TRIGGER trg_sync_crm_deal_from_company_contact;
  INSERT INTO k VALUES ('co', co), ('ceo', ceo), ('cto', cto), ('cfo', cfo), ('dee', dee), ('ola', ola), ('d', d);
END;
$$;

-- 1. F1: the main person's no with others on the deal --------------------------------------------------------------
DO $$
DECLARE
  d UUID := pg_temp.id('d'); r public.deals;
BEGIN
  UPDATE public.contacts SET pipeline_stage = 'NOT_INTERESTED', stage_updated_at = now() WHERE id = pg_temp.id('ceo');
  SELECT * INTO r FROM public.deals WHERE id = d;
  PERFORM pg_temp.is(r.closed_at IS NULL AND r.stage <> 'LOST', 'the CEO''s no keeps the deal open: ' || r.stage);
  PERFORM pg_temp.is(r.primary_contact_id = pg_temp.id('cto'),
                     'the next main person is the champion from the deal (Dee is on Do Not Contact, Ola is not on the deal)');
  PERFORM pg_temp.is(NOT EXISTS (SELECT 1 FROM public.deal_people WHERE deal_id = d AND contact_id = pg_temp.id('ola')),
                     'no outside contact joins the deal');
  PERFORM pg_temp.is((SELECT count(*) FROM public.deal_people WHERE deal_id = d) = 4, 'the deal keeps its four people');
  PERFORM pg_temp.is(EXISTS (SELECT 1 FROM public.deal_activities WHERE deal_id = d AND activity_type = 'reply_no'
                               AND contact_id = pg_temp.id('ceo') AND (metadata->>'other_person_active')::boolean),
                     'the no is on the timeline as other person active');

  -- the CTO says no: the CFO (influencer) is next; a person who left is never taken
  UPDATE public.contacts SET pipeline_stage = 'NOT_INTERESTED', stage_updated_at = now() WHERE id = pg_temp.id('cto');
  SELECT * INTO r FROM public.deals WHERE id = d;
  PERFORM pg_temp.is(r.closed_at IS NULL AND r.primary_contact_id = pg_temp.id('cfo'), 'after the CTO, the CFO from the deal');
END;
$$;

-- 2. F1: a no with nobody left closes the deal as Lost (Ola, a live company contact, does not keep it open) ------------
DO $$
DECLARE
  d UUID := pg_temp.id('d'); r public.deals;
BEGIN
  UPDATE public.contacts SET pipeline_stage = 'NOT_INTERESTED', stage_updated_at = now() WHERE id = pg_temp.id('cfo');
  SELECT * INTO r FROM public.deals WHERE id = d;
  PERFORM pg_temp.is(r.stage = 'LOST' AND r.closed_at IS NOT NULL AND r.closed_by = 'reply'
                     AND r.close_reason_code = 'reply_not_interested', 'nobody left on the deal: Lost, got ' || r.stage);
  PERFORM pg_temp.is(NOT EXISTS (SELECT 1 FROM public.deal_people WHERE deal_id = d AND contact_id = pg_temp.id('ola')),
                     'Ola still not on the deal');
END;
$$;

-- 3. F1: a person who left (left_at) is never the next main person -------------------------------------------------------
DO $$
DECLARE
  a TEXT := 'org_c3q_a'; co UUID; p1 UUID; p2 UUID; p3 UUID; d UUID; r public.deals;
BEGIN
  -- the projection above left its actor settings in this transaction; a hand-made deal starts clean
  PERFORM set_config('app.crm_contact_id', '', true);
  PERFORM set_config('app.crm_actor', '', true);
  INSERT INTO public.companies (organization_id, name) VALUES (a, 'Left Co') RETURNING id INTO co;
  ALTER TABLE public.contacts DISABLE TRIGGER trg_sync_crm_deal_from_contact_stage;
  ALTER TABLE public.company_contacts DISABLE TRIGGER trg_sync_crm_deal_from_company_contact;
  INSERT INTO public.contacts (organization_id, name, pipeline_stage) VALUES (a, 'Main', 'LEAD') RETURNING id INTO p1;
  INSERT INTO public.contacts (organization_id, name) VALUES (a, 'Gone DM') RETURNING id INTO p2;
  INSERT INTO public.contacts (organization_id, name) VALUES (a, 'User') RETURNING id INTO p3;
  INSERT INTO public.company_contacts (organization_id, company_id, contact_id) VALUES (a, co, p1), (a, co, p2), (a, co, p3);
  INSERT INTO public.deals (organization_id, company_id, name, stage, owner_user_id, currency, pipeline_id, source_kind, primary_contact_id)
  VALUES (a, co, 'Deal Left', 'LEAD', 'c3q_bo', 'EUR', public.ensure_crm_default_pipeline(a), 'manual', p1) RETURNING id INTO d;
  INSERT INTO public.deal_people (deal_id, organization_id, contact_id, role, added_by, left_at) VALUES
    (d, a, p2, 'decision_maker', 'user', now()), (d, a, p3, 'user', 'user', NULL);
  ALTER TABLE public.contacts ENABLE TRIGGER trg_sync_crm_deal_from_contact_stage;
  ALTER TABLE public.company_contacts ENABLE TRIGGER trg_sync_crm_deal_from_company_contact;
  UPDATE public.contacts SET pipeline_stage = 'NOT_INTERESTED' WHERE id = p1;
  SELECT * INTO r FROM public.deals WHERE id = d;
  PERFORM pg_temp.is(r.closed_at IS NULL AND r.primary_contact_id = p3, 'the user, not the decision maker who left');
END;
$$;

-- 4. F2: a new follow-state row keeps the previous person its writer gives -------------------------------------------------
DO $$
DECLARE
  d UUID;
BEGIN
  SELECT id INTO d FROM public.deals WHERE name = 'Deal Left';
  INSERT INTO public.deal_follow_state (deal_id, organization_id, followed_contact_id, previous_contact_id, reason)
  SELECT d, 'org_c3q_a', dp.contact_id, (SELECT x.contact_id FROM public.deal_people x WHERE x.deal_id = d AND x.role = 'other'),
         'signal_restart'
    FROM public.deal_people dp WHERE dp.deal_id = d AND dp.role = 'user';
  PERFORM pg_temp.is((SELECT previous_contact_id IS NOT NULL FROM public.deal_follow_state WHERE deal_id = d),
                     'INSERT keeps the writer''s previous_contact_id');
  -- an update that changes the person still sets it to the old person
  UPDATE public.deal_follow_state SET followed_contact_id = (SELECT contact_id FROM public.deal_people
                                                              WHERE deal_id = d AND role = 'other' LIMIT 1),
                                      reason = 'rotated_quiet'
   WHERE deal_id = d;
  PERFORM pg_temp.is((SELECT previous_contact_id = (SELECT contact_id FROM public.deal_people WHERE deal_id = d AND role = 'user')
                        FROM public.deal_follow_state WHERE deal_id = d), 'UPDATE sets previous to the old followed person');
  -- a new row with no previous stays NULL
  DELETE FROM public.deal_follow_state WHERE deal_id = d;
  INSERT INTO public.deal_follow_state (deal_id, organization_id, followed_contact_id, reason)
  SELECT d, 'org_c3q_a', dp.contact_id, 'main' FROM public.deal_people dp WHERE dp.deal_id = d AND dp.role = 'user';
  PERFORM pg_temp.is((SELECT previous_contact_id IS NULL FROM public.deal_follow_state WHERE deal_id = d), 'INSERT without previous: NULL');
END;
$$;

-- 5. F3: an automatic deal always gets an owner -----------------------------------------------------------------------------
DO $$
DECLARE
  a TEXT := 'org_c3q_a'; co1 UUID; co2 UUID; co3 UUID; p1 UUID; p2 UUID; p3 UUID; camp UUID; o TEXT;
BEGIN
  PERFORM set_config('app.crm_contact_id', '', true);
  PERFORM set_config('app.crm_actor', '', true);
  INSERT INTO public.companies (organization_id, name) VALUES (a, 'Auto One') RETURNING id INTO co1;
  INSERT INTO public.companies (organization_id, name) VALUES (a, 'Auto Two') RETURNING id INTO co2;
  INSERT INTO public.companies (organization_id, name) VALUES (a, 'Auto Three') RETURNING id INTO co3;
  ALTER TABLE public.company_contacts DISABLE TRIGGER trg_sync_crm_deal_from_company_contact;
  INSERT INTO public.contacts (organization_id, name) VALUES (a, 'No one') RETURNING id INTO p1;
  INSERT INTO public.contacts (organization_id, name) VALUES (a, 'By Bo') RETURNING id INTO p2;
  INSERT INTO public.contacts (organization_id, name) VALUES (a, 'In a play') RETURNING id INTO p3;
  INSERT INTO public.company_contacts (organization_id, company_id, contact_id) VALUES (a, co1, p1), (a, co2, p2), (a, co3, p3);
  ALTER TABLE public.company_contacts ENABLE TRIGGER trg_sync_crm_deal_from_company_contact;
  INSERT INTO public.campaigns (organization_id, user_id, name) VALUES (a, 'c3q_cy', 'Cy''s play') RETURNING id INTO camp;
  INSERT INTO public.campaign_contacts (campaign_id, contact_id, organization_id) VALUES (camp, p3, a);

  -- no play, no actor: the first admin
  PERFORM set_config('app.crm_actor_user_id', '', true);
  UPDATE public.contacts SET pipeline_stage = 'LEAD' WHERE id = p1;
  SELECT owner_user_id INTO o FROM public.deals WHERE company_id = co1 AND closed_at IS NULL AND creation_source = 'automatic';
  PERFORM pg_temp.is(o = 'c3q_ada', 'no play, no actor: the first admin, got ' || COALESCE(o, 'none'));

  -- the member who made the change
  PERFORM set_config('app.crm_actor_user_id', 'c3q_bo', true);
  UPDATE public.contacts SET pipeline_stage = 'LEAD' WHERE id = p2;
  SELECT owner_user_id INTO o FROM public.deals WHERE company_id = co2 AND closed_at IS NULL;
  PERFORM pg_temp.is(o = 'c3q_bo', 'the actor, got ' || COALESCE(o, 'none'));

  -- the play owner first, even with an actor
  PERFORM set_config('app.crm_actor_user_id', 'c3q_bo', true);
  UPDATE public.contacts SET pipeline_stage = 'LEAD' WHERE id = p3;
  SELECT owner_user_id INTO o FROM public.deals WHERE company_id = co3 AND closed_at IS NULL;
  PERFORM pg_temp.is(o = 'c3q_cy', 'the play owner, got ' || COALESCE(o, 'none'));

  -- an actor who is not a member is not used
  PERFORM pg_temp.is(public.crm_auto_deal_owner(a, p1, 'c3q_out') = 'c3q_ada', 'a non-member actor is skipped');
  PERFORM pg_temp.is(NOT has_function_privilege('anon', 'public.crm_auto_deal_owner(text, uuid, text)', 'EXECUTE')
                     AND has_function_privilege('service_role', 'public.crm_auto_deal_owner(text, uuid, text)', 'EXECUTE'),
                     'service role only');
END;
$$;

ROLLBACK;
SELECT 'crm-owner-cut3-qa-db-contract: ok' AS result;
