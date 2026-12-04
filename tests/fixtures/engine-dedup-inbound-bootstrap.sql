-- D1-10 contract bootstrap (536): only what 442, 444 and 536 touch. Disposable database only.
DO $$ BEGIN
  -- Supabase's service_role bypasses RLS; the contract calls as it.
  IF NOT EXISTS (SELECT 1 FROM pg_roles WHERE rolname = 'service_role') THEN CREATE ROLE service_role BYPASSRLS; END IF;
  IF NOT EXISTS (SELECT 1 FROM pg_roles WHERE rolname = 'anon') THEN CREATE ROLE anon; END IF;
  IF NOT EXISTS (SELECT 1 FROM pg_roles WHERE rolname = 'authenticated') THEN CREATE ROLE authenticated; END IF;
END $$;
-- Supabase's default privileges: every new table and function is granted to anon and authenticated. Without these the
-- migration's revoke check would prove nothing.
ALTER DEFAULT PRIVILEGES IN SCHEMA public GRANT ALL ON TABLES TO anon, authenticated, service_role;
ALTER DEFAULT PRIVILEGES IN SCHEMA public GRANT ALL ON FUNCTIONS TO anon, authenticated, service_role;
GRANT USAGE ON SCHEMA public TO anon, authenticated, service_role;

-- The three tables 442 and 536 point at, keys only.
CREATE TABLE public.organization (id text PRIMARY KEY);
INSERT INTO public.organization VALUES ('org_a'), ('org_b'), ('org_gone');

CREATE TABLE public.campaigns (
  id uuid PRIMARY KEY,
  organization_id text NOT NULL REFERENCES public.organization(id) ON DELETE CASCADE
);
INSERT INTO public.campaigns VALUES
  ('11111111-1111-1111-1111-111111111111', 'org_a'),
  ('22222222-2222-2222-2222-222222222222', 'org_b');

CREATE TABLE public.contacts (
  id uuid PRIMARY KEY,
  organization_id text NOT NULL REFERENCES public.organization(id) ON DELETE CASCADE
);
INSERT INTO public.contacts VALUES
  ('aaaaaaaa-0000-0000-0000-000000000001', 'org_a'),
  ('bbbbbbbb-0000-0000-0000-000000000001', 'org_b');
