-- Reverses 532. Workspaces already Free keep their override and auto charge off; only the automatic Free for listed
-- domains, the keep-unbilled trigger and the functions go. Ship the app and backoffice commits that call them first.
SET LOCAL lock_timeout = '10s';
DROP TRIGGER IF EXISTS billing_customers_keep_free_unbilled ON public.billing_customers;
DROP FUNCTION IF EXISTS public.free_new_workspace_if_staff(text, text);
DROP FUNCTION IF EXISTS public.end_workspace_free(text, text);
DROP FUNCTION IF EXISTS public.set_workspace_free(text, text, text);
DROP FUNCTION IF EXISTS public.keep_free_workspace_unbilled();
DROP FUNCTION IF EXISTS public.workspace_is_free(text);
DROP TABLE IF EXISTS public.free_signup_domains;
