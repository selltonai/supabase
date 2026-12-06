-- Reverses 522: the logos copied into the bucket go, then the bucket. Roll back the app and Modal first. The companies whose
-- logo points into it get NULL: the app then shows the first letter of the name, as for any company without a logo.
SET LOCAL lock_timeout = '10s';

UPDATE public.companies SET logo = NULL WHERE logo LIKE '%/storage/v1/object/public/company-logos/%';
DELETE FROM storage.objects WHERE bucket_id = 'company-logos';
DELETE FROM storage.buckets WHERE id = 'company-logos';
