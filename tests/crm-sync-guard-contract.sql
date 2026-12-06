\set ON_ERROR_STOP on

-- 474 (CRM, the D33 guard in SQL): the contact-stage projection and the reply "no" close never change a deal linked
-- to Pipedrive or HubSpot; each would-be change gives one 'decision' row and one owner task, once per deal and change,
-- with Modal's key. Run with tests/run-crm-sync-guard-contract.sh. Everything rolls back.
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

CREATE FUNCTION pg_temp.guard_tasks(p_deal UUID, p_change TEXT) RETURNS BIGINT
LANGUAGE sql AS $$
  SELECT COUNT(*) FROM public.tasks
  WHERE deal_id = p_deal AND task_type = 'nurture_reminder' AND status = 'pending'
    AND metadata->>'reason' = 'crm_sync_guard' AND metadata->>'change' = p_change
    AND (metadata->>'no_draft')::BOOLEAN AND created_by_user_id = 'system' AND title LIKE 'Check in your CRM: %';
$$;

INSERT INTO public.organization (id, name) VALUES ('org_crm_guard', 'Guard');
INSERT INTO public."user" (id, email) VALUES ('u_guard', 'olga@example.com'), ('u_guard_2', 'sam@example.com');
INSERT INTO public.user_organizations (user_id, organization_id) VALUES ('u_guard', 'org_crm_guard'), ('u_guard_2', 'org_crm_guard');
INSERT INTO public.companies (id, organization_id, name)
SELECT ('c4740000-0000-4000-8000-00000000000' || n)::UUID, 'org_crm_guard', 'Guard co ' || n FROM GENERATE_SERIES(1, 8) n;
INSERT INTO public.contacts (id, organization_id, name)
SELECT ('a4740000-0000-4000-8000-00000000000' || n)::UUID, 'org_crm_guard', 'Ann ' || n FROM GENERATE_SERIES(1, 8) n;
INSERT INTO public.contacts (id, organization_id, name)
SELECT ('b4740000-0000-4000-8000-00000000000' || n)::UUID, 'org_crm_guard', 'Ben ' || n FROM GENERATE_SERIES(1, 8) n;
INSERT INTO public.company_contacts (organization_id, company_id, contact_id)
SELECT 'org_crm_guard', ('c4740000-0000-4000-8000-00000000000' || n)::UUID, (p || '4740000-0000-4000-8000-00000000000' || n)::UUID
FROM GENERATE_SERIES(1, 8) n CROSS JOIN (VALUES ('a'), ('b')) AS x(p);

-- Each a<n> replies positively: one open deal per company at Lead, main person a<n>.
UPDATE public.contacts SET pipeline_stage = 'LEAD', stage_updated_at = NOW() WHERE id::TEXT LIKE 'a4740000%';
-- The projection's actor settings live for the transaction: clear them before writing deals by hand.
SELECT set_config('app.crm_contact_id', '', TRUE), set_config('app.crm_actor', 'system', TRUE);
UPDATE public.deals SET owner_user_id = 'u_guard' WHERE organization_id = 'org_crm_guard'
  AND company_id::TEXT NOT LIKE '%0003';
CREATE TEMP TABLE d AS
SELECT RIGHT(company_id::TEXT, 1)::INTEGER AS n, id FROM public.deals WHERE organization_id = 'org_crm_guard';
SELECT pg_temp.eq((SELECT COUNT(*) FROM d), 8::BIGINT, 'setup: 8 deals');

-- Links: deals 1 to 5 on an active Pipedrive connection; 6 on a disconnected HubSpot one; 7 Pipedrive but deleted
-- remotely; 8 on a CSV import.
INSERT INTO public.crm_connections (id, organization_id, provider, status) VALUES
  ('f4740000-0000-4000-8000-000000000001', 'org_crm_guard', 'pipedrive', 'active'),
  ('f4740000-0000-4000-8000-000000000002', 'org_crm_guard', 'hubspot', 'active'),
  ('f4740000-0000-4000-8000-000000000003', 'org_crm_guard', 'csv', 'active');
INSERT INTO public.crm_external_ids (organization_id, connection_id, object, sellton_id, remote_id, remote_deleted_at)
SELECT 'org_crm_guard',
       CASE WHEN d.n <= 5 OR d.n = 7 THEN 'f4740000-0000-4000-8000-000000000001'::UUID
            WHEN d.n = 6 THEN 'f4740000-0000-4000-8000-000000000002'::UUID
            ELSE 'f4740000-0000-4000-8000-000000000003'::UUID END,
       'deal', d.id, 'remote-' || d.n, CASE WHEN d.n = 7 THEN NOW() END
