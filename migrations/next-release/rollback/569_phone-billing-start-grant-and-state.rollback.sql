-- Reverses 569: the nine phone billing functions, the two tables and the billing_settings row go. 530 to 532 are not
-- touched by 569, so nothing of theirs is restored. Grants already given stay as they are (plain 'Grant: ' rows in
-- workspace_allowances, ended by the back office's job as any other Grant); only the record of who had one goes.
SET LOCAL lock_timeout = '10s';

DROP FUNCTION IF EXISTS public.phone_billing_emails_due(integer);
DROP FUNCTION IF EXISTS public.phone_billing_email_failed(uuid, text, boolean, integer);
DROP FUNCTION IF EXISTS public.phone_billing_email_sent(uuid, text, text);
DROP FUNCTION IF EXISTS public.phone_billing_emails_queued(integer, integer, boolean);
DROP FUNCTION IF EXISTS public.phone_billing_email_release(uuid);
DROP FUNCTION IF EXISTS public.phone_billing_email_claim(text, text, timestamptz, text, text, integer);
DROP FUNCTION IF EXISTS public.start_phone_grant(text, text, text);
DROP FUNCTION IF EXISTS public.phone_billing_state(text);
DROP FUNCTION IF EXISTS public.phone_billing_address(text);

DROP TABLE IF EXISTS public.phone_billing_emails;
DROP TABLE IF EXISTS public.phone_start_grants;

DELETE FROM public.billing_settings WHERE key = 'phone_start_grant_usd';
