\set ON_ERROR_STOP on

-- 525 (cut 1 stage QA S4): crm_account_map's role is the deal_people role or NULL, and "main" marks the main person of their
-- open deal. A disposable database only. Everything rolls back.
BEGIN;
SET LOCAL TIME ZONE 'UTC';

INSERT INTO public.organization (id, name) VALUES ('org_main_a', 'Main A');
INSERT INTO public."user" (id) VALUES ('u_main_ada');
INSERT INTO public.user_organizations (user_id, organization_id, role) VALUES ('u_main_ada', 'org_main_a', 'org:admin');

CREATE FUNCTION pg_temp.is(p_ok BOOLEAN, p_what TEXT) RETURNS VOID LANGUAGE plpgsql AS $$
BEGIN
  IF p_ok IS NOT TRUE THEN RAISE EXCEPTION 'failed: %', p_what; END IF;
END;
$$;

DO $$
DECLARE
  a TEXT := 'org_main_a';
  co UUID; pipe UUID; p_up UUID; p1 UUID; p2 UUID; p3 UUID; p4 UUID; d1 UUID; d2 UUID; m JSONB; x JSONB;
BEGIN
  pipe := public.ensure_crm_default_pipeline(a);
  INSERT INTO public.pipelines (organization_id, name, kind) VALUES (a, 'Upsell main', 'upsell') RETURNING id INTO p_up;
  INSERT INTO public.companies (organization_id, name) VALUES (a, 'Main GmbH') RETURNING id INTO co;
  -- 350's projection makes deals from people's stages; these deals are made by hand
  ALTER TABLE public.contacts DISABLE TRIGGER trg_sync_crm_deal_from_contact_stage;
  ALTER TABLE public.company_contacts DISABLE TRIGGER trg_sync_crm_deal_from_company_contact;
  INSERT INTO public.contacts (organization_id, name) VALUES (a, 'Main One') RETURNING id INTO p1;
  INSERT INTO public.contacts (organization_id, name) VALUES (a, 'Main Two') RETURNING id INTO p2;
  INSERT INTO public.contacts (organization_id, name) VALUES (a, 'User Three') RETURNING id INTO p3;
  INSERT INTO public.contacts (organization_id, name) VALUES (a, 'Nobody Four') RETURNING id INTO p4;
  INSERT INTO public.company_contacts (organization_id, company_id, contact_id) VALUES (a, co, p1), (a, co, p2), (a, co, p3), (a, co, p4);
  INSERT INTO public.deals (organization_id, company_id, name, stage, owner_user_id, currency, pipeline_id, source_kind, primary_contact_id)
  VALUES (a, co, 'Main new', 'LEAD', 'u_main_ada', 'EUR', pipe, 'manual', p1) RETURNING id INTO d1;
  INSERT INTO public.deals (organization_id, company_id, name, stage, owner_user_id, currency, pipeline_id, source_kind, primary_contact_id)
  VALUES (a, co, 'Main upsell', 'LEAD', 'u_main_ada', 'EUR', p_up, 'manual', p2) RETURNING id INTO d2;
  ALTER TABLE public.contacts ENABLE TRIGGER trg_sync_crm_deal_from_contact_stage;
  ALTER TABLE public.company_contacts ENABLE TRIGGER trg_sync_crm_deal_from_company_contact;
  -- One: main person with no deal_people row (S4). Two: main person with a role. Three: on a deal with a role, not main.
  DELETE FROM public.deal_people WHERE deal_id = d1 AND contact_id = p1;
  INSERT INTO public.deal_people (deal_id, organization_id, contact_id, role, added_by) VALUES (d2, a, p2, 'champion', 'user')
  ON CONFLICT (deal_id, contact_id) DO UPDATE SET role = 'champion';
  INSERT INTO public.deal_people (deal_id, organization_id, contact_id, role, added_by) VALUES (d1, a, p3, 'user', 'user')
  ON CONFLICT (deal_id, contact_id) DO UPDATE SET role = 'user';

  m := public.crm_account_map(a, co);
  SELECT e INTO x FROM jsonb_array_elements(m->'people') e WHERE e->>'contact_id' = p1::text;
  PERFORM pg_temp.is(x->'role' = 'null'::jsonb AND x->'main' = 'true'::jsonb AND (x->>'on_deal')::boolean
                     AND x->>'deal_id' = d1::text, 'S4: main, no deal_people row: ' || x::text);
  SELECT e INTO x FROM jsonb_array_elements(m->'people') e WHERE e->>'contact_id' = p2::text;
  PERFORM pg_temp.is(x->>'role' = 'champion' AND x->'main' = 'true'::jsonb AND x->>'deal_id' = d2::text, 'main with a role: ' || x::text);
  SELECT e INTO x FROM jsonb_array_elements(m->'people') e WHERE e->>'contact_id' = p3::text;
  PERFORM pg_temp.is(x->>'role' = 'user' AND x->'main' = 'false'::jsonb AND x->>'deal_id' = d1::text, 'a role, not main: ' || x::text);
  SELECT e INTO x FROM jsonb_array_elements(m->'people') e WHERE e->>'contact_id' = p4::text;
  PERFORM pg_temp.is(x->'role' = 'null'::jsonb AND x->'main' = 'false'::jsonb AND NOT (x->>'on_deal')::boolean, 'on no deal: ' || x::text);
  PERFORM pg_temp.is(NOT has_function_privilege('authenticated', 'public.crm_account_map(text, uuid)', 'EXECUTE')
                     AND has_function_privilege('service_role', 'public.crm_account_map(text, uuid)', 'EXECUTE'), 'grants');
END;
$$;

ROLLBACK;
