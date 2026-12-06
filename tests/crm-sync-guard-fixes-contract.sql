\set ON_ERROR_STOP on

-- 504 (CRM, the D33 guard's faults F2 and F3): the projection names an owner without first_name and last_name (stage's
-- public."user" has id, created_at and email), and the aged list leaves linked deals out before its limit.
-- Run with tests/run-crm-sync-guard-fixes-contract.sh. Everything rolls back.
BEGIN;

-- Stage's tasks columns that the guard writes (stage has them; the core fixture does not).
ALTER TABLE public.tasks
  ADD COLUMN IF NOT EXISTS created_by_user_id TEXT,
  ADD COLUMN IF NOT EXISTS description TEXT,
  ADD COLUMN IF NOT EXISTS priority TEXT,
  ADD COLUMN IF NOT EXISTS priority_rank INTEGER NOT NULL DEFAULT 3,
  ADD COLUMN IF NOT EXISTS due_date TIMESTAMPTZ;
-- 352's event key and its unique index (stage has them; the core fixture does not).
ALTER TABLE public.deal_activities ADD COLUMN IF NOT EXISTS source_event_key TEXT;
CREATE UNIQUE INDEX IF NOT EXISTS idx_deal_activities_org_source_event
  ON public.deal_activities (organization_id, source_event_key) WHERE source_event_key IS NOT NULL;

CREATE FUNCTION pg_temp.eq(p_got ANYELEMENT, p_want ANYELEMENT, p_what TEXT) RETURNS VOID
LANGUAGE plpgsql AS $$
BEGIN
  IF p_got IS DISTINCT FROM p_want THEN
    RAISE EXCEPTION '%: got %, want %', p_what, p_got, p_want;
  END IF;
END;
$$;

CREATE FUNCTION pg_temp.guard_rows(p_deal UUID, p_change TEXT) RETURNS BIGINT
LANGUAGE sql AS $$
  SELECT COUNT(*) FROM public.deal_activities
  WHERE deal_id = p_deal AND activity_type = 'decision' AND metadata->>'reason' = 'crm_sync_guard'
    AND metadata->>'change' = p_change AND source_event_key = 'crm_sync_guard:' || p_change || ':' || p_deal;
$$;

INSERT INTO public.organization (id, name) VALUES ('org_504', 'Guard fixes'), ('org_504_other', 'Other');
INSERT INTO public."user" (id, email) VALUES ('u_504', 'olga@example.com'), ('u_504_b', 'sam@example.com'), ('u_504_c', NULL);
INSERT INTO public.user_organizations (user_id, organization_id)
SELECT u, 'org_504' FROM UNNEST(ARRAY['u_504', 'u_504_b', 'u_504_c']) u;
INSERT INTO public.companies (id, organization_id, name)
SELECT ('c5040000-0000-4000-8000-00000000000' || n)::UUID, CASE WHEN n = 9 THEN 'org_504_other' ELSE 'org_504' END, 'Co ' || n
FROM GENERATE_SERIES(1, 9) n;
INSERT INTO public.contacts (id, organization_id, name)
SELECT ('a5040000-0000-4000-8000-00000000000' || n)::UUID, CASE WHEN n = 9 THEN 'org_504_other' ELSE 'org_504' END, 'Ann ' || n
FROM GENERATE_SERIES(1, 9) n;
INSERT INTO public.company_contacts (organization_id, company_id, contact_id)
SELECT CASE WHEN n = 9 THEN 'org_504_other' ELSE 'org_504' END, ('c5040000-0000-4000-8000-00000000000' || n)::UUID,
       ('a5040000-0000-4000-8000-00000000000' || n)::UUID
FROM GENERATE_SERIES(1, 9) n;
UPDATE public.contacts SET pipeline_stage = 'LEAD', stage_updated_at = NOW() WHERE id::TEXT LIKE 'a5040000%';
SELECT set_config('app.crm_contact_id', '', TRUE), set_config('app.crm_actor', 'system', TRUE);
CREATE TEMP TABLE d AS
SELECT RIGHT(company_id::TEXT, 1)::INTEGER AS n, id, organization_id FROM public.deals
WHERE organization_id IN ('org_504', 'org_504_other');
SELECT pg_temp.eq((SELECT COUNT(*) FROM d), 9::BIGINT, 'setup: 9 deals');
UPDATE public.deals SET owner_user_id = 'u_504' WHERE id IN (SELECT id FROM d WHERE n IN (3, 4, 5, 6));

-- Links: 1, 2, 3 and 4 live Pipedrive; 5 a needs_reconnect connection (linked); 6 disconnected; 7 deleted remotely; 8 CSV.
INSERT INTO public.crm_connections (id, organization_id, provider, status) VALUES
  ('f5040000-0000-4000-8000-000000000001', 'org_504', 'pipedrive', 'active'),
  ('f5040000-0000-4000-8000-000000000002', 'org_504', 'hubspot', 'active'),
  ('f5040000-0000-4000-8000-000000000003', 'org_504', 'csv', 'active');
