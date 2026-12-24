-- Deals as production has them before 456: one open deal per company, no pipeline. org_old_big: 300 open quiet deals, every
-- fifth without a main person, and 20 closed ones. org_old_small: 5. org_old_quiet_off: 4 whose own switch is off.
-- org_old_running: 3, whose follow-ups will run before 577. A disposable database only.
INSERT INTO public.organization (id, name) VALUES
  ('org_old_big', 'Old big'), ('org_old_small', 'Old small'), ('org_old_quiet_off', 'Old off'), ('org_old_running', 'Old running');
CREATE TABLE public.t577_seed AS
SELECT o.org, n, gen_random_uuid() AS company_id, gen_random_uuid() AS contact_id, gen_random_uuid() AS deal_id
FROM (VALUES ('org_old_big', 320), ('org_old_small', 5), ('org_old_quiet_off', 4), ('org_old_running', 3)) o(org, total)
CROSS JOIN LATERAL GENERATE_SERIES(1, o.total) n;
INSERT INTO public.companies (id, organization_id, name) SELECT company_id, org, org || ' ' || n FROM public.t577_seed;
INSERT INTO public.contacts (id, organization_id, name) SELECT contact_id, org, 'Person ' || n FROM public.t577_seed;
INSERT INTO public.company_contacts (organization_id, company_id, contact_id) SELECT org, company_id, contact_id FROM public.t577_seed;
INSERT INTO public.deals (id, organization_id, company_id, primary_contact_id, name, stage, nurture_enabled, closed_at,
                          last_activity_at, created_at, updated_at)
SELECT deal_id, org, company_id, CASE WHEN n % 5 <> 0 THEN contact_id END, 'Deal ' || n,
       CASE WHEN n > 300 THEN 'LOST' WHEN n % 3 = 0 THEN 'MEETING_BOOKED' WHEN n % 3 = 1 THEN 'LEAD' ELSE 'PRESENTATION' END,
       org <> 'org_old_quiet_off', CASE WHEN n > 300 THEN NOW() - INTERVAL '30 days' END,
       NOW() - MAKE_INTERVAL(days => 14 + n), NOW() - INTERVAL '400 days', NOW() - INTERVAL '20 days'
FROM public.t577_seed;