FROM d;
UPDATE public.crm_connections SET status = 'disconnected' WHERE id = 'f4740000-0000-4000-8000-000000000002';

DO $$
BEGIN
  PERFORM pg_temp.eq(public.crm_deal_is_synced('org_crm_guard', (SELECT id FROM d WHERE n = 1)), TRUE, '0 linked');
  PERFORM pg_temp.eq(public.crm_deal_is_synced('org_crm_guard', (SELECT id FROM d WHERE n = 6)), FALSE, '0 disconnected');
  PERFORM pg_temp.eq(public.crm_deal_is_synced('org_crm_guard', (SELECT id FROM d WHERE n = 7)), FALSE, '0 deleted remotely');
  PERFORM pg_temp.eq(public.crm_deal_is_synced('org_crm_guard', (SELECT id FROM d WHERE n = 8)), FALSE, '0 csv');
  PERFORM pg_temp.eq(public.crm_deal_is_synced('org_other', (SELECT id FROM d WHERE n = 1)), FALSE, '0 other workspace');
END $$;

-- 1. A positive stage on a linked deal: stage stays, one 'stage' row and one owner task; twice gives nothing new.
UPDATE public.contacts SET pipeline_stage = 'APPOINTMENT_SCHEDULED', stage_updated_at = NOW()
WHERE id = 'a4740000-0000-4000-8000-000000000001';
UPDATE public.contacts SET pipeline_stage = 'PRESENTATION_SCHEDULED', stage_updated_at = NOW()
WHERE id = 'a4740000-0000-4000-8000-000000000001';
DO $$
DECLARE
  v UUID := (SELECT id FROM d WHERE n = 1);
BEGIN
  PERFORM pg_temp.eq((SELECT stage FROM public.deals WHERE id = v), 'LEAD', '1 stage kept');
  PERFORM pg_temp.eq(pg_temp.guard_rows(v, 'stage'), 1::BIGINT, '1 one stage row');
  PERFORM pg_temp.eq(pg_temp.guard_tasks(v, 'stage'), 1::BIGINT, '1 one owner task');
  PERFORM pg_temp.eq((SELECT title FROM public.deal_activities WHERE deal_id = v AND activity_type = 'decision'),
                     'Sellton would have moved this deal to Meeting booked', '1 words name the pipeline stage');
  PERFORM pg_temp.eq((SELECT assigned_to_user_id FROM public.tasks WHERE deal_id = v), 'u_guard', '1 task to the owner');
  PERFORM pg_temp.eq((SELECT COUNT(*) FROM public.deal_activities WHERE deal_id = v AND activity_type = 'stage_change'),
                     0::BIGINT, '1 no stage_change');
END $$;

-- 2. A deal with no owner: neither the stage nor the owner is set; the owner row has no task (nobody to give it to).
UPDATE public.contacts SET assigned_to_user_id = 'u_guard_2' WHERE id = 'a4740000-0000-4000-8000-000000000003';
UPDATE public.contacts SET pipeline_stage = 'APPOINTMENT_REQUESTED', stage_updated_at = NOW()
WHERE id = 'a4740000-0000-4000-8000-000000000003';
DO $$
DECLARE
  v UUID := (SELECT id FROM d WHERE n = 3);
BEGIN
  PERFORM pg_temp.eq((SELECT stage || '/' || COALESCE(owner_user_id, '-') FROM public.deals WHERE id = v), 'LEAD/-',
                     '2 stage and owner kept');
  PERFORM pg_temp.eq(pg_temp.guard_rows(v, 'owner'), 1::BIGINT, '2 owner row');
  PERFORM pg_temp.eq((SELECT title FROM public.deal_activities WHERE deal_id = v AND metadata->>'change' = 'owner'),
                     -- 2026-12-06 (Borce OK): 526 replaces 504's owner email with crm_member_display_name (display name, else the email's local part).
                     'Sellton would have made sam the owner of this deal', '2 owner words');
  PERFORM pg_temp.eq((SELECT COUNT(*) FROM public.tasks WHERE deal_id = v), 0::BIGINT, '2 no task without an owner');
END $$;

-- 3. A no from the only person: the linked deal stays open, a reply_no row (kept open) and one reply_close row and task.
UPDATE public.contacts SET pipeline_stage = 'NOT_INTERESTED', stage_updated_at = NOW()
WHERE id = 'a4740000-0000-4000-8000-000000000002';
DO $$
DECLARE
  v UUID := (SELECT id FROM d WHERE n = 2);
  v_out JSONB;
