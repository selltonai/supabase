-- Two pipelines whose follow-ups went on and are not spread yet (one untouched, one half done), one finished. For the rollback
-- suite of 513 only: a disposable database.
INSERT INTO public.organization (id, name) VALUES ('org_rb', 'Rollback');
INSERT INTO public."user" (id, email) VALUES ('u_rb', 'rb@example.com');
INSERT INTO public.user_organizations (user_id, organization_id) VALUES ('u_rb', 'org_rb');
SELECT public.ensure_crm_default_pipeline('org_rb');
SELECT public.create_crm_pipeline('org_rb', 'u_rb', n, 'new_business', '[{"name":"A","meaning":"lead"}]') FROM UNNEST(ARRAY['Half', 'Untouched']) n;
INSERT INTO public.companies (id, organization_id, name)
SELECT ('c5160000-0000-4000-8000-' || LPAD(n::TEXT, 12, '0'))::UUID, 'org_rb', 'Company ' || n FROM GENERATE_SERIES(1, 100) n;
INSERT INTO public.deals (organization_id, company_id, name, stage, owner_user_id, currency, pipeline_id, source_kind, last_activity_at,
                          nurture_enabled, next_nurture_at)
SELECT 'org_rb', ('c5160000-0000-4000-8000-' || LPAD(n::TEXT, 12, '0'))::UUID,
       CASE n WHEN 98 THEN 'Other pipeline' WHEN 99 THEN 'Off' WHEN 100 THEN 'Later' ELSE 'Deal ' || n END, 'LEAD', 'u_rb', 'EUR',
       (SELECT id FROM public.pipelines WHERE organization_id = 'org_rb' AND name = CASE WHEN n = 98 THEN 'Sales' WHEN n <= 50 THEN 'Half' ELSE 'Untouched' END),
       'manual', NOW() - MAKE_INTERVAL(days => 200 - n), n <> 99,
       CASE WHEN n = 100 THEN NOW() + INTERVAL '90 days' WHEN n % 2 = 0 OR n = 99 THEN NOW() - INTERVAL '60 days' END
FROM GENERATE_SERIES(1, 100) n;
SELECT public.set_crm_pipeline_mode('org_rb', id, 'u_rb', 'engage') FROM public.pipelines WHERE organization_id = 'org_rb' AND name IN ('Half', 'Untouched');
SELECT public.set_crm_pipeline_mode('org_rb', id, 'u_rb', 'nurture') FROM public.pipelines WHERE organization_id = 'org_rb' AND name = 'Half';
SELECT public.crm_run_followup_starts(7);
SELECT public.set_crm_pipeline_mode('org_rb', id, 'u_rb', 'nurture') FROM public.pipelines WHERE organization_id = 'org_rb' AND name = 'Untouched';
SET session_replication_role = replica;
UPDATE public.deals SET updated_at = NOW() - INTERVAL '5 days' WHERE organization_id = 'org_rb';
SET session_replication_role = origin;
