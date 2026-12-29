\set ON_ERROR_STOP on

-- 547: outreach_email_unsubscribes, the addresses that asked one workspace for no more email (A8). A disposable
-- database only; everything rolls back.
BEGIN;

CREATE FUNCTION pg_temp.is(p_ok BOOLEAN, p_what TEXT) RETURNS VOID LANGUAGE plpgsql AS $$
BEGIN
  IF p_ok IS NOT TRUE THEN RAISE EXCEPTION 'failed: %', p_what; END IF;
END;
$$;

-- A statement that must be refused, without ending the transaction.
CREATE FUNCTION pg_temp.refused(p_sql TEXT) RETURNS BOOLEAN LANGUAGE plpgsql AS $$
BEGIN
  EXECUTE p_sql;
  RETURN FALSE;
EXCEPTION WHEN others THEN
  RETURN TRUE;
END;
$$;

INSERT INTO public.organization (id, name) VALUES ('org_u547_a', 'U547 A'), ('org_u547_b', 'U547 B')
ON CONFLICT DO NOTHING;

-- The table and its columns.
SELECT pg_temp.is(to_regclass('public.outreach_email_unsubscribes') IS NOT NULL, 'table exists');
SELECT pg_temp.is(
  (SELECT array_agg(column_name::text ORDER BY column_name::text) FROM information_schema.columns
    WHERE table_schema = 'public' AND table_name = 'outreach_email_unsubscribes')
  = ARRAY['contact_id','created_at','email','id','organization_id','task_id'],
  'columns are id, organization_id, email, contact_id, task_id, created_at');

INSERT INTO public.outreach_email_unsubscribes (organization_id, email, contact_id, task_id)
VALUES ('org_u547_a', 'left.us@example.com', gen_random_uuid(), gen_random_uuid());
SELECT pg_temp.is((SELECT created_at IS NOT NULL FROM public.outreach_email_unsubscribes
                   WHERE email = 'left.us@example.com'), 'created_at is set');

-- One row per workspace and address: a second click adds nothing, the first row stays.
INSERT INTO public.outreach_email_unsubscribes (organization_id, email)
VALUES ('org_u547_a', 'left.us@example.com')
ON CONFLICT (organization_id, email) DO NOTHING;
SELECT pg_temp.is((SELECT count(*) FROM public.outreach_email_unsubscribes
                   WHERE organization_id = 'org_u547_a' AND email = 'left.us@example.com') = 1,
                  'one row per workspace and address');
SELECT pg_temp.is((SELECT contact_id IS NOT NULL FROM public.outreach_email_unsubscribes
                   WHERE organization_id = 'org_u547_a' AND email = 'left.us@example.com'), 'the first click stays');
SELECT pg_temp.is(pg_temp.refused($q$INSERT INTO public.outreach_email_unsubscribes (organization_id, email)
  VALUES ('org_u547_a', 'left.us@example.com')$q$), 'a plain repeat is refused by the unique index');

-- The same address in another workspace is its own row: one workspace's unsubscribe does not stop another.
INSERT INTO public.outreach_email_unsubscribes (organization_id, email) VALUES ('org_u547_b', 'left.us@example.com');
SELECT pg_temp.is((SELECT count(*) FROM public.outreach_email_unsubscribes WHERE email = 'left.us@example.com') = 2,
                  'one row in each workspace');

-- A workspace is required; contact and task are not.
SELECT pg_temp.is(pg_temp.refused($q$INSERT INTO public.outreach_email_unsubscribes (organization_id, email)
  VALUES (NULL, 'noorg@example.com')$q$), 'a workspace is required');
SELECT pg_temp.is(pg_temp.refused($q$INSERT INTO public.outreach_email_unsubscribes (organization_id, email)
  VALUES ('org_u547_missing', 'noorg@example.com')$q$), 'the workspace must exist');
INSERT INTO public.outreach_email_unsubscribes (organization_id, email) VALUES ('org_u547_a', 'bare@example.com');
SELECT pg_temp.is((SELECT contact_id IS NULL AND task_id IS NULL FROM public.outreach_email_unsubscribes
                   WHERE email = 'bare@example.com'), 'no contact or task needed');

-- Lower case only, no spaces, an address.
SELECT pg_temp.is(pg_temp.refused($q$INSERT INTO public.outreach_email_unsubscribes (organization_id, email)
  VALUES ('org_u547_a', 'Left.Us@Example.com')$q$), 'capitals refused');
SELECT pg_temp.is(pg_temp.refused($q$INSERT INTO public.outreach_email_unsubscribes (organization_id, email)
  VALUES ('org_u547_a', ' x@example.com')$q$), 'surrounding spaces refused');
SELECT pg_temp.is(pg_temp.refused($q$INSERT INTO public.outreach_email_unsubscribes (organization_id, email)
  VALUES ('org_u547_a', 'not-an-address')$q$), 'a string without @ refused');

-- The rows go with their workspace; the other workspace keeps its own.
DELETE FROM public.organization WHERE id = 'org_u547_a';
SELECT pg_temp.is(NOT EXISTS (SELECT 1 FROM public.outreach_email_unsubscribes WHERE organization_id = 'org_u547_a'),
                  'rows of a deleted workspace are gone');
SELECT pg_temp.is((SELECT count(*) FROM public.outreach_email_unsubscribes WHERE organization_id = 'org_u547_b') = 1,
                  'the other workspace keeps its row');

-- Service role only, RLS on.
SELECT pg_temp.is((SELECT relrowsecurity FROM pg_class WHERE oid = 'public.outreach_email_unsubscribes'::regclass),
                  'RLS is on');
SELECT pg_temp.is(has_table_privilege('service_role', 'public.outreach_email_unsubscribes', 'SELECT')
              AND has_table_privilege('service_role', 'public.outreach_email_unsubscribes', 'INSERT')
              AND has_table_privilege('service_role', 'public.outreach_email_unsubscribes', 'DELETE'),
                  'service_role reads, writes and deletes');
SELECT pg_temp.is(NOT has_table_privilege('anon', 'public.outreach_email_unsubscribes', 'SELECT')
              AND NOT has_table_privilege('anon', 'public.outreach_email_unsubscribes', 'INSERT'),
                  'anon has nothing');
SELECT pg_temp.is(NOT has_table_privilege('authenticated', 'public.outreach_email_unsubscribes', 'SELECT')
              AND NOT has_table_privilege('authenticated', 'public.outreach_email_unsubscribes', 'INSERT'),
                  'authenticated has nothing');

-- The bad-email list (545) is a different table and is not touched here.
SELECT pg_temp.is(to_regclass('public.outreach_email_suppressions') IS NULL
                  OR NOT EXISTS (SELECT 1 FROM information_schema.columns WHERE table_schema = 'public'
                                   AND table_name = 'outreach_email_suppressions' AND column_name = 'task_id'),
                  'outreach_email_suppressions is unchanged');

ROLLBACK;
\echo 'outreach_email_unsubscribes contract (547) passed.'