BEGIN
  PERFORM pg_temp.eq((SELECT stage FROM public.deals WHERE id = v), 'LEAD', '3 not closed');
  PERFORM pg_temp.eq((SELECT closed_at FROM public.deals WHERE id = v), NULL::TIMESTAMPTZ, '3 open');
  PERFORM pg_temp.eq(pg_temp.guard_rows(v, 'reply_close'), 1::BIGINT, '3 reply_close row');
  PERFORM pg_temp.eq(pg_temp.guard_tasks(v, 'reply_close'), 1::BIGINT, '3 owner task');
  PERFORM pg_temp.eq((SELECT title FROM public.deal_activities WHERE deal_id = v AND activity_type = 'decision'),
                     'Sellton would have set this deal to Lost: Ann 2 said no', '3 words');
  PERFORM pg_temp.eq((SELECT (metadata->>'crm_synced')::BOOLEAN FROM public.deal_activities
                      WHERE deal_id = v AND activity_type = 'reply_no'), TRUE, '3 reply_no row');
  v_out := public.crm_deal_reply_no_details('org_crm_guard', 'a4740000-0000-4000-8000-000000000002', 'No thanks.', NULL);
  PERFORM pg_temp.eq(v_out->>'outcome', 'kept_open', '3 details answer kept open');
  PERFORM pg_temp.eq((SELECT close_reason_text FROM public.deals WHERE id = v), NULL::TEXT, '3 no close text');
END $$;

