-- D1-8 / D1-12 contract bootstrap: only what the engine's migrations 442, 443 and 444 need (and 549, 550 on top).
-- Disposable database only.
DO $$ BEGIN
  IF NOT EXISTS (SELECT 1 FROM pg_roles WHERE rolname = 'service_role') THEN CREATE ROLE service_role BYPASSRLS; END IF;
  IF NOT EXISTS (SELECT 1 FROM pg_roles WHERE rolname = 'anon') THEN CREATE ROLE anon; END IF;
  IF NOT EXISTS (SELECT 1 FROM pg_roles WHERE rolname = 'authenticated') THEN CREATE ROLE authenticated; END IF;
END $$;
-- Supabase's default privileges: every new table, sequence and function is granted to anon and authenticated.
-- Without these the migrations' revoke checks would prove nothing.
ALTER DEFAULT PRIVILEGES IN SCHEMA public GRANT ALL ON TABLES TO anon, authenticated, service_role;
ALTER DEFAULT PRIVILEGES IN SCHEMA public GRANT ALL ON SEQUENCES TO anon, authenticated, service_role;
ALTER DEFAULT PRIVILEGES IN SCHEMA public GRANT ALL ON FUNCTIONS TO anon, authenticated, service_role;
GRANT USAGE ON SCHEMA public TO anon, authenticated, service_role;

CREATE TABLE IF NOT EXISTS public.organization (id text PRIMARY KEY, name text);
CREATE TABLE IF NOT EXISTS public.campaigns (
  id uuid PRIMARY KEY DEFAULT gen_random_uuid(),
  organization_id text REFERENCES public.organization(id) ON DELETE CASCADE,
  name text,
  lead_source text,
  metadata jsonb
);
CREATE TABLE IF NOT EXISTS public.contacts (
  id uuid PRIMARY KEY DEFAULT gen_random_uuid(),
  organization_id text REFERENCES public.organization(id) ON DELETE CASCADE,
  email text
);
INSERT INTO public.organization (id, name) VALUES ('org_a', 'A'), ('org_b', 'B') ON CONFLICT (id) DO NOTHING;

-- What the schema holds, to prove a rollback leaves it as it was (tables, views, columns, indexes, functions,
-- triggers, constraints, sequences, policies in public).
CREATE SCHEMA IF NOT EXISTS contract_fixture;
CREATE OR REPLACE VIEW contract_fixture.schema_items AS
  SELECT 'relation' AS kind, c.relkind::text || ' ' || c.relname AS item
    FROM pg_class c WHERE c.relnamespace = 'public'::regnamespace
  UNION ALL
  SELECT 'column', c.relname || '.' || a.attname || ' ' || format_type(a.atttypid, a.atttypmod)
    FROM pg_attribute a JOIN pg_class c ON c.oid = a.attrelid
   WHERE c.relnamespace = 'public'::regnamespace AND a.attnum > 0 AND NOT a.attisdropped
  UNION ALL
  SELECT 'function', p.oid::regprocedure::text FROM pg_proc p WHERE p.pronamespace = 'public'::regnamespace
  UNION ALL
  SELECT 'trigger', t.tgrelid::regclass || ' ' || t.tgname FROM pg_trigger t
    JOIN pg_class c ON c.oid = t.tgrelid WHERE c.relnamespace = 'public'::regnamespace AND NOT t.tgisinternal
  UNION ALL
  SELECT 'constraint', conrelid::regclass || ' ' || conname FROM pg_constraint WHERE connamespace = 'public'::regnamespace
  UNION ALL
  SELECT 'policy', tablename || ' ' || policyname FROM pg_policies WHERE schemaname = 'public';
