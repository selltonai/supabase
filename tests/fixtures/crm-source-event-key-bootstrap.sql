-- Stage's deal_activities.source_event_key (352), which the core fixture lacks: 479's renewal move reads it on every
-- won deal, so a runner that applies 479 applies this after 349 (suites that add the column themselves use
-- ADD COLUMN IF NOT EXISTS and are unaffected). A disposable database only.
ALTER TABLE public.deal_activities ADD COLUMN IF NOT EXISTS source_event_key TEXT;
