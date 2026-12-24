-- ============================================================
-- Migration: 550_engine-providers (stage: next-release/550)
-- Renumbered: 535 to 550 on 2026-12-14 (stage took 533 to 547 for the CRM, LinkedIn and outreach work).
-- Date:      2026-12-04
-- Status:    D1-12 (lane D1, Zoran), for lane E's E-R3. Not applied anywhere.
-- Purpose:   Which model provider the engine's writer, readers and voice use, switched by a row (architecture R4):
--            1. engine_providers        one row per scope (a workspace, or NULL: global), role and provider, with the
--                                       judge's last run on it; one row per scope and role is the active one
--            2. engine_switch_provider  moves the active row in one transaction; refuses a provider the judge has not
--                                       passed unless forced (an outage); NULL provider: the workspace follows global
-- Today:     sellton-new-engine service/app/adapters/llm.py: the writer is LLM_PROVIDER (deepseek by default,
--            anthropic selectable) and never fails over; the readers are DeepSeek with Gemini flash as failover
--            (ReaderLLM); the voice is ElevenLabs (adapters/phone/voice.py). Models and keys come from the box's env.
-- Resolve:   for a role and a workspace, the active row of the workspace, else the active global row, else the
--            engine's env as today:
--              SELECT * FROM engine_providers WHERE role = $role AND active
--                 AND (organization_id = $org OR organization_id IS NULL) ORDER BY organization_id NULLS LAST LIMIT 1
-- Judge:     the judge's corpus run writes its last run on the provider's row (judged_at, judge_score,
--            judge_prompt_version, judge_run) and judge_passed = true when the score is within the allowed distance
--            (two points, E-R3) of the active provider's on the same corpus and prompt version. A workspace's row
--            with no run of its own counts the global row's pass for the same role and provider.
-- Keys:      never here. A provider's key stays in the box's env (lane rule); a per-workspace key (spec suggestion
--            44) is a later, separate change.
-- Seed:      today's defaults as global rows, model NULL (the engine's configured default): writer deepseek (active),
--            writer gemini, reader deepseek (active), reader gemini, voice elevenlabs (active). Nothing reads them
--            until E-R3.
-- Projects:  sellton-new-engine (the only reader; the judge and an operator write). selltonai, selltonai-modal,
--            selltonai-mobile, backoffice: none (a backoffice screen later would use the service role).
-- Contract:  Additive. One new table and one function; nothing else changes. Service role only: RLS on with no
--            policies, anon and authenticated get no privileges (as 443 and 444).
--            Contract test: tests/engine-providers-contract.sql (tests/run-engine-providers-contract.sh).
-- Depends:   public.organization; 444 (public.engine_set_updated_at()). Postgres 15+ (NULLS NOT DISTINCT).
-- Rollback:  rollback/550_engine-providers.rollback.sql
-- Re-apply:  idempotent (IF NOT EXISTS, OR REPLACE, DROP TRIGGER IF EXISTS, the seed ON CONFLICT DO NOTHING).
-- ============================================================

SET LOCAL lock_timeout = '10s';

CREATE TABLE IF NOT EXISTS public.engine_providers (
  id uuid PRIMARY KEY DEFAULT gen_random_uuid(),
  organization_id text REFERENCES public.organization(id) ON DELETE CASCADE,  -- NULL: global, every workspace without its own
  role text NOT NULL CHECK (role IN ('writer', 'reader', 'voice')),
  provider text NOT NULL CHECK (provider ~ '^[a-z][a-z0-9_]*$'),  -- deepseek, gemini, anthropic, elevenlabs, ...
  model text,               -- NULL: the engine's configured default for the provider
  active boolean NOT NULL DEFAULT false,
  -- the judge's last run on this provider
  judged_at timestamptz,
  judge_score numeric CHECK (judge_score IS NULL OR judge_score >= 0),
  judge_passed boolean,     -- true: within the allowed distance of the active provider's score; the switch's gate
  judge_prompt_version text,
  judge_run text,           -- the run's id or report path
  switched_at timestamptz,  -- when active last changed
  switched_by text,         -- who or what switched it (a person, 'judge', 'on-call')
  note text,
  created_at timestamptz NOT NULL DEFAULT now(),
  updated_at timestamptz NOT NULL DEFAULT now(),
  CONSTRAINT engine_providers_judge_has_time
    CHECK (judged_at IS NOT NULL OR (judge_score IS NULL AND judge_passed IS NULL AND judge_run IS NULL)),
  CONSTRAINT engine_providers_scope_role_provider UNIQUE NULLS NOT DISTINCT (organization_id, role, provider)
);
-- One active provider per scope and role (the global scope, NULL, is one scope).
CREATE UNIQUE INDEX IF NOT EXISTS engine_providers_one_active
  ON public.engine_providers (organization_id, role) NULLS NOT DISTINCT WHERE active;

DROP TRIGGER IF EXISTS engine_providers_updated_at ON public.engine_providers;
CREATE TRIGGER engine_providers_updated_at BEFORE UPDATE ON public.engine_providers
  FOR EACH ROW EXECUTE FUNCTION public.engine_set_updated_at();