INSERT INTO public.crm_external_ids (organization_id, connection_id, object, sellton_id, remote_id, remote_deleted_at)
SELECT 'org_504', ('f5040000-0000-4000-8000-00000000000' || CASE WHEN n = 6 THEN 2 WHEN n = 8 THEN 3 ELSE 1 END)::UUID,
       'deal', id, 'remote-' || n, CASE WHEN n = 7 THEN NOW() END
FROM d WHERE n <= 8 AND n <> 5;
UPDATE public.crm_connections SET status = 'disconnected' WHERE id = 'f5040000-0000-4000-8000-000000000002';

-- 1. F3: a linked deal with no owner; the projection does not fail and the row names the owner by the address.
UPDATE public.contacts SET assigned_to_user_id = 'u_504_b' WHERE id = 'a5040000-0000-4000-8000-000000000001';
UPDATE public.contacts SET pipeline_stage = 'APPOINTMENT_REQUESTED', stage_updated_at = NOW()
WHERE id = 'a5040000-0000-4000-8000-000000000001';
UPDATE public.contacts SET assigned_to_user_id = 'u_504_c' WHERE id = 'a5040000-0000-4000-8000-000000000002';
UPDATE public.contacts SET pipeline_stage = 'APPOINTMENT_REQUESTED', stage_updated_at = NOW()
WHERE id = 'a5040000-0000-4000-8000-000000000002';
DO $$
BEGIN
  PERFORM pg_temp.eq((SELECT COUNT(*) FROM public.crm_deal_projection_failures WHERE organization_id = 'org_504'),
                     0::BIGINT, '1 no failed projection');
  PERFORM pg_temp.eq((SELECT stage || '/' || COALESCE(owner_user_id, '-') FROM public.deals WHERE id = (SELECT id FROM d WHERE n = 1)),
                     'LEAD/-', '1 stage and owner kept');
  PERFORM pg_temp.eq((SELECT title FROM public.deal_activities WHERE deal_id = (SELECT id FROM d WHERE n = 1)
                      -- 2026-12-06 (Borce OK): 526 replaces 504's owner email with crm_member_display_name (display name, else the email's local part).
                      AND metadata->>'change' = 'owner'), 'Sellton would have made sam the owner of this deal', '1 address');
  PERFORM pg_temp.eq((SELECT title FROM public.deal_activities WHERE deal_id = (SELECT id FROM d WHERE n = 2)
                      AND metadata->>'change' = 'owner'), 'Sellton would have made someone the owner of this deal', '1 someone');
  PERFORM pg_temp.eq((SELECT COUNT(*) FROM public.deal_activities WHERE deal_id = (SELECT id FROM d WHERE n = 1)
                      AND metadata->>'change' = 'stage'), 1::BIGINT, '1 the stage row too');
END $$;

-- 2. F2: the list. The linked deals are the quietest; 5 (not linked) and 6, 7, 8 (not live links) and 9 (other workspace).
ALTER TABLE public.deals DISABLE TRIGGER USER;
UPDATE public.deals SET last_activity_at = NOW() - MAKE_INTERVAL(days => 900 - 10 * (SELECT n FROM d WHERE d.id = deals.id))
WHERE id IN (SELECT id FROM d);
ALTER TABLE public.deals ENABLE TRIGGER USER;

CREATE FUNCTION pg_temp.aged(p_orgs TEXT[], p_limit INTEGER, p_linked BOOLEAN, p_days INTEGER DEFAULT 365, p_pipeline UUID DEFAULT NULL)
RETURNS TEXT LANGUAGE sql AS $$
  SELECT STRING_AGG(d.n::TEXT, ',' ORDER BY a.last_activity_at)
  FROM public.crm_aged_open_deals(p_orgs, NOW() - MAKE_INTERVAL(days => p_days), p_limit, p_pipeline, p_linked) a
  JOIN d ON d.id = a.id;
$$;

DO $$
DECLARE
  v_row RECORD;
  v_pipeline UUID := (SELECT pipeline_id FROM public.deals WHERE id = (SELECT id FROM d WHERE n = 5));
