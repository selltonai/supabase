-- Reverses 530. Ship the app, engine and backoffice commits that use it first (they read payment_lock and call the
-- functions). Re-apply 454 after this file: it puts back redeem_package_code and activate_package_checkout as they were.
-- Lossy once rows exist: which workspaces are locked, and grant and card_only codes (deleted here, as 453's rules do
-- not allow them). A running Grant is ended here with its override: code from
-- before 530 would end it as a budget, with a block that a card does not lift.
SET LOCAL lock_timeout = '10s';

WITH ended AS (
  UPDATE public.workspace_allowances SET status = 'ended', ended_by = 'rollback:530', ended_at = now()
   WHERE status = 'active' AND starts_with(reason, 'Grant: ') RETURNING organization_id
)
UPDATE public.organization o
   SET work_access_mode = 'auto', work_access_reason = NULL, work_access_until = NULL,
       work_access_updated_by = 'rollback:530', work_access_updated_at = now()
  FROM ended WHERE o.id = ended.organization_id AND o.work_access_mode = 'force_allow'
   AND starts_with(coalesce(o.work_access_reason, ''), 'Allowance');

DROP TRIGGER IF EXISTS organization_unlock_phone_signup ON public.organization;
DROP TRIGGER IF EXISTS organization_guard_access_columns ON public.organization;
DROP TRIGGER IF EXISTS organization_lock_new_workspace ON public.organization;
DROP FUNCTION IF EXISTS public.unlock_phone_signup();
DROP FUNCTION IF EXISTS public.guard_workspace_access_columns();
DROP FUNCTION IF EXISTS public.lock_new_workspace();
DROP FUNCTION IF EXISTS public.payment_lock_card_removed(text);
DROP FUNCTION IF EXISTS public.lock_unpaid_workspace(text, text);
DROP FUNCTION IF EXISTS public.activate_with_discount_code(text, text, text, integer);
DROP FUNCTION IF EXISTS public.payment_lock_card_added(text);
DROP FUNCTION IF EXISTS public.end_workspace_grant(uuid, text, text, numeric, numeric, timestamptz);
DROP FUNCTION IF EXISTS public.extend_workspace_grant(uuid, numeric, integer, text);
DROP FUNCTION IF EXISTS public.start_workspace_grant(text, numeric, integer, text, text, text, boolean, uuid);
DROP FUNCTION IF EXISTS public.close_past_workspace_grant(text, text);
DROP FUNCTION IF EXISTS public.workspace_is_archived(text);
DROP FUNCTION IF EXISTS public.workspace_card_on_file(text);

DELETE FROM public.package_codes WHERE kind <> 'package';
UPDATE public.package_codes SET invoice_ref = '-' WHERE invoice_ref IS NULL;
ALTER TABLE public.package_codes DROP CONSTRAINT IF EXISTS package_codes_terms_check;
ALTER TABLE public.package_codes ADD CONSTRAINT package_codes_terms_check CHECK (
  package_id IS NOT NULL OR (grant_usd IS NOT NULL AND validity_days IS NOT NULL)
);
ALTER TABLE public.package_codes ALTER COLUMN invoice_ref SET NOT NULL;
ALTER TABLE public.package_codes DROP COLUMN IF EXISTS allowance_id, DROP COLUMN IF EXISTS kind;

ALTER TABLE public.organization
  DROP COLUMN IF EXISTS payment_lock_by,
  DROP COLUMN IF EXISTS payment_locked_at,
  DROP COLUMN IF EXISTS payment_lock;

DELETE FROM public.billing_settings WHERE key = 'lock_new_workspaces';
-- The grants to anon and authenticated on discount_codes and activation_fees are not given back: nothing reads them so.
