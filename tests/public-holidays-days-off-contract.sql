\set ON_ERROR_STOP on

-- 574: public_holidays, workspace_days_off and the two holiday settings. A disposable database only; everything rolls back.
BEGIN;

CREATE FUNCTION pg_temp.is(p_ok BOOLEAN, p_what TEXT) RETURNS VOID LANGUAGE plpgsql AS $$
BEGIN
  IF p_ok IS NOT TRUE THEN RAISE EXCEPTION 'failed: %', p_what; END IF;
END;
$$;

-- A statement that must be refused with this SQLSTATE, without ending the transaction.
CREATE FUNCTION pg_temp.refused(p_sql TEXT, p_state TEXT) RETURNS BOOLEAN LANGUAGE plpgsql AS $$
BEGIN
  EXECUTE p_sql;
  RETURN FALSE;
EXCEPTION WHEN others THEN
  IF SQLSTATE <> p_state THEN RAISE EXCEPTION 'refused with % (%), expected %', SQLSTATE, SQLERRM, p_state; END IF;
  RETURN TRUE;
END;
$$;

-- ---------- off by default ----------
SELECT pg_temp.is((SELECT count(*) FROM public.public_holidays) = 0, 'no holiday is seeded');
SELECT pg_temp.is((SELECT count(*) FROM public.workspace_days_off) = 0, 'no day off is seeded');
SELECT pg_temp.is((SELECT bool_and(NOT holidays_enabled AND holiday_countries = '{}') AND count(*) = 2
                     FROM public.organization_settings WHERE organization_id LIKE 'org_h574_%'),
                  'workspaces from before the migration: switch off, no country');

-- ---------- the settings ----------
UPDATE public.organization_settings SET holidays_enabled = TRUE, holiday_countries = ARRAY['DE','AT']
 WHERE organization_id = 'org_h574_a';
SELECT pg_temp.is((SELECT holiday_countries = ARRAY['DE','AT'] FROM public.organization_settings
                    WHERE organization_id = 'org_h574_a'), 'two countries are kept in order');
SELECT pg_temp.is(pg_temp.refused($q$UPDATE public.organization_settings SET holiday_countries = ARRAY['de']$q$, '23514'),
                  'small letters refused');
SELECT pg_temp.is(pg_temp.refused($q$UPDATE public.organization_settings SET holiday_countries = ARRAY['Germany']$q$, '23514'),
                  'a name refused');
SELECT pg_temp.is(pg_temp.refused($q$UPDATE public.organization_settings SET holiday_countries = ARRAY['DE,AT']$q$, '23514'),
                  'two codes in one entry refused');
SELECT pg_temp.is(pg_temp.refused($q$UPDATE public.organization_settings SET holiday_countries = ARRAY['']$q$, '23514'),
                  'an empty entry refused');
SELECT pg_temp.is(pg_temp.refused($q$UPDATE public.organization_settings SET holiday_countries = ARRAY['DE', NULL]$q$, '23514'),
                  'an unset entry refused');
SELECT pg_temp.is(pg_temp.refused($q$UPDATE public.organization_settings SET holiday_countries = NULL$q$, '23502'),
                  'the list itself is never unset');

-- ---------- public_holidays ----------
INSERT INTO public.public_holidays (country_code, holiday_date, name) VALUES
  ('DE', '2027-01-01', 'New Year''s Day'), ('AT', '2027-01-01', 'New Year''s Day'), ('DE', '2027-10-03', 'German Unity Day');
SELECT pg_temp.is((SELECT bool_and(holiday_type = 'public' AND filled_at IS NOT NULL) FROM public.public_holidays),
                  'type and filled_at have defaults');
-- The fill runs again: the same row is updated, never doubled.
INSERT INTO public.public_holidays (country_code, holiday_date, name, filled_at)
VALUES ('DE', '2027-01-01', 'New Year''s Day', '2027-02-01Z')
ON CONFLICT (country_code, holiday_date, name) DO UPDATE SET filled_at = EXCLUDED.filled_at;
SELECT pg_temp.is((SELECT count(*) = 1 AND max(filled_at) = '2027-02-01Z' FROM public.public_holidays
                    WHERE country_code = 'DE' AND holiday_date = '2027-01-01'), 'a second fill updates the row');
INSERT INTO public.public_holidays (country_code, holiday_date, name) VALUES ('DE', '2027-01-01', 'Another name');
SELECT pg_temp.is((SELECT count(*) FROM public.public_holidays WHERE country_code = 'DE' AND holiday_date = '2027-01-01') = 2,
                  'two holidays may share a day');
SELECT pg_temp.is(pg_temp.refused($q$INSERT INTO public.public_holidays (country_code, holiday_date, name)
  VALUES ('de', '2027-01-01', 'x')$q$, '23514'), 'a code in small letters refused');
SELECT pg_temp.is(pg_temp.refused($q$INSERT INTO public.public_holidays (country_code, holiday_date, name)
  VALUES ('DE', '2027-01-01', ' ')$q$, '23514'), 'a blank name refused');

