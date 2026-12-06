-- What 522 reads, as Supabase storage has it: the two tables of the storage schema and companies.logo. A disposable database
-- only; never run on a deployed one.
CREATE SCHEMA IF NOT EXISTS storage;
CREATE TABLE IF NOT EXISTS storage.buckets (
  id text PRIMARY KEY, name text NOT NULL, public boolean DEFAULT false, file_size_limit bigint, allowed_mime_types text[]);
CREATE TABLE IF NOT EXISTS storage.objects (
  id uuid PRIMARY KEY DEFAULT gen_random_uuid(), bucket_id text REFERENCES storage.buckets(id), name text);
CREATE TABLE IF NOT EXISTS public.companies (id uuid PRIMARY KEY DEFAULT gen_random_uuid(), name text, logo text);
INSERT INTO storage.buckets (id, name, public) VALUES ('organization-files', 'organization-files', false) ON CONFLICT DO NOTHING;
