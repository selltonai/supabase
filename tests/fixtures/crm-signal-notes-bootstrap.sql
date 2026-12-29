-- What 557's signal note functions read and the CRM fixtures lack, as on stage (421): the per-workspace signal row and
-- the columns of the global signal row. A disposable database only; never run on a deployed one.
ALTER TABLE public.company_signals
  ADD COLUMN IF NOT EXISTS signal_type text NOT NULL DEFAULT 'funding',
  ADD COLUMN IF NOT EXISTS title text,
  ADD COLUMN IF NOT EXISTS summary text,
  ADD COLUMN IF NOT EXISTS url text,
  ADD COLUMN IF NOT EXISTS occurred_at date,
  ADD COLUMN IF NOT EXISTS received_via text NOT NULL DEFAULT 'poll' CHECK (received_via IN ('poll', 'history')),
  ADD COLUMN IF NOT EXISTS created_at timestamptz NOT NULL DEFAULT now();

CREATE TABLE IF NOT EXISTS public.company_signal_workspace (
  organization_id text NOT NULL REFERENCES public.organization(id) ON DELETE CASCADE,
  brain_signal_id bigint NOT NULL REFERENCES public.company_signals(brain_signal_id) ON DELETE CASCADE,
  company_id uuid NOT NULL REFERENCES public.companies(id) ON DELETE CASCADE,
  grade text NOT NULL DEFAULT 'not_graded' CHECK (grade IN ('none', 'relevant', 'central', 'not_graded')),
  created_at timestamptz NOT NULL DEFAULT now(),
  PRIMARY KEY (organization_id, brain_signal_id)
);
