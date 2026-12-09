\set ON_ERROR_STOP on

-- 545: outreach_email_suppressions, one bad-address list across all workspaces (D21). A disposable database only;
-- everything rolls back.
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

INSERT INTO public.organization (id, name) VALUES ('org_s545_a', 'S545 A'), ('org_s545_b', 'S545 B')
ON CONFLICT DO NOTHING;

-- The table, its columns and the reasons.
SELECT pg_temp.is(to_regclass('public.outreach_email_suppressions') IS NOT NULL, 'table exists');
SELECT pg_temp.is(
  (SELECT array_agg(column_name::text ORDER BY column_name::text) FROM information_schema.columns
    WHERE table_schema = 'public' AND table_name = 'outreach_email_suppressions')
  = ARRAY['created_at','email','id','organization_id','reason','source_message_id','status_code'],
  'columns are id, email, organization_id, reason, status_code, source_message_id, created_at');

INSERT INTO public.outreach_email_suppressions (email, organization_id, reason, status_code, source_message_id)
VALUES ('gone.person@example.com', 'org_s545_a', 'hard_bounce', '5.1.1', '<m1@example.com>');
SELECT pg_temp.is((SELECT created_at IS NOT NULL FROM public.outreach_email_suppressions
                   WHERE email = 'gone.person@example.com'), 'created_at is set');

-- One list across all workspaces: a second workspace finding the same address adds no row; the first keeps it.
INSERT INTO public.outreach_email_suppressions (email, organization_id, reason, status_code)
VALUES ('gone.person@example.com', 'org_s545_b', 'unknown_recipient_at_send', '5.1.1')
ON CONFLICT (email) DO NOTHING;
SELECT pg_temp.is((SELECT count(*) FROM public.outreach_email_suppressions WHERE email = 'gone.person@example.com') = 1,
                  'one row per address');
SELECT pg_temp.is((SELECT organization_id FROM public.outreach_email_suppressions
                   WHERE email = 'gone.person@example.com') = 'org_s545_a', 'the first workspace stays on the row');
SELECT pg_temp.is(pg_temp.refused($q$INSERT INTO public.outreach_email_suppressions (email, organization_id, reason)
  VALUES ('gone.person@example.com', 'org_s545_b', 'manual')$q$), 'a plain repeat is refused by the unique index');

-- Lower case only, no spaces, an address.
SELECT pg_temp.is(pg_temp.refused($q$INSERT INTO public.outreach_email_suppressions (email, reason)
  VALUES ('Gone.Person@Example.com', 'manual')$q$), 'capitals refused');
SELECT pg_temp.is(pg_temp.refused($q$INSERT INTO public.outreach_email_suppressions (email, reason)
  VALUES (' x@example.com', 'manual')$q$), 'surrounding spaces refused');
SELECT pg_temp.is(pg_temp.refused($q$INSERT INTO public.outreach_email_suppressions (email, reason)
  VALUES ('not-an-address', 'manual')$q$), 'a string without @ refused');

-- Reasons.
SELECT pg_temp.is(pg_temp.refused($q$INSERT INTO public.outreach_email_suppressions (email, reason)
  VALUES ('soft@example.com', 'soft_bounce')$q$), 'a soft bounce is not a reason');
SELECT pg_temp.is(pg_temp.refused($q$INSERT INTO public.outreach_email_suppressions (email, reason)
  VALUES ('noreason@example.com', NULL)$q$), 'a reason is required');
INSERT INTO public.outreach_email_suppressions (email, reason) VALUES ('typed.by.hand@example.com', 'manual');
SELECT pg_temp.is((SELECT organization_id IS NULL AND status_code IS NULL FROM public.outreach_email_suppressions
                   WHERE email = 'typed.by.hand@example.com'), 'a manual row needs no workspace or status code');

-- The workspace that found it is deleted: the address stays bad.
DELETE FROM public.organization WHERE id = 'org_s545_a';
SELECT pg_temp.is((SELECT organization_id IS NULL FROM public.outreach_email_suppressions
                   WHERE email = 'gone.person@example.com'), 'the row survives its workspace');

-- Service role only, RLS on.
SELECT pg_temp.is((SELECT relrowsecurity FROM pg_class WHERE oid = 'public.outreach_email_suppressions'::regclass),
                  'RLS is on');
SELECT pg_temp.is(has_table_privilege('service_role', 'public.outreach_email_suppressions', 'SELECT')
              AND has_table_privilege('service_role', 'public.outreach_email_suppressions', 'INSERT')
              AND has_table_privilege('service_role', 'public.outreach_email_suppressions', 'DELETE'),
                  'service_role reads, writes and deletes');
SELECT pg_temp.is(NOT has_table_privilege('anon', 'public.outreach_email_suppressions', 'SELECT')
              AND NOT has_table_privilege('anon', 'public.outreach_email_suppressions', 'INSERT'),
                  'anon has nothing');
SELECT pg_temp.is(NOT has_table_privilege('authenticated', 'public.outreach_email_suppressions', 'SELECT')
              AND NOT has_table_privilege('authenticated', 'public.outreach_email_suppressions', 'INSERT'),
                  'authenticated has nothing');

-- The backoffice's list (340) is a different table and is not touched here.
SELECT pg_temp.is(to_regclass('public.email_suppressions') IS NULL
                  OR NOT EXISTS (SELECT 1 FROM information_schema.columns WHERE table_schema = 'public'
                                   AND table_name = 'email_suppressions' AND column_name = 'status_code'),
                  'public.email_suppressions is unchanged');

ROLLBACK;
\echo 'outreach_email_suppressions contract (545) passed.'
