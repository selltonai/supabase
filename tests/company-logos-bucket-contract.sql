\set ON_ERROR_STOP on
-- 522: the bucket of the logo copies. Run by tests/run-company-logos-bucket-contract.sh after 522 twice. A disposable database only.
DO $$
DECLARE b storage.buckets;
BEGIN
  SELECT * INTO b FROM storage.buckets WHERE id = 'company-logos';
  IF b.id IS NULL OR NOT b.public OR b.file_size_limit <> 204800
     OR b.allowed_mime_types <> ARRAY['image/png', 'image/jpeg', 'image/webp', 'image/gif'] THEN
    RAISE EXCEPTION '522: the bucket is not as planned: %', b;
  END IF;
  IF (SELECT count(*) FROM storage.buckets) <> 2 OR (SELECT public FROM storage.buckets WHERE id = 'organization-files') THEN
    RAISE EXCEPTION '522: another bucket changed';
  END IF;
END $$;

-- the rollback: the copies, the bucket and the logos that point into it go; nothing else
BEGIN;
INSERT INTO public.companies (name, logo) VALUES
  ('Copied', 'https://supabase-stage.example.com/storage/v1/object/public/company-logos/org/c1.png'),
  ('Other', 'https://cdn.example.com/l.png');
INSERT INTO storage.objects (bucket_id, name) VALUES ('company-logos', 'org/c1.png'), ('organization-files', 'org/f.pdf');
\i migrations/next-release/rollback/522_company-logos-bucket.rollback.sql
DO $$
BEGIN
  IF EXISTS (SELECT 1 FROM storage.buckets WHERE id = 'company-logos')
     OR (SELECT count(*) FROM storage.objects) <> 1
     OR (SELECT string_agg(name || '=' || COALESCE(logo, 'NULL'), ',' ORDER BY name) FROM public.companies)
        <> 'Copied=NULL,Other=https://cdn.example.com/l.png' THEN
    RAISE EXCEPTION '522: the rollback took more or less than its own';
  END IF;
END $$;
ROLLBACK;
