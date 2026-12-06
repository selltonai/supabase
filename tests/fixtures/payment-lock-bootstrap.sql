-- 530's contract: what 530 touches beyond the package bootstrap (382's columns and settings, 243's billing columns).
ALTER TABLE public.organization
  ADD COLUMN IF NOT EXISTS fees_paused_at timestamptz;
ALTER TABLE public.billing_customers
  ADD COLUMN IF NOT EXISTS monthly_spend_limit numeric,
  ADD COLUMN IF NOT EXISTS spend_warning_sent_at timestamptz,
  ADD COLUMN IF NOT EXISTS spend_limit_paused_at timestamptz,
  ADD COLUMN IF NOT EXISTS card_added_at timestamptz,
  ADD COLUMN IF NOT EXISTS billing_started_at timestamptz;
CREATE TABLE IF NOT EXISTS public.billing_settings (
  key text PRIMARY KEY, value numeric(12,2) NOT NULL CHECK (value >= 0),
  unit text NOT NULL CHECK (unit IN ('usd', 'days', 'count')), description text, updated_by text,
  updated_at timestamptz NOT NULL DEFAULT now()
);
CREATE TABLE IF NOT EXISTS public.discount_code_redemptions (
  id uuid PRIMARY KEY DEFAULT gen_random_uuid(), code text, organization_id text
);