-- The same no again (the person's stage set once more): nothing new.
UPDATE public.contacts SET pipeline_stage = 'CLOSED_LOST', stage_updated_at = NOW()
WHERE id = 'a4740000-0000-4000-8000-000000000002';
SELECT pg_temp.eq(pg_temp.guard_rows((SELECT id FROM d WHERE n = 2), 'reply_close'), 1::BIGINT, '3 once');
SELECT pg_temp.eq(pg_temp.guard_tasks((SELECT id FROM d WHERE n = 2), 'reply_close'), 1::BIGINT, '3 one task');

-- 4. The main person says no while another person of the company is active: the main person stays, one
--    main_contact row; the deal is kept open as before (another person active).
UPDATE public.contacts SET pipeline_stage = 'LEAD', stage_updated_at = NOW() WHERE id = 'b4740000-0000-4000-8000-000000000004';
UPDATE public.contacts SET pipeline_stage = 'NOT_INTERESTED', stage_updated_at = NOW()
WHERE id = 'a4740000-0000-4000-8000-000000000004';
DO $$
DECLARE
  v UUID := (SELECT id FROM d WHERE n = 4);
BEGIN
  PERFORM pg_temp.eq((SELECT primary_contact_id FROM public.deals WHERE id = v),
                     'a4740000-0000-4000-8000-000000000004'::UUID, '4 main person kept');
  -- 2026-12-06 (Borce OK): plan F2, a no hands the deal to the next person on it; never an outside contact.
  -- Ben is not on the deal, so no main_contact guard row names him; nobody is left, so the guard answers as for a close.
  PERFORM pg_temp.eq(pg_temp.guard_rows(v, 'main_contact'), 0::BIGINT, '4 no main_contact row for an outside contact');
  -- 2026-12-06 (Borce OK): plan F2, a no hands the deal to the next person on it; never an outside contact.
  PERFORM pg_temp.eq(pg_temp.guard_rows(v, 'reply_close'), 1::BIGINT, '4 reply_close guard row instead');
  PERFORM pg_temp.eq((SELECT stage FROM public.deals WHERE id = v), 'LEAD', '4 open');
  -- 2026-12-06 (Borce OK): plan F2, a no hands the deal to the next person on it; never an outside contact.
  PERFORM pg_temp.eq((SELECT COUNT(*) FROM public.deal_activities WHERE deal_id = v AND activity_type = 'reply_no'
                      AND (metadata->>'crm_synced')::BOOLEAN), 1::BIGINT, '4 kept open by the link');
END $$;

-- 5. Modal wrote the row first (the same key): SQL writes no second row and no second task.
INSERT INTO public.deal_activities (deal_id, organization_id, activity_type, actor, title, metadata, bumps_last_activity,
                                    source_event_key)
SELECT id, 'org_crm_guard', 'decision', 'system', 'Sellton would have made someone the owner of this deal',
       '{"reason": "crm_sync_guard", "change": "stage"}', FALSE, 'crm_sync_guard:stage:' || id
FROM d WHERE n = 5;
UPDATE public.contacts SET pipeline_stage = 'APPOINTMENT_SCHEDULED', stage_updated_at = NOW()
WHERE id = 'a4740000-0000-4000-8000-000000000005';
SELECT pg_temp.eq((SELECT COUNT(*) FROM public.deal_activities WHERE deal_id = (SELECT id FROM d WHERE n = 5)
                   AND activity_type = 'decision'), 1::BIGINT, '5 one row with the shared key');
SELECT pg_temp.eq((SELECT COUNT(*) FROM public.tasks WHERE deal_id = (SELECT id FROM d WHERE n = 5)), 0::BIGINT, '5 no task');
SELECT pg_temp.eq((SELECT stage FROM public.deals WHERE id = (SELECT id FROM d WHERE n = 5)), 'LEAD', '5 stage kept');

-- 6. Not linked (a disconnected connection, a remotely deleted record, a CSV import): the automation acts as before.
UPDATE public.contacts SET pipeline_stage = 'APPOINTMENT_SCHEDULED', stage_updated_at = NOW()
WHERE id IN ('a4740000-0000-4000-8000-000000000006', 'a4740000-0000-4000-8000-000000000007');
UPDATE public.contacts SET pipeline_stage = 'NOT_INTERESTED', stage_updated_at = NOW()
WHERE id = 'a4740000-0000-4000-8000-000000000008';
DO $$
BEGIN
  PERFORM pg_temp.eq((SELECT stage FROM public.deals WHERE id = (SELECT id FROM d WHERE n = 6)), 'MEETING_BOOKED', '6 disconnected moves');
  PERFORM pg_temp.eq((SELECT stage FROM public.deals WHERE id = (SELECT id FROM d WHERE n = 7)), 'MEETING_BOOKED', '6 deleted moves');
  PERFORM pg_temp.eq((SELECT stage || '/' || closed_by FROM public.deals WHERE id = (SELECT id FROM d WHERE n = 8)),
                     'LOST/reply', '6 csv closes on a no');
  PERFORM pg_temp.eq((SELECT COUNT(*) FROM public.deal_activities WHERE deal_id IN (SELECT id FROM d WHERE n >= 6)
                      AND activity_type = 'decision'), 0::BIGINT, '6 no guard rows');
END $$;

-- 7. A new deal for a company with none is still opened (a new deal is not linked); no projection failed; grants.
INSERT INTO public.companies (id, organization_id, name) VALUES ('c4740000-0000-4000-8000-000000000099', 'org_crm_guard', 'New co');
INSERT INTO public.contacts (id, organization_id, name) VALUES ('a4740000-0000-4000-8000-000000000099', 'org_crm_guard', 'New person');
INSERT INTO public.company_contacts (organization_id, company_id, contact_id)
VALUES ('org_crm_guard', 'c4740000-0000-4000-8000-000000000099', 'a4740000-0000-4000-8000-000000000099');
UPDATE public.contacts SET pipeline_stage = 'LEAD', stage_updated_at = NOW() WHERE id = 'a4740000-0000-4000-8000-000000000099';
DO $$
DECLARE
  v_fn TEXT;
BEGIN
  PERFORM pg_temp.eq((SELECT COUNT(*) FROM public.deals WHERE company_id = 'c4740000-0000-4000-8000-000000000099'),
                     1::BIGINT, '7 new deal opened');
  PERFORM pg_temp.eq((SELECT COUNT(*) FROM public.crm_deal_projection_failures), 0::BIGINT, '7 no projection failure');
  FOREACH v_fn IN ARRAY ARRAY['public.crm_deal_is_synced(TEXT, UUID)',
                              'public.crm_sync_guard_record(public.deals, TEXT, UUID, TEXT)',
                              'public.project_contact_to_crm_deal(UUID)'] LOOP
    PERFORM pg_temp.eq(HAS_FUNCTION_PRIVILEGE('service_role', v_fn, 'EXECUTE'), TRUE, '7 service_role ' || v_fn);
    PERFORM pg_temp.eq(HAS_FUNCTION_PRIVILEGE('authenticated', v_fn, 'EXECUTE'), FALSE, '7 authenticated ' || v_fn);
    PERFORM pg_temp.eq(HAS_FUNCTION_PRIVILEGE('anon', v_fn, 'EXECUTE'), FALSE, '7 anon ' || v_fn);
  END LOOP;
END $$;

ROLLBACK;
\echo 'crm-sync-guard contract passed'
