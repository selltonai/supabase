-- Reverses 531: the lock of new sign-ups follows billing_settings.lock_new_workspaces again, which is put back OFF.
-- Workspaces already locked stay locked.
SET LOCAL lock_timeout = '10s';

CREATE OR REPLACE FUNCTION public.lock_new_workspace()
RETURNS trigger
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = public
AS $$
BEGIN
  IF NEW.payment_lock IS NULL
     AND NEW.id ~ '^org_[0-9A-Za-z]{20,}$'
     AND NEW.activation_paid_at IS NULL
     AND coalesce((SELECT value FROM public.billing_settings WHERE key = 'lock_new_workspaces'), 0) >= 1 THEN
    NEW.payment_lock := 'not_paid';
    NEW.payment_locked_at := now();
    NEW.payment_lock_by := 'system:signup';
  END IF;
  RETURN NEW;
END;
$$;

INSERT INTO public.billing_settings (key, value, unit, description, updated_by)
VALUES ('lock_new_workspaces', 0, 'count', 'New sign-ups are locked until a package, a code or a Grant', 'rollback:531')
ON CONFLICT (key) DO NOTHING;