-- Access: the service role only (as 443 and 444). RLS on with no policies, on purpose.
REVOKE ALL ON TABLE public.engine_providers FROM PUBLIC, anon, authenticated;
GRANT ALL ON TABLE public.engine_providers TO service_role;
ALTER TABLE public.engine_providers ENABLE ROW LEVEL SECURITY;

-- Make p_provider the active one for the scope (p_org NULL: global) and role; NULL p_provider makes none active
-- (a workspace then follows the global row). Returns the active row (NULL for none). Refuses, unless p_force, a
-- provider whose row, or for a workspace the global row of the same role and provider, the judge has not passed.
CREATE OR REPLACE FUNCTION public.engine_switch_provider(
  p_org text, p_role text, p_provider text, p_force boolean DEFAULT false, p_by text DEFAULT NULL
) RETURNS public.engine_providers AS $$
DECLARE v_target public.engine_providers; v_global_passed boolean;
BEGIN
  IF p_role IS NULL OR p_role NOT IN ('writer', 'reader', 'voice') THEN
    RAISE EXCEPTION 'engine_switch_provider: unknown role %', p_role USING ERRCODE = 'invalid_parameter_value';
  END IF;
  -- The scope's rows for the role, locked: two switches at once queue here.
  PERFORM 1 FROM public.engine_providers
   WHERE organization_id IS NOT DISTINCT FROM p_org AND role = p_role FOR UPDATE;

  IF p_provider IS NOT NULL THEN
    SELECT * INTO v_target FROM public.engine_providers
     WHERE organization_id IS NOT DISTINCT FROM p_org AND role = p_role AND provider = p_provider;
    IF v_target.id IS NULL THEN
      RAISE EXCEPTION 'engine_switch_provider: no % row for % in this scope', p_role, p_provider USING ERRCODE = 'no_data_found';
    END IF;
    IF v_target.active THEN
      RETURN v_target;
    END IF;
    IF NOT p_force AND v_target.judge_passed IS NOT TRUE THEN
      SELECT judge_passed INTO v_global_passed FROM public.engine_providers
       WHERE p_org IS NOT NULL AND organization_id IS NULL AND role = p_role AND provider = p_provider;
      IF v_global_passed IS NOT TRUE THEN
        RAISE EXCEPTION 'engine_switch_provider: % not passed by the judge for %; pass p_force to switch anyway', p_provider, p_role;
      END IF;
    END IF;
  END IF;

  UPDATE public.engine_providers SET active = false, switched_at = now(), switched_by = p_by
   WHERE organization_id IS NOT DISTINCT FROM p_org AND role = p_role AND active;
  IF p_provider IS NULL THEN
    RETURN NULL;
  END IF;
  UPDATE public.engine_providers SET active = true, switched_at = now(), switched_by = p_by
   WHERE id = v_target.id RETURNING * INTO v_target;
  RETURN v_target;
END;
$$ LANGUAGE plpgsql SET search_path = public, pg_temp;
-- Only the service role (the engine, the judge, an operator) may switch.
REVOKE ALL ON FUNCTION public.engine_switch_provider(text, text, text, boolean, text) FROM PUBLIC, anon, authenticated;
GRANT EXECUTE ON FUNCTION public.engine_switch_provider(text, text, text, boolean, text) TO service_role;

-- Seed: today's defaults, global (see the header). A second run adds nothing and changes no row already there.
INSERT INTO public.engine_providers (organization_id, role, provider, active, switched_at, switched_by, note) VALUES
  (NULL, 'writer', 'deepseek', true, now(), '550', 'today''s writer (LLM_PROVIDER default)'),
  (NULL, 'writer', 'gemini', false, NULL, NULL, 'the writer''s second provider (R4, E-R3); not judged yet'),
  (NULL, 'reader', 'deepseek', true, now(), '550', 'today''s readers; Gemini flash is their failover in the engine'),
  (NULL, 'reader', 'gemini', false, NULL, NULL, 'the readers'' failover today'),
  (NULL, 'voice', 'elevenlabs', true, now(), '550', 'today''s voice')
ON CONFLICT (organization_id, role, provider) DO NOTHING;

COMMENT ON TABLE public.engine_providers IS
  'Which provider the engine''s writer, readers and voice use, per workspace or global (NULL), with the judge''s last run; one active per scope and role. Never a key. Service role only.';
COMMENT ON FUNCTION public.engine_switch_provider(text, text, text, boolean, text) IS
  'Moves the active provider for a scope and role in one transaction; refuses one the judge has not passed unless forced. Service role only.';

-- Verify (read-only): the table with RLS on, the active rows.
SELECT tablename, rowsecurity FROM pg_tables WHERE schemaname = 'public' AND tablename = 'engine_providers';
SELECT coalesce(organization_id, 'global') AS scope, role, provider FROM public.engine_providers WHERE active ORDER BY 1, 2;
