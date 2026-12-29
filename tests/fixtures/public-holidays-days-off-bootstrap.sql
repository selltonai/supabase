-- Migration 574's fixture, on a disposable database: Supabase's roles and default privileges (new tables open to anon,
-- authenticated and service_role, as on the servers), the workspace table, a small organization_settings with two rows
-- from before the migration, and the shared updated_at trigger function (release_1.0.0).
DO $$ BEGIN
  IF NOT EXISTS (SELECT 1 FROM pg_roles WHERE rolname = 'anon') THEN CREATE ROLE anon NOLOGIN; END IF;
  IF NOT EXISTS (SELECT 1 FROM pg_roles WHERE rolname = 'authenticated') THEN CREATE ROLE authenticated NOLOGIN; END IF;
  IF NOT EXISTS (SELECT 1 FROM pg_roles WHERE rolname = 'service_role') THEN CREATE ROLE service_role NOLOGIN BYPASSRLS; END IF;
END $$;
GRANT USAGE ON SCHEMA public TO anon, authenticated, service_role;
ALTER DEFAULT PRIVILEGES IN SCHEMA public GRANT ALL ON TABLES TO anon, authenticated, service_role;

CREATE TABLE IF NOT EXISTS public.organization (id text PRIMARY KEY, name text);
CREATE TABLE IF NOT EXISTS public.organization_settings (
  id uuid PRIMARY KEY DEFAULT gen_random_uuid(),
  organization_id text NOT NULL UNIQUE,
  timezone text
);
ALTER TABLE public.organization_settings ENABLE ROW LEVEL SECURITY;
CREATE OR REPLACE FUNCTION public.update_updated_at_column() RETURNS trigger LANGUAGE plpgsql AS $$
BEGIN
  NEW.updated_at := now();
  RETURN NEW;
END;
$$;

INSERT INTO public.organization (id, name) VALUES ('org_h574_a', 'H574 A'), ('org_h574_b', 'H574 B') ON CONFLICT DO NOTHING;
INSERT INTO public.organization_settings (organization_id, timezone)
VALUES ('org_h574_a', 'Europe/Berlin'), ('org_h574_b', NULL) ON CONFLICT DO NOTHING;
