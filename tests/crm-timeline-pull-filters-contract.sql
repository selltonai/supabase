\set ON_ERROR_STOP on

-- 565 (stage QA of lanes B and E): a change of the filters per kind (settings pull_filters) stamps "what may be seen changed"
-- (crm_connections.timeline_choice_at) and counts as another choice, exactly as the old single filter key does. No vendor
-- is assumed: one made-up provider. Run with tests/run-crm-timeline-pull-filters-contract.sh. Everything rolls back.
BEGIN;
SET LOCAL TIME ZONE 'UTC';

INSERT INTO organization (id, name) VALUES ('pf-a', 'A');
INSERT INTO "user" (id, email) VALUES ('pf-u1', 'ada@example.com');
INSERT INTO user_organizations (user_id, organization_id, role) VALUES ('pf-u1', 'pf-a', 'org:admin');
INSERT INTO crm_providers (provider, display_name, is_crm) VALUES ('acme_crm', 'Acme CRM', true)
ON CONFLICT (provider) DO NOTHING;
SET CONSTRAINTS ALL IMMEDIATE;

CREATE FUNCTION pg_temp.expect(p_what text, p_got text, p_want text) RETURNS void LANGUAGE plpgsql AS $$
BEGIN IF p_got IS DISTINCT FROM p_want THEN RAISE EXCEPTION '%: got %, want %', p_what, p_got, p_want; END IF; END $$;

DO $$
DECLARE
  c uuid; t0 timestamptz; t1 timestamptz; t2 timestamptz;
BEGIN
  INSERT INTO crm_connections (organization_id, provider, status, auth_type, created_by)
  VALUES ('pf-a', 'acme_crm', 'active', 'oauth', 'pf-u1') RETURNING id INTO c;
  SELECT timeline_choice_at INTO t0 FROM crm_connections WHERE id = c;

  -- 1. the choice: the filters per kind are a part of it
  PERFORM pg_temp.expect('the choice names pull_filters',
    public.crm_timeline_choice('{"pull_filters": {"deal": "7"}}'::jsonb)->>'pull_filters', '{"deal": "7"}');
  PERFORM pg_temp.expect('another filter per kind is another choice',
    (public.crm_timeline_choice('{"pull_filters": {"deal": "7"}}'::jsonb)
       IS DISTINCT FROM public.crm_timeline_choice('{"pull_filters": {"deal": "8"}}'::jsonb))::text, 'true');
  PERFORM pg_temp.expect('the old key still counts',
    (public.crm_timeline_choice('{"pull_filter_remote_id": "7"}'::jsonb)
       IS DISTINCT FROM public.crm_timeline_choice('{}'::jsonb))::text, 'true');
  PERFORM pg_temp.expect('a key outside the choice is not a part of it',
    (public.crm_timeline_choice('{"watch_signals": true}'::jsonb)
       IS DISTINCT FROM public.crm_timeline_choice('{}'::jsonb))::text, 'false');

  -- 2. the stamp: a set filter per kind stamps
  UPDATE crm_connections SET settings = settings || '{"pull_filters": {"company": "11", "deal": "12"}}'::jsonb WHERE id = c;
  SELECT timeline_choice_at INTO t1 FROM crm_connections WHERE id = c;
  PERFORM pg_temp.expect('pull_filters set stamps', (t1 IS NOT NULL AND t1 IS DISTINCT FROM t0)::text, 'true');

  -- the same filters again: no stamp
  UPDATE crm_connections SET settings = settings || '{"pull_filters": {"company": "11", "deal": "12"}}'::jsonb WHERE id = c;
  PERFORM pg_temp.expect('the same filters stamp nothing', (SELECT timeline_choice_at FROM crm_connections WHERE id = c)::text,
                         t1::text);

  -- another key of the settings: no stamp
  UPDATE crm_connections SET settings = settings || '{"watch_signals": true}'::jsonb WHERE id = c;
  PERFORM pg_temp.expect('another key stamps nothing', (SELECT timeline_choice_at FROM crm_connections WHERE id = c)::text,
                         t1::text);

  -- one kind's filter changed: stamps
  UPDATE crm_connections SET settings = jsonb_set(settings, '{pull_filters,deal}', '"13"') WHERE id = c;
  SELECT timeline_choice_at INTO t2 FROM crm_connections WHERE id = c;
  PERFORM pg_temp.expect('one kind changed stamps', (t2 > t1)::text, 'true');

  -- the filters taken away: stamps
  UPDATE crm_connections SET settings = settings - 'pull_filters' WHERE id = c;
  PERFORM pg_temp.expect('filters taken away stamp', ((SELECT timeline_choice_at FROM crm_connections WHERE id = c) > t2)::text,
                         'true');

  -- the old key stamps as before
  SELECT timeline_choice_at INTO t2 FROM crm_connections WHERE id = c;
  UPDATE crm_connections SET settings = settings || '{"pull_filter_remote_id": "5"}'::jsonb WHERE id = c;
  PERFORM pg_temp.expect('the old key stamps as before',
                         ((SELECT timeline_choice_at FROM crm_connections WHERE id = c) > t2)::text, 'true');

  -- 3. what may be seen is followed for pull_filters too (the trigger at the commit, here immediate)
  PERFORM pg_temp.expect('the follow trigger watches pull_filters',
    (SELECT pg_get_triggerdef(t.oid) LIKE '%pull_filters%' FROM pg_trigger t
      WHERE t.tgrelid = 'public.crm_connections'::regclass AND t.tgname = 'trg_crm_timeline_follow_connection')::text, 'true');
  PERFORM pg_temp.expect('the stamp trigger watches pull_filters',
    (SELECT pg_get_triggerdef(t.oid) LIKE '%pull_filters%' FROM pg_trigger t
      WHERE t.tgrelid = 'public.crm_connections'::regclass AND t.tgname = 'trg_crm_timeline_stamp_choice')::text, 'true');
END $$;

ROLLBACK;
\echo 'crm-timeline-pull-filters-contract: ok'
