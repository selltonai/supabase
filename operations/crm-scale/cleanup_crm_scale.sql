-- Removes every row of the CRM scale proof (DB-13): the workspaces 'org_crmscale_%' and all that hangs on them
-- (deals, people, activities, records, pipelines, rollups, jobs by ON DELETE CASCADE from organization), the users
-- 'u_crmscale_%' and their memberships. Touches no other row. Prints what is left (all zero).
SET statement_timeout = 0;

DELETE FROM public.crm_jobs WHERE organization_id LIKE 'org\_crmscale\_%';
DELETE FROM public.deals WHERE organization_id LIKE 'org\_crmscale\_%';
DELETE FROM public.company_contacts WHERE organization_id LIKE 'org\_crmscale\_%';
DELETE FROM public.contacts WHERE organization_id LIKE 'org\_crmscale\_%';
DELETE FROM public.companies WHERE organization_id LIKE 'org\_crmscale\_%';
DELETE FROM public.user_organizations WHERE organization_id LIKE 'org\_crmscale\_%';
DELETE FROM public.organization WHERE id LIKE 'org\_crmscale\_%';
DELETE FROM public."user" WHERE id LIKE 'u\_crmscale\_%';

SELECT
  (SELECT COUNT(*) FROM public.organization WHERE id LIKE 'org\_crmscale\_%') AS workspaces,
  (SELECT COUNT(*) FROM public.deals WHERE organization_id LIKE 'org\_crmscale\_%') AS deals,
  (SELECT COUNT(*) FROM public.deal_activities WHERE organization_id LIKE 'org\_crmscale\_%') AS activities,
  (SELECT COUNT(*) FROM public.contacts WHERE organization_id LIKE 'org\_crmscale\_%') AS people,
  (SELECT COUNT(*) FROM public."user" WHERE id LIKE 'u\_crmscale\_%') AS users;
