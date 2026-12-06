-- Seed for 476's backfill (tests/run-crm-health-writes-contract.sh applies it after 468 and BEFORE 476, so the
-- activities exist while only 349's trigger runs, and 476's own backfill is what fills the health columns).
-- Workspace org_crm_hb_seed. Checked by tests/crm-deal-health-writes-contract.sql, section 0.
INSERT INTO public.organization (id, name) VALUES ('org_crm_hb_seed', 'Health backfill seed');
INSERT INTO public.companies (id, organization_id, name) VALUES
  ('c4760000-0000-4000-8000-0000000000a1', 'org_crm_hb_seed', 'Seed co 1'),
  ('c4760000-0000-4000-8000-0000000000a2', 'org_crm_hb_seed', 'Seed co 2'),
  ('c4760000-0000-4000-8000-0000000000a3', 'org_crm_hb_seed', 'Seed co 3');
INSERT INTO public.contacts (id, organization_id, name) VALUES
  ('a4760000-0000-4000-8000-0000000000a1', 'org_crm_hb_seed', 'Seed One'),
  ('a4760000-0000-4000-8000-0000000000a2', 'org_crm_hb_seed', 'Seed Two');
INSERT INTO public.company_contacts (organization_id, company_id, contact_id) VALUES
  ('org_crm_hb_seed', 'c4760000-0000-4000-8000-0000000000a1', 'a4760000-0000-4000-8000-0000000000a1'),
  ('org_crm_hb_seed', 'c4760000-0000-4000-8000-0000000000a1', 'a4760000-0000-4000-8000-0000000000a2');

-- S1 replies from two people and one email out; S2 only a LinkedIn message out; S3 no activity.
INSERT INTO public.deals (id, organization_id, company_id, name, stage, source_kind) VALUES
  ('d4760000-0000-4000-8000-0000000000a1', 'org_crm_hb_seed', 'c4760000-0000-4000-8000-0000000000a1', 'Seed S1', 'LEAD', 'import'),
  ('d4760000-0000-4000-8000-0000000000a2', 'org_crm_hb_seed', 'c4760000-0000-4000-8000-0000000000a2', 'Seed S2', 'LEAD', 'import'),
  ('d4760000-0000-4000-8000-0000000000a3', 'org_crm_hb_seed', 'c4760000-0000-4000-8000-0000000000a3', 'Seed S3', 'LEAD', 'import');

INSERT INTO public.deal_activities (deal_id, organization_id, activity_type, contact_id, title, metadata, bumps_last_activity, created_at)
VALUES
  ('d4760000-0000-4000-8000-0000000000a1', 'org_crm_hb_seed', 'email_in', 'a4760000-0000-4000-8000-0000000000a1',
   'Email reply received', '{"sentiment": "POSITIVE"}', TRUE, '2026-11-14 10:00:00+00'),
  ('d4760000-0000-4000-8000-0000000000a1', 'org_crm_hb_seed', 'linkedin_in', 'a4760000-0000-4000-8000-0000000000a2',
   'Linkedin reply received', '{"sentiment": "NEGATIVE"}', TRUE, '2026-11-18 10:00:00+00'),
  ('d4760000-0000-4000-8000-0000000000a1', 'org_crm_hb_seed', 'email_out', NULL,
   'Email sent', '{}', TRUE, '2026-11-16 10:00:00+00'),
  ('d4760000-0000-4000-8000-0000000000a2', 'org_crm_hb_seed', 'linkedin_out', NULL,
   'LinkedIn message sent', '{}', TRUE, '2026-11-17 10:00:00+00');

-- An old updated_at on the seed deals, past 349's trigger, so the suite can see that the backfill kept it.
ALTER TABLE public.deals DISABLE TRIGGER trg_prepare_crm_deal_update;
UPDATE public.deals SET updated_at = TIMESTAMPTZ '2026-11-01 00:00:00+00' WHERE organization_id = 'org_crm_hb_seed';
ALTER TABLE public.deals ENABLE TRIGGER trg_prepare_crm_deal_update;
