-- ============================================================
-- Rollback: 573_public-holidays-and-workspace-days-off
-- Reverses 573: both tables are dropped with their rows (the days off customers typed are lost) and the two settings
-- columns go. Readers treat a missing table or column as "no day off", so sends go on as before 573. The app's days-off
-- list and holiday switch must be rolled back first: their saves would fail.
-- ============================================================
SET LOCAL lock_timeout = '10s';

ALTER TABLE public.organization_settings
  DROP CONSTRAINT IF EXISTS organization_settings_holiday_countries_check;
ALTER TABLE public.organization_settings
  DROP COLUMN IF EXISTS holiday_countries;
ALTER TABLE public.organization_settings
  DROP COLUMN IF EXISTS holidays_enabled;

DROP TABLE IF EXISTS public.workspace_days_off;
DROP TABLE IF EXISTS public.public_holidays;