-- ---------- workspace_days_off ----------
INSERT INTO public.workspace_days_off (organization_id, start_date, end_date, name, created_by)
VALUES ('org_h574_a', '2026-12-24', '2027-01-03', 'Christmas break', 'user_1'),
       ('org_h574_a', '2027-05-07', '2027-05-07', 'Offsite', NULL),
       ('org_h574_b', '2027-05-07', '2027-05-07', 'Company day', NULL);
SELECT pg_temp.is((SELECT bool_and(source = 'manual' AND created_at IS NOT NULL AND updated_at IS NOT NULL)
                     FROM public.workspace_days_off), 'source and times have defaults');
SELECT pg_temp.is((SELECT string_agg(name, ',') FROM public.workspace_days_off WHERE organization_id = 'org_h574_a'
                     AND start_date <= '2027-01-01' AND end_date >= '2027-01-01') = 'Christmas break',
                  'a range over the year end holds New Year');
SELECT pg_temp.is(pg_temp.refused($q$INSERT INTO public.workspace_days_off (organization_id, start_date, end_date, name)
  VALUES ('org_h574_a', '2027-05-07', '2027-05-06', 'x')$q$, '23514'), 'an end before the start refused');
SELECT pg_temp.is(pg_temp.refused($q$INSERT INTO public.workspace_days_off (organization_id, start_date, end_date, name)
  VALUES ('org_h574_a', '2027-05-07', '2027-05-07', '  ')$q$, '23514'), 'a blank name refused');
SELECT pg_temp.is(pg_temp.refused($q$INSERT INTO public.workspace_days_off (organization_id, start_date, end_date, name, source)
  VALUES ('org_h574_a', '2027-05-07', '2027-05-07', 'x', 'crm')$q$, '23514'), 'another source refused');
SELECT pg_temp.is(pg_temp.refused($q$INSERT INTO public.workspace_days_off (organization_id, start_date, end_date, name)
  VALUES ('org_h574_missing', '2027-05-07', '2027-05-07', 'x')$q$, '23503'), 'the workspace must exist');
UPDATE public.workspace_days_off SET updated_at = '2020-01-01Z', name = 'Team offsite' WHERE name = 'Offsite';
SELECT pg_temp.is((SELECT updated_at > '2026-01-01Z' FROM public.workspace_days_off WHERE name = 'Team offsite'),
                  'updated_at is the database''s');
SELECT pg_temp.is((SELECT indexdef LIKE '%(organization_id, start_date)%' FROM pg_indexes
                    WHERE indexname = 'idx_workspace_days_off_org_start'), 'the index is on workspace and start');

-- ---------- row access ----------
SELECT pg_temp.is((SELECT bool_and(relrowsecurity) FROM pg_class WHERE oid IN
  ('public.public_holidays'::regclass, 'public.workspace_days_off'::regclass, 'public.organization_settings'::regclass)),
  'row-level security is on');
SET LOCAL ROLE authenticated;
SELECT pg_temp.is((SELECT count(*) FROM public.public_holidays) = 4, 'a signed-in user reads the holidays');
SELECT pg_temp.is(pg_temp.refused($q$INSERT INTO public.public_holidays (country_code, holiday_date, name)
  VALUES ('DE', '2027-07-01', 'x')$q$, '42501'), 'a signed-in user adds no holiday');
SELECT pg_temp.is(pg_temp.refused($q$DELETE FROM public.public_holidays$q$, '42501'), 'a signed-in user deletes no holiday');
SELECT pg_temp.is(pg_temp.refused($q$SELECT 1 FROM public.workspace_days_off$q$, '42501'),
                  'the browser key reads no days off');
SELECT pg_temp.is(pg_temp.refused($q$INSERT INTO public.workspace_days_off (organization_id, start_date, end_date, name)
  VALUES ('org_h574_a', '2027-05-07', '2027-05-07', 'x')$q$, '42501'), 'the browser key adds no day off');
SET LOCAL ROLE anon;
SELECT pg_temp.is(pg_temp.refused($q$SELECT 1 FROM public.public_holidays$q$, '42501'), 'signed out: no holidays');
SELECT pg_temp.is(pg_temp.refused($q$SELECT 1 FROM public.workspace_days_off$q$, '42501'), 'signed out: no days off');
SET LOCAL ROLE service_role;
INSERT INTO public.public_holidays (country_code, holiday_date, name) VALUES ('FR', '2027-07-14', 'Bastille Day');
SELECT pg_temp.is((SELECT count(*) FROM public.workspace_days_off) = 3, 'the service role reads the days off');
RESET ROLE;

-- ---------- a deleted workspace ----------
DELETE FROM public.organization WHERE id = 'org_h574_a';
SELECT pg_temp.is((SELECT string_agg(organization_id, ',') FROM public.workspace_days_off) = 'org_h574_b',
                  'days off go with their workspace, the other keeps its own');

ROLLBACK;
\echo 'public_holidays and workspace_days_off contract (574) passed.'
