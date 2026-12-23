-- ============================================================
-- Migration: 574_public-holidays-and-workspace-days-off
-- Date:      2026-12-23
-- Purpose:   Public holidays and the workspace's own days off (PLAN_PUBLIC_HOLIDAYS_2026_12_18.md, "Confirmed and
--            contract", Borce 2026-12-19 "Build on defaults"):
--              public_holidays: national public holidays per country (ISO code, capitals) and date. System data, no
--              workspace column. Filled by selltonai-modal inside an existing daily cron; no row is seeded here.
--              workspace_days_off: the days a workspace's whole team is off, one row per date or range. No outreach goes
--              out on them, in any play. A day is a whole day on each play's own clock (campaigns.campaign_timezone).
--              organization_settings.holidays_enabled and holiday_countries: "Skip public holidays" and the countries
--              whose holidays count. Off and empty for every workspace, so nothing changes until a customer sets them.
-- Projects:  selltonai-database/supabase (owner); selltonai-modal (fills public_holidays, reads all of it for the email
--            autopilot's timing); selltonai (Settings > General writes the list, the switch and the countries; reads for
--            the mail service's skipDates and for LinkedIn). gmail-api reads none of it: it gets dates in the payload.
--            Every reader treats a missing table or column as "no day off".
-- Depends:   organization, organization_settings, public.update_updated_at_column(). Additive: no existing row,
--            function or policy is changed. Application code can follow later.
-- Rollback:  rollback/574_public-holidays-and-workspace-days-off.rollback.sql (drops both tables with their rows and
--            both columns).
-- ============================================================

SET LOCAL lock_timeout = '10s';

-- ---------- public_holidays ----------

CREATE TABLE IF NOT EXISTS public.public_holidays (
  country_code TEXT NOT NULL,
  holiday_date DATE NOT NULL,
  name TEXT NOT NULL,
  holiday_type TEXT NOT NULL DEFAULT 'public',
  filled_at TIMESTAMPTZ NOT NULL DEFAULT NOW(),
  -- The key serves the readers too: one or a few countries over a span of dates.
  PRIMARY KEY (country_code, holiday_date, name),
  CONSTRAINT public_holidays_country_code_check CHECK (country_code ~ '^[A-Z]{2}$'),
  CONSTRAINT public_holidays_name_check CHECK (btrim(name) <> '')
);

COMMENT ON TABLE public.public_holidays IS
  'National public holidays per country, no states (PLAN_PUBLIC_HOLIDAYS_2026_12_18). System data for every workspace. '
  'Written by selltonai-modal with the service role; signed-in users may read it.';
COMMENT ON COLUMN public.public_holidays.country_code IS 'ISO 3166-1 alpha-2, capitals (DE, GB).';
COMMENT ON COLUMN public.public_holidays.holiday_type IS
  'public for the rows the fill writes and refreshes. A row with another type is never touched by the fill.';
COMMENT ON COLUMN public.public_holidays.filled_at IS 'When the fill last wrote the row; it decides when the next fill is due.';

-- Signed-in users read, nobody but the service role writes.
ALTER TABLE public.public_holidays ENABLE ROW LEVEL SECURITY;
REVOKE ALL ON TABLE public.public_holidays FROM PUBLIC, anon, authenticated;
GRANT SELECT ON TABLE public.public_holidays TO authenticated;
GRANT ALL ON TABLE public.public_holidays TO service_role;
DROP POLICY IF EXISTS "Signed-in users can read public holidays" ON public.public_holidays;
CREATE POLICY "Signed-in users can read public holidays"
  ON public.public_holidays FOR SELECT TO authenticated USING (true);

-- ---------- workspace_days_off ----------

CREATE TABLE IF NOT EXISTS public.workspace_days_off (
  id UUID PRIMARY KEY DEFAULT gen_random_uuid(),
  organization_id TEXT NOT NULL REFERENCES public.organization(id) ON DELETE CASCADE,
  start_date DATE NOT NULL,
  end_date DATE NOT NULL,
  name TEXT NOT NULL,
  source TEXT NOT NULL DEFAULT 'manual',
  created_by TEXT,
  created_at TIMESTAMPTZ NOT NULL DEFAULT NOW(),
  updated_at TIMESTAMPTZ NOT NULL DEFAULT NOW(),
  CONSTRAINT workspace_days_off_dates_check CHECK (end_date >= start_date),
  CONSTRAINT workspace_days_off_name_check CHECK (btrim(name) <> ''),
  CONSTRAINT workspace_days_off_source_check CHECK (source IN ('manual', 'public_holidays'))
);

CREATE INDEX IF NOT EXISTS idx_workspace_days_off_org_start
  ON public.workspace_days_off (organization_id, start_date);

DROP TRIGGER IF EXISTS update_workspace_days_off_updated_at ON public.workspace_days_off;
CREATE TRIGGER update_workspace_days_off_updated_at
  BEFORE UPDATE ON public.workspace_days_off
  FOR EACH ROW
  EXECUTE FUNCTION public.update_updated_at_column();

COMMENT ON TABLE public.workspace_days_off IS
  'Days a workspace''s whole team is off (PLAN_PUBLIC_HOLIDAYS_2026_12_18): no outreach goes out, in any play and on any '
  'channel. Rows go with the workspace. Service role only, as organization_settings: the app''s API route lets members '
  'read and admins write.';
COMMENT ON COLUMN public.workspace_days_off.end_date IS 'The last day off, included. Equal to start_date for one day.';
COMMENT ON COLUMN public.workspace_days_off.source IS
  'manual = typed by a person; public_holidays = copied by the button "Add public holidays of {country} for {year}".';
COMMENT ON COLUMN public.workspace_days_off.created_by IS 'The user who added the entry.';

-- As organization_settings (27, "No direct access to organization_settings"): the browser key reaches nothing, the app's
-- API routes use the service role and check the member's role themselves. Written as 545 and 547 do it: no grant, no policy.
ALTER TABLE public.workspace_days_off ENABLE ROW LEVEL SECURITY;
REVOKE ALL ON TABLE public.workspace_days_off FROM PUBLIC, anon, authenticated;
GRANT ALL ON TABLE public.workspace_days_off TO service_role;

-- ---------- organization_settings ----------

ALTER TABLE public.organization_settings
  ADD COLUMN IF NOT EXISTS holidays_enabled BOOLEAN NOT NULL DEFAULT FALSE;
ALTER TABLE public.organization_settings
  ADD COLUMN IF NOT EXISTS holiday_countries TEXT[] NOT NULL DEFAULT '{}';

DO $$
BEGIN
  IF NOT EXISTS (
    SELECT 1 FROM pg_constraint
    WHERE conname = 'organization_settings_holiday_countries_check'
      AND conrelid = 'public.organization_settings'::regclass
  ) THEN
    -- Two capitals each. The array's own text form ({DE,AT}) puts any other entry in quotes and writes an unset one as
    -- NULL, so one pattern refuses an empty, unset, longer or small-letter entry.
    ALTER TABLE public.organization_settings
      ADD CONSTRAINT organization_settings_holiday_countries_check
      CHECK (holiday_countries::text ~ '^[{]([A-Z]{2}(,[A-Z]{2})*)?[}]$');
  END IF;
END $$;

COMMENT ON COLUMN public.organization_settings.holidays_enabled IS
  'Skip public holidays: no outreach to a contact on a public holiday of their country, when it is in holiday_countries.';
COMMENT ON COLUMN public.organization_settings.holiday_countries IS
  'ISO 3166-1 alpha-2 codes, capitals, of the countries whose public holidays count. Read only when holidays_enabled.';

-- Verify:
-- select to_regclass('public.public_holidays'), to_regclass('public.workspace_days_off');
-- select count(*) filter (where holidays_enabled) as switched_on, count(*) as workspaces from public.organization_settings;
--   -> switched_on = 0 right after the migration
