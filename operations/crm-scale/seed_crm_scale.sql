-- CRM scale proof seed (DB-13; A to Z plan 9.7 and 9.9, C74). Made-up rows only, every one marked:
--   workspaces 'org_crmscale_0001' to 'org_crmscale_2000' named '[CRM scale] ...', users 'u_crmscale_...',
--   people at example.com.
-- Shape (plan 9.9): 2,000 workspaces, 100,000 deals, 300,000 deal people, 1,000,000 deal activities.
--   One workspace of 20,000 deals (5 owners, two pipelines), nine of 2,000 (two pipelines), 1,990 of about 31.
--   70% open over the six stages, 20% Won, 10% Lost; 70% EUR, 30% USD; created over the last 365 days.
--   Each deal: its own company, three people (the main person and two more), ten activities (deal_created and nine).
--   Open deals carry next_nurture_at in 2030, so nothing is due today and no follow-up is drafted; the check script
--   asks with p_now in 2030.
-- Nothing is queued: deals are source_kind 'import' (467 queues no summary for an import) and any crm_jobs row of a
-- scale workspace is deleted at the end.
-- Run: psql -v ON_ERROR_STOP=1 -f seed_crm_scale.sql, then check_crm_scale.sql, then cleanup_crm_scale.sql.
-- On a shared database prefer run_crm_scale_proof_rolled_back.sql (seed, check and ROLLBACK in one transaction).
-- Needs 459 to 470, 473 and 500 applied (500: the pipeline report without JIT). Contains no BEGIN or COMMIT.

SET statement_timeout = 0;

DO $$
BEGIN
  IF EXISTS (SELECT 1 FROM public.organization WHERE id LIKE 'org\_crmscale\_%') THEN
    RAISE EXCEPTION 'Scale rows exist already: run cleanup_crm_scale.sql first';
  END IF;
END $$;

-- 1. Workspaces, users, members ------------------------------------------------------------------------------------
INSERT INTO public.organization (id, name)
SELECT 'org_crmscale_' || LPAD(w::TEXT, 4, '0'), '[CRM scale] Workspace ' || w
FROM GENERATE_SERIES(1, 2000) w;

INSERT INTO public."user" (id, email)
SELECT 'u_crmscale_' || LPAD(w::TEXT, 4, '0') || '_' || o,
       'scale.owner.' || w || '.' || o || '@example.com'
FROM GENERATE_SERIES(1, 2000) w
CROSS JOIN LATERAL GENERATE_SERIES(1, CASE WHEN w = 1 THEN 5 ELSE 1 END) o;

INSERT INTO public.user_organizations (user_id, organization_id, role)
SELECT u.id, 'org_crmscale_' || SPLIT_PART(u.id, '_', 3), 'admin'
FROM public."user" u
WHERE u.id LIKE 'u\_crmscale\_%';

-- 2. Pipelines: the default "Sales" everywhere, a second one in the ten bigger workspaces ---------------------------
SELECT COUNT(public.ensure_crm_default_pipeline('org_crmscale_' || LPAD(w::TEXT, 4, '0')))
FROM GENERATE_SERIES(1, 2000) w;

