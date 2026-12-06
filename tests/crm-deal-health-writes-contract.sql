\set ON_ERROR_STOP on

-- 476: deal_activities inserts write the deal's last_inbound_at, last_reply_sentiment, people_engaged and
-- last_outbound_at in 349's one bump UPDATE; a non-bumping row keeps updated_at; a failed health write never blocks
-- the insert; the migration's backfill filled the seed of tests/fixtures/crm-health-backfill-seed.sql.
-- Run with tests/run-crm-health-writes-contract.sh. Everything rolls back.
BEGIN;

CREATE FUNCTION pg_temp.eq(p_got ANYELEMENT, p_want ANYELEMENT, p_what TEXT) RETURNS VOID
LANGUAGE plpgsql AS $$
BEGIN
  IF p_got IS DISTINCT FROM p_want THEN
    RAISE EXCEPTION '%: got %, want %', p_what, p_got, p_want;
  END IF;
END;
$$;

-- 0. The backfill of the migration (the seed was written before 476, while only 349's trigger ran).
DO $$
DECLARE
  d RECORD;
BEGIN
  SELECT * INTO d FROM public.deals WHERE id = 'd4760000-0000-4000-8000-0000000000a1';
  PERFORM pg_temp.eq(d.last_inbound_at, TIMESTAMPTZ '2026-11-18 10:00:00+00', '0 S1 last_inbound_at = the newest reply');
  PERFORM pg_temp.eq(d.last_reply_sentiment, 'negative', '0 S1 sentiment of the newest reply, lower case');
  PERFORM pg_temp.eq(d.people_engaged, 2, '0 S1 two people replied');
  PERFORM pg_temp.eq(d.last_outbound_at, TIMESTAMPTZ '2026-11-16 10:00:00+00', '0 S1 last_outbound_at');
  PERFORM pg_temp.eq(d.updated_at, TIMESTAMPTZ '2026-11-01 00:00:00+00', '0 S1 updated_at kept by the backfill');

  SELECT * INTO d FROM public.deals WHERE id = 'd4760000-0000-4000-8000-0000000000a2';
  PERFORM pg_temp.eq(d.last_inbound_at, NULL::TIMESTAMPTZ, '0 S2 no reply');
  PERFORM pg_temp.eq(d.people_engaged, 0, '0 S2 nobody engaged');
  PERFORM pg_temp.eq(d.last_outbound_at, TIMESTAMPTZ '2026-11-17 10:00:00+00', '0 S2 LinkedIn message out');
  PERFORM pg_temp.eq(d.updated_at, TIMESTAMPTZ '2026-11-01 00:00:00+00', '0 S2 updated_at kept');

  SELECT * INTO d FROM public.deals WHERE id = 'd4760000-0000-4000-8000-0000000000a3';
  PERFORM pg_temp.eq(d.last_inbound_at, NULL::TIMESTAMPTZ, '0 S3 untouched');
  PERFORM pg_temp.eq(d.last_outbound_at, NULL::TIMESTAMPTZ, '0 S3 untouched');
  PERFORM pg_temp.eq(d.updated_at, TIMESTAMPTZ '2026-11-01 00:00:00+00', '0 S3 updated_at kept');
END $$;

INSERT INTO public.organization (id, name) VALUES ('org_crm_hw_a', 'Health A');
INSERT INTO public.companies (id, organization_id, name)
SELECT ('c4760000-0000-4000-8000-0000000000' || LPAD(n::TEXT, 2, '0'))::UUID, 'org_crm_hw_a', 'Co ' || n
FROM GENERATE_SERIES(1, 4) n;
INSERT INTO public.contacts (id, organization_id, name) VALUES
  ('a4760000-0000-4000-8000-000000000001', 'org_crm_hw_a', 'Ann One'),
  ('a4760000-0000-4000-8000-000000000002', 'org_crm_hw_a', 'Ben Two'),
  ('a4760000-0000-4000-8000-000000000003', 'org_crm_hw_a', 'Cleo Three');
INSERT INTO public.company_contacts (organization_id, company_id, contact_id) VALUES
  ('org_crm_hw_a', 'c4760000-0000-4000-8000-000000000001', 'a4760000-0000-4000-8000-000000000001'),
  ('org_crm_hw_a', 'c4760000-0000-4000-8000-000000000001', 'a4760000-0000-4000-8000-000000000002'),
  ('org_crm_hw_a', 'c4760000-0000-4000-8000-000000000002', 'a4760000-0000-4000-8000-000000000003');

-- D1 bumping replies; D2 non-bumping rows; D3 the failure case; D4 never gets a health row.
INSERT INTO public.deals (id, organization_id, company_id, name, stage, source_kind, created_at)
SELECT ('d4760000-0000-4000-8000-0000000000' || LPAD(n::TEXT, 2, '0'))::UUID, 'org_crm_hw_a',
       ('c4760000-0000-4000-8000-0000000000' || LPAD(n::TEXT, 2, '0'))::UUID, 'Deal ' || n, 'LEAD', 'import',
       NOW() - INTERVAL '60 days'
FROM GENERATE_SERIES(1, 4) n;
-- An old updated_at and last_activity_at (NOW() is one value in this transaction), written past 349's trigger.
ALTER TABLE public.deals DISABLE TRIGGER trg_prepare_crm_deal_update;
UPDATE public.deals SET updated_at = TIMESTAMPTZ '2026-11-01 00:00:00+00', last_activity_at = TIMESTAMPTZ '2026-11-01 00:00:00+00'
WHERE organization_id = 'org_crm_hw_a';
ALTER TABLE public.deals ENABLE TRIGGER trg_prepare_crm_deal_update;

-- 1. A bumping reply: health written, last_activity_at bumped, updated_at moves (a touch, as 349 always did).
DO $$
DECLARE
  d RECORD;
BEGIN
  INSERT INTO public.deal_activities (deal_id, organization_id, activity_type, contact_id, title, metadata, bumps_last_activity, created_at)
  VALUES ('d4760000-0000-4000-8000-000000000001', 'org_crm_hw_a', 'email_in', 'a4760000-0000-4000-8000-000000000001',
          'Email reply received', '{"sentiment": " POSITIVE ", "classification": "REAL_PERSON"}', TRUE, NOW() - INTERVAL '5 days');
  SELECT * INTO d FROM public.deals WHERE id = 'd4760000-0000-4000-8000-000000000001';
  PERFORM pg_temp.eq(d.last_inbound_at, NOW() - INTERVAL '5 days', '1 last_inbound_at');
  PERFORM pg_temp.eq(d.last_reply_sentiment, 'positive', '1 sentiment trimmed, lower case');
  PERFORM pg_temp.eq(d.people_engaged, 1, '1 one person');
  PERFORM pg_temp.eq(d.last_outbound_at, NULL::TIMESTAMPTZ, '1 no outbound');
  PERFORM pg_temp.eq(d.last_activity_at, NOW() - INTERVAL '5 days', '1 last_activity_at bumped');
  PERFORM pg_temp.eq(d.updated_at, NOW(), '1 a bumping row moves updated_at');
END $$;

-- 2. An older reply of a second person: timestamps never go back, the newer sentiment stays, two people.
DO $$
DECLARE
  d RECORD;
BEGIN
  INSERT INTO public.deal_activities (deal_id, organization_id, activity_type, contact_id, title, metadata, bumps_last_activity, created_at)
  VALUES ('d4760000-0000-4000-8000-000000000001', 'org_crm_hw_a', 'linkedin_in', 'a4760000-0000-4000-8000-000000000002',
          'Linkedin reply received', '{"sentiment": "NEGATIVE"}', TRUE, NOW() - INTERVAL '10 days');
  SELECT * INTO d FROM public.deals WHERE id = 'd4760000-0000-4000-8000-000000000001';
  PERFORM pg_temp.eq(d.last_inbound_at, NOW() - INTERVAL '5 days', '2 last_inbound_at not moved back');
  PERFORM pg_temp.eq(d.last_reply_sentiment, 'positive', '2 an older reply leaves the sentiment');
  PERFORM pg_temp.eq(d.people_engaged, 2, '2 two people');
  PERFORM pg_temp.eq(d.last_activity_at, NOW() - INTERVAL '5 days', '2 last_activity_at not moved back');
END $$;

-- 3. A newer reply of the first person without a sentiment: the newest reply decides (NULL), still two people.
DO $$
DECLARE
  d RECORD;
BEGIN
  INSERT INTO public.deal_activities (deal_id, organization_id, activity_type, contact_id, title, metadata, bumps_last_activity, created_at)
  VALUES ('d4760000-0000-4000-8000-000000000001', 'org_crm_hw_a', 'email_in', 'a4760000-0000-4000-8000-000000000001',
          'Email reply received', '{"sentiment": ""}', TRUE, NOW() - INTERVAL '1 day');
  SELECT * INTO d FROM public.deals WHERE id = 'd4760000-0000-4000-8000-000000000001';
  PERFORM pg_temp.eq(d.last_inbound_at, NOW() - INTERVAL '1 day', '3 last_inbound_at forward');
  PERFORM pg_temp.eq(d.last_reply_sentiment, NULL::TEXT, '3 the newest reply carries no sentiment');
  PERFORM pg_temp.eq(d.people_engaged, 2, '3 still two distinct people');
END $$;

-- 4. Outbound: forward only; a reply without a contact counts no person.
DO $$
DECLARE
  d RECORD;
BEGIN
  INSERT INTO public.deal_activities (deal_id, organization_id, activity_type, title, bumps_last_activity, created_at)
  VALUES ('d4760000-0000-4000-8000-000000000001', 'org_crm_hw_a', 'email_out', 'Email sent', TRUE, NOW() - INTERVAL '2 days'),
         ('d4760000-0000-4000-8000-000000000001', 'org_crm_hw_a', 'linkedin_out', 'LinkedIn sent', TRUE, NOW() - INTERVAL '3 days'),
         ('d4760000-0000-4000-8000-000000000001', 'org_crm_hw_a', 'email_in', 'Email reply received', TRUE, NOW() - INTERVAL '4 days');
  SELECT * INTO d FROM public.deals WHERE id = 'd4760000-0000-4000-8000-000000000001';
  PERFORM pg_temp.eq(d.last_outbound_at, NOW() - INTERVAL '2 days', '4 last_outbound_at, newest of two');
  PERFORM pg_temp.eq(d.people_engaged, 2, '4 a reply without a contact adds no person');
  PERFORM pg_temp.eq(d.last_inbound_at, NOW() - INTERVAL '1 day', '4 last_inbound_at kept');
END $$;

-- 5. Non-bumping rows (D2): health written, updated_at and last_activity_at kept, the switch put back as it was.
DO $$
DECLARE
  d RECORD;
BEGIN
  PERFORM set_config('app.crm_keep_updated_at', '', TRUE);
  INSERT INTO public.deal_activities (deal_id, organization_id, activity_type, contact_id, title, metadata, bumps_last_activity, created_at)
  VALUES ('d4760000-0000-4000-8000-000000000002', 'org_crm_hw_a', 'linkedin_in', 'a4760000-0000-4000-8000-000000000003',
          'Linkedin reply received', '{"sentiment": "VERY_POSITIVE"}', FALSE, NOW() - INTERVAL '6 days');
  PERFORM pg_temp.eq(current_setting('app.crm_keep_updated_at', TRUE), '', '5 switch put back to empty');
  SELECT * INTO d FROM public.deals WHERE id = 'd4760000-0000-4000-8000-000000000002';
  PERFORM pg_temp.eq(d.last_inbound_at, NOW() - INTERVAL '6 days', '5 last_inbound_at');
  PERFORM pg_temp.eq(d.last_reply_sentiment, 'very_positive', '5 sentiment');
  PERFORM pg_temp.eq(d.people_engaged, 1, '5 one person');
  PERFORM pg_temp.eq(d.updated_at, TIMESTAMPTZ '2026-11-01 00:00:00+00', '5 a non-bumping row keeps updated_at');
  PERFORM pg_temp.eq(d.last_activity_at, TIMESTAMPTZ '2026-11-01 00:00:00+00', '5 a non-bumping row keeps last_activity_at');

  -- A caller that had the switch on keeps it on.
  PERFORM set_config('app.crm_keep_updated_at', 'on', TRUE);
  INSERT INTO public.deal_activities (deal_id, organization_id, activity_type, title, bumps_last_activity, created_at)
  VALUES ('d4760000-0000-4000-8000-000000000002', 'org_crm_hw_a', 'email_out', 'Email sent', FALSE, NOW() - INTERVAL '7 days');
  PERFORM pg_temp.eq(current_setting('app.crm_keep_updated_at', TRUE), 'on', '5 switch left on for the caller');
  PERFORM set_config('app.crm_keep_updated_at', '', TRUE);
  SELECT * INTO d FROM public.deals WHERE id = 'd4760000-0000-4000-8000-000000000002';
  PERFORM pg_temp.eq(d.last_outbound_at, NOW() - INTERVAL '7 days', '5 last_outbound_at');
  PERFORM pg_temp.eq(d.updated_at, TIMESTAMPTZ '2026-11-01 00:00:00+00', '5 updated_at still kept');
END $$;

-- 6. Other types change no health column (a note, a reply_no, a non-bumping note keeps updated_at as before).
DO $$
DECLARE
  d RECORD;
BEGIN
  INSERT INTO public.deal_activities (deal_id, organization_id, activity_type, contact_id, title, metadata, bumps_last_activity, created_at)
  VALUES ('d4760000-0000-4000-8000-000000000004', 'org_crm_hw_a', 'note', NULL, 'A note', '{}', FALSE, NOW()),
         ('d4760000-0000-4000-8000-000000000004', 'org_crm_hw_a', 'reply_no', NULL, 'Someone said no', '{"sentiment": "NEGATIVE"}', FALSE, NOW());
  SELECT * INTO d FROM public.deals WHERE id = 'd4760000-0000-4000-8000-000000000004';
  PERFORM pg_temp.eq(d.last_inbound_at, NULL::TIMESTAMPTZ, '6 no inbound from a note or reply_no');
  PERFORM pg_temp.eq(d.last_reply_sentiment, NULL::TEXT, '6 no sentiment');
  PERFORM pg_temp.eq(d.people_engaged, 0, '6 nobody');
  PERFORM pg_temp.eq(d.updated_at, TIMESTAMPTZ '2026-11-01 00:00:00+00', '6 nothing written');
END $$;

-- 7. A failing health write never blocks the insert; 349's bump still runs; the switch is back after a failure.
CREATE FUNCTION pg_temp.refuse_health() RETURNS TRIGGER LANGUAGE plpgsql AS $$
BEGIN
  IF NEW.last_inbound_at IS DISTINCT FROM OLD.last_inbound_at OR NEW.last_outbound_at IS DISTINCT FROM OLD.last_outbound_at THEN
    RAISE EXCEPTION 'health write refused for the test';
  END IF;
  RETURN NEW;
END;
$$;
CREATE TRIGGER zz_refuse_health BEFORE UPDATE ON public.deals FOR EACH ROW EXECUTE FUNCTION pg_temp.refuse_health();
DO $$
DECLARE
  d RECORD;
  n INTEGER;
BEGIN
  INSERT INTO public.deal_activities (deal_id, organization_id, activity_type, title, metadata, bumps_last_activity, created_at)
  VALUES ('d4760000-0000-4000-8000-000000000003', 'org_crm_hw_a', 'email_in', 'Email reply received', '{"sentiment": "NEGATIVE"}', TRUE, NOW() - INTERVAL '2 days');
  SELECT COUNT(*) INTO n FROM public.deal_activities WHERE deal_id = 'd4760000-0000-4000-8000-000000000003' AND activity_type = 'email_in';
  PERFORM pg_temp.eq(n, 1, '7 the activity was stored');
  SELECT * INTO d FROM public.deals WHERE id = 'd4760000-0000-4000-8000-000000000003';
  PERFORM pg_temp.eq(d.last_inbound_at, NULL::TIMESTAMPTZ, '7 the health write was refused');
  PERFORM pg_temp.eq(d.last_reply_sentiment, NULL::TEXT, '7 no sentiment written');
  PERFORM pg_temp.eq(d.last_activity_at, NOW() - INTERVAL '2 days', '7 349 bump ran as the fallback');

  PERFORM set_config('app.crm_keep_updated_at', '', TRUE);
  INSERT INTO public.deal_activities (deal_id, organization_id, activity_type, title, bumps_last_activity, created_at)
  VALUES ('d4760000-0000-4000-8000-000000000003', 'org_crm_hw_a', 'email_out', 'Email sent', FALSE, NOW() - INTERVAL '1 day');
  PERFORM pg_temp.eq(current_setting('app.crm_keep_updated_at', TRUE), '', '7 switch back after a failed write');
  SELECT * INTO d FROM public.deals WHERE id = 'd4760000-0000-4000-8000-000000000003';
  PERFORM pg_temp.eq(d.last_outbound_at, NULL::TIMESTAMPTZ, '7 outbound refused too');
  PERFORM pg_temp.eq(d.last_activity_at, NOW() - INTERVAL '2 days', '7 a non-bumping row bumps nothing');
END $$;
DROP TRIGGER zz_refuse_health ON public.deals;

-- 8. 468 reads what 476 wrote: D1 counts from the reply, not from creation 60 days ago.
DO $$
DECLARE
  h RECORD;
BEGIN
  SELECT * INTO h FROM public.crm_deal_health('org_crm_hw_a', ARRAY['d4760000-0000-4000-8000-000000000001'::UUID]);
  PERFORM pg_temp.eq(h.facts->>'two_way_from', 'reply', '8 two_way_from reply');
  PERFORM pg_temp.eq((h.facts->>'days_since_two_way')::NUMERIC, 1.0, '8 one day since the reply');
  PERFORM pg_temp.eq((h.facts->>'days_since_outbound')::NUMERIC, 2.0, '8 two days since outbound');
  PERFORM pg_temp.eq((h.facts->>'people_engaged')::INTEGER, 2, '8 people engaged');
  PERFORM pg_temp.eq(h.state, 'on_track', '8 a deal with a reply yesterday is on track');

  SELECT * INTO h FROM public.crm_deal_health('org_crm_hw_a', ARRAY['d4760000-0000-4000-8000-000000000004'::UUID]);
  PERFORM pg_temp.eq(h.facts->>'two_way_from', 'created', '8 a deal with no reply counts from creation');
END $$;

ROLLBACK;
\echo 'crm-deal-health-writes-contract passed'
