-- Reverses 524: four read-only functions go. Nothing stored. Roll back the app (W-1) and Modal (M-1) first.
SET LOCAL lock_timeout = '10s';

DROP FUNCTION IF EXISTS public.crm_person_touches(text, uuid, uuid[], integer);
DROP FUNCTION IF EXISTS public.crm_account_map(text, uuid);
DROP FUNCTION IF EXISTS public.crm_nurture_contact_of(text, uuid, uuid);
DROP FUNCTION IF EXISTS public.crm_member_touches(text, uuid[]);