BEGIN
  PERFORM pg_temp.eq(pg_temp.aged(ARRAY['org_504'], 200, FALSE), '5,6,7,8', '2 not linked, disconnected, deleted, csv');
  PERFORM pg_temp.eq(pg_temp.aged(ARRAY['org_504'], 1, FALSE), '5', '2 linked deals take no place in the limit');
  PERFORM pg_temp.eq(pg_temp.aged(ARRAY['org_504', 'org_504_other'], 200, FALSE), '5,6,7,8,9', '2 both workspaces');
  PERFORM pg_temp.eq(pg_temp.aged(ARRAY['org_504_other'], 200, TRUE), NULL::TEXT, '2 the other workspace has no linked deal');
  PERFORM pg_temp.eq(pg_temp.aged(ARRAY[]::TEXT[], 200, FALSE), NULL::TEXT, '2 no workspace, nothing');
  PERFORM pg_temp.eq(pg_temp.aged(NULL, 200, FALSE), NULL::TEXT, '2 null workspaces, nothing');
  PERFORM pg_temp.eq(pg_temp.aged(ARRAY['org_504'], 200, NULL), '5,6,7,8', '2 null linked is not linked');
  PERFORM pg_temp.eq(pg_temp.aged(ARRAY['org_504'], 200, FALSE, 825), '5,6,7', '2 the cutoff');
  PERFORM pg_temp.eq(pg_temp.aged(ARRAY['org_504'], 200, FALSE, 365, v_pipeline), '5,6,7,8', '2 the pipeline');
  PERFORM pg_temp.eq(pg_temp.aged(ARRAY['org_504'], 200, FALSE, 365, GEN_RANDOM_UUID()), NULL::TEXT, '2 another pipeline');
  PERFORM pg_temp.eq(pg_temp.aged(ARRAY['org_504'], 200, TRUE), '1,2,3,4', '2 the linked list');
  PERFORM pg_temp.eq(pg_temp.aged(ARRAY['org_504'], 2, TRUE), '1,2', '2 the linked list is bounded');
  -- The same rule as 474's, deal by deal.
  FOR v_row IN SELECT * FROM d LOOP
    PERFORM pg_temp.eq(EXISTS (SELECT 1 FROM public.crm_aged_open_deals(ARRAY[v_row.organization_id], NOW(), 200, NULL, TRUE) a
                               WHERE a.id = v_row.id),
                       public.crm_deal_is_synced(v_row.organization_id, v_row.id), '2 same rule, deal ' || v_row.n);
  END LOOP;
END $$;

-- 3. needs_reconnect stays linked. A closed deal is in neither list.
UPDATE public.crm_connections SET status = 'needs_reconnect' WHERE id = 'f5040000-0000-4000-8000-000000000001';
SELECT pg_temp.eq(pg_temp.aged(ARRAY['org_504'], 200, TRUE), '1,2,3,4', '3 needs_reconnect is linked');

-- 4. The guard's row takes a deal out of the linked list, never into the other one.
DO $$
DECLARE
  v_deal public.deals;
BEGIN
  SELECT * INTO v_deal FROM public.deals WHERE id = (SELECT id FROM d WHERE n = 1);
  PERFORM public.crm_sync_guard_record(v_deal, 'aged_close', NULL, 'Sellton would have set this deal to Lost');
  PERFORM pg_temp.eq(pg_temp.aged(ARRAY['org_504'], 200, TRUE), '2,3,4', '4 the row takes it out');
  PERFORM pg_temp.eq(pg_temp.aged(ARRAY['org_504'], 200, FALSE), '5,6,7,8', '4 and not into the close list');
END $$;

-- 5. A pipeline that closes after 900 days (471): its deals are in neither list until then.
INSERT INTO public.pipeline_nurture_prefs (organization_id, pipeline_id, close_days)
SELECT DISTINCT organization_id, pipeline_id, 900 FROM public.deals WHERE id IN (SELECT id FROM d WHERE n = 5)
ON CONFLICT (pipeline_id) DO UPDATE SET close_days = 900;
SELECT pg_temp.eq(pg_temp.aged(ARRAY['org_504'], 200, FALSE), NULL::TEXT, '5 not due in its pipeline');
SELECT pg_temp.eq(pg_temp.aged(ARRAY['org_504'], 200, TRUE), NULL::TEXT, '5 nor the linked ones');

-- 6. Security: service role only, definer, fixed search path.
DO $$
DECLARE
  v_fn TEXT;
BEGIN
  FOREACH v_fn IN ARRAY ARRAY['public.crm_aged_open_deals(text[], timestamptz, integer, uuid, boolean)',
                              'public.project_contact_to_crm_deal(uuid)'] LOOP
    PERFORM pg_temp.eq(has_function_privilege('anon', v_fn, 'EXECUTE'), FALSE, '6 anon ' || v_fn);
    PERFORM pg_temp.eq(has_function_privilege('authenticated', v_fn, 'EXECUTE'), FALSE, '6 authenticated ' || v_fn);
    PERFORM pg_temp.eq(has_function_privilege('service_role', v_fn, 'EXECUTE'), TRUE, '6 service_role ' || v_fn);
    PERFORM pg_temp.eq((SELECT prosecdef AND proconfig @> ARRAY['search_path=public, pg_temp'] FROM pg_proc
                        WHERE oid = v_fn::regprocedure), TRUE, '6 definer and search path ' || v_fn);
  END LOOP;
END $$;

ROLLBACK;
\echo 'CRM sync guard fixes contract passed.'