SELECT COUNT(public.create_crm_pipeline(
  'org_crmscale_' || LPAD(w::TEXT, 4, '0'), 'u_crmscale_' || LPAD(w::TEXT, 4, '0') || '_1', '[CRM scale] Renewals',
  'renewal', '[{"name":"Check-in","meaning":"lead"},{"name":"Offer","meaning":"presentation"},
               {"name":"Terms","meaning":"negotiation"}]'))
FROM GENERATE_SERIES(1, 10) w;

-- 3. The deal plan ----------------------------------------------------------------------------------------------------
CREATE TEMP TABLE crm_scale_plan AS
WITH n AS (SELECT n FROM GENERATE_SERIES(1, 100000) n),
ws AS (
  SELECT n,
         CASE WHEN n <= 20000 THEN 1
              WHEN n <= 38000 THEN 2 + (n - 20001) / 2000
              ELSE 11 + (n - 38001) % 1990 END AS w
  FROM n
)
SELECT ws.n,
       'org_crmscale_' || LPAD(ws.w::TEXT, 4, '0') AS org,
       'u_crmscale_' || LPAD(ws.w::TEXT, 4, '0') || '_' || CASE WHEN ws.w = 1 THEN 1 + ws.n % 5 ELSE 1 END AS owner,
       ws.w <= 10 AND ws.n % 5 = 0 AS second_pipeline,
       CASE WHEN ws.n % 10 < 7 THEN (ARRAY['LEAD', 'MEETING_REQUESTED', 'MEETING_BOOKED', 'PRESENTATION',
                                           'NEGOTIATION', 'AGREEMENT'])[1 + (ws.n / 10) % 6]
            WHEN ws.n % 10 < 9 THEN 'WON' ELSE 'LOST' END AS stage,
       CASE WHEN ws.n % 10 < 7 THEN 'EUR' WHEN ws.n % 3 = 0 THEN 'USD' ELSE 'EUR' END AS currency,
       ((ws.n * 37) % 120 + 1) * 250 AS amount,
       DATE_TRUNC('second', NOW()) - ((ws.n * 7) % 365 + 1) * INTERVAL '1 day' AS created_at,
       ('5ca1e000-0000-4000-8000-' || LPAD(ws.n::TEXT, 12, '0'))::UUID AS company_id,
       ('5ca1e001-0000-4000-8000-' || LPAD(ws.n::TEXT, 12, '0'))::UUID AS deal_id
FROM ws;

-- 4. Companies, people, links ---------------------------------------------------------------------------------------
INSERT INTO public.companies (id, organization_id, name)
SELECT p.company_id, p.org, '[CRM scale] Company ' || p.n FROM crm_scale_plan p;

INSERT INTO public.contacts (id, organization_id, name, firstname, lastname, email)
SELECT ('5ca1e00' || (1 + k) || '-0000-4000-8000-' || LPAD(p.n::TEXT, 12, '0'))::UUID, p.org,
       'Scale Person ' || p.n || '-' || k, 'Scale', 'Person ' || p.n || '-' || k,
       'scale.person.' || p.n || '.' || k || '@example.com'
FROM crm_scale_plan p
CROSS JOIN GENERATE_SERIES(1, 3) k;

INSERT INTO public.company_contacts (organization_id, company_id, contact_id)
SELECT p.org, p.company_id, ('5ca1e00' || (1 + k) || '-0000-4000-8000-' || LPAD(p.n::TEXT, 12, '0'))::UUID
FROM crm_scale_plan p
CROSS JOIN GENERATE_SERIES(1, 3) k;

-- 5. Deals (closed ones with their close time; 467 writes their records, 465 marks Won companies as customers) -----
INSERT INTO public.deals (id, organization_id, company_id, primary_contact_id, name, stage, owner_user_id, amount,
                          currency, pipeline_id, source_kind, creation_source, created_at, updated_at,
                          stage_updated_at, last_activity_at, closed_at, close_reason_code, nurture_enabled,
                          next_nurture_at)
SELECT p.deal_id, p.org, p.company_id, ('5ca1e002-0000-4000-8000-' || LPAD(p.n::TEXT, 12, '0'))::UUID,
       '[CRM scale] Deal ' || p.n, p.stage, p.owner, p.amount, p.currency,
       CASE WHEN p.second_pipeline THEN (SELECT pl.id FROM public.pipelines pl
                                         WHERE pl.organization_id = p.org AND pl.name = '[CRM scale] Renewals') END,
       'import', 'manual', p.created_at, p.created_at,
       p.created_at + ((p.n % 40) * INTERVAL '1 day'),
       p.created_at + ((p.n % 40) * INTERVAL '1 day'),
       CASE WHEN p.stage IN ('WON', 'LOST')
            THEN LEAST(p.created_at + ((p.n % 90 + 5) * INTERVAL '1 day'), DATE_TRUNC('second', NOW())) END,
       CASE WHEN p.stage = 'WON' THEN 'imported'
            WHEN p.stage = 'LOST' THEN (ARRAY['no_decision', 'went_quiet', 'not_a_fit'])[1 + p.n % 3] END,
       TRUE,
       CASE WHEN p.stage NOT IN ('WON', 'LOST')
            THEN TIMESTAMPTZ '2030-01-01 00:00:00+00' + ((p.n % 365) * INTERVAL '1 day') END
FROM crm_scale_plan p;

-- Two more people per deal (the main person's row comes from 460's trigger): 300,000 deal people.
INSERT INTO public.deal_people (deal_id, organization_id, contact_id, role, added_by)
SELECT p.deal_id, p.org, ('5ca1e00' || (1 + k) || '-0000-4000-8000-' || LPAD(p.n::TEXT, 12, '0'))::UUID,
       CASE k WHEN 2 THEN 'champion' ELSE 'decision_maker' END, 'import'
FROM crm_scale_plan p
CROSS JOIN GENERATE_SERIES(2, 3) k;

-- 6. Nine more activities per deal (deal_created came from 349's audit): 1,000,000 in all ---------------------------
INSERT INTO public.deal_activities (deal_id, organization_id, activity_type, actor, contact_id, title, metadata,
                                    bumps_last_activity, created_at)
SELECT p.deal_id, p.org,
       (ARRAY['email_out', 'email_in', 'linkedin_out', 'linkedin_in', 'note', 'task_created', 'task_completed',
              'email_out', 'email_in'])[k],
       'system', ('5ca1e002-0000-4000-8000-' || LPAD(p.n::TEXT, 12, '0'))::UUID,
       '[CRM scale] activity ' || k,
       CASE WHEN k IN (2, 9) THEN '{"sentiment": "POSITIVE"}'::JSONB ELSE '{}'::JSONB END,
       FALSE,
       LEAST(p.created_at + (k * 4 + p.n % 4) * INTERVAL '1 day', DATE_TRUNC('second', NOW()))
FROM crm_scale_plan p
CROSS JOIN GENERATE_SERIES(1, 9) k;

-- Health facts on the deal row (plan 9.5: the board never opens activities).
UPDATE public.deals d
SET last_inbound_at = LEAST(d.created_at + INTERVAL '8 days', NOW()),
    last_outbound_at = LEAST(d.created_at + INTERVAL '32 days', NOW()),
    last_activity_at = LEAST(d.created_at + INTERVAL '36 days', NOW()),
    people_engaged = 1 + (('x' || SUBSTR(d.id::TEXT, 33, 4))::BIT(16)::INTEGER % 3),
    last_reply_sentiment = 'POSITIVE'
WHERE d.organization_id LIKE 'org\_crmscale\_%';

-- 7. Nothing queued, statistics fresh ---------------------------------------------------------------------------------
DROP TABLE crm_scale_plan;
DELETE FROM public.crm_jobs j WHERE j.organization_id LIKE 'org\_crmscale\_%';

-- The stage medians of every pipeline, as M's nightly job keeps them (468): without them pipeline_stage_stats is
-- empty and the health and report reads would be measured on a table production never has empty.
SELECT COUNT(public.refresh_crm_stage_stats(p.organization_id, p.id))
FROM public.pipelines p
WHERE p.organization_id LIKE 'org\_crmscale\_%';

ANALYZE public.deals;
ANALYZE public.deal_people;
ANALYZE public.deal_activities;
ANALYZE public.deal_records;
ANALYZE public.companies;
ANALYZE public.contacts;
ANALYZE public.company_contacts;
ANALYZE public.pipelines;
ANALYZE public.pipeline_stages;
ANALYZE public.pipeline_stage_stats;

SELECT
  (SELECT COUNT(*) FROM public.organization WHERE id LIKE 'org\_crmscale\_%') AS workspaces,
  (SELECT COUNT(*) FROM public.deals WHERE organization_id LIKE 'org\_crmscale\_%') AS deals,
  (SELECT COUNT(*) FROM public.deal_people WHERE organization_id LIKE 'org\_crmscale\_%') AS deal_people,
  (SELECT COUNT(*) FROM public.deal_activities WHERE organization_id LIKE 'org\_crmscale\_%') AS activities,
  (SELECT COUNT(*) FROM public.deal_records WHERE organization_id LIKE 'org\_crmscale\_%') AS records;
