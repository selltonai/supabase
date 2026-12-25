-- D1-12: migration 550's contract (engine_providers and engine_switch_provider). Run by
-- tests/run-engine-providers-contract.sh on a disposable database, after 442, 443, 444 and 550 twice (idempotency).
-- Lane E (E-R3) builds against what this file holds: the columns, the keys, the seed, the switch, the grants.

-- ---- 1. Shape --------------------------------------------------------------------------------------------------
DO $$
DECLARE got text; want text;
BEGIN
  SELECT string_agg(column_name || ' ' || data_type || ' ' || is_nullable, ', ' ORDER BY ordinal_position) INTO got
    FROM information_schema.columns WHERE table_schema = 'public' AND table_name = 'engine_providers';
  want := 'id uuid NO, organization_id text YES, role text NO, provider text NO, model text YES, active boolean NO, '
       || 'judged_at timestamp with time zone YES, judge_score numeric YES, judge_passed boolean YES, '
       || 'judge_prompt_version text YES, judge_run text YES, switched_at timestamp with time zone YES, '
       || 'switched_by text YES, note text YES, '
       || 'created_at timestamp with time zone NO, updated_at timestamp with time zone NO';
  IF got IS DISTINCT FROM want THEN RAISE EXCEPTION 'engine_providers columns: % (want %)', got, want; END IF;

  SELECT string_agg(indexname, ', ' ORDER BY indexname) INTO got
    FROM pg_indexes WHERE schemaname = 'public' AND tablename = 'engine_providers';
  want := 'engine_providers_one_active, engine_providers_pkey, engine_providers_scope_role_provider';
  IF got IS DISTINCT FROM want THEN RAISE EXCEPTION 'engine_providers indexes: % (want %)', got, want; END IF;

  IF to_regprocedure('public.engine_switch_provider(text, text, text, boolean, text)') IS NULL THEN
    RAISE EXCEPTION 'engine_switch_provider(text, text, text, boolean, text) is missing';
  END IF;
END $$;

-- ---- 2. Access: the service role only --------------------------------------------------------------------------
DO $$
DECLARE p text;
BEGIN
  FOREACH p IN ARRAY ARRAY['SELECT', 'INSERT', 'UPDATE', 'DELETE'] LOOP
    IF has_table_privilege('anon', 'public.engine_providers', p) OR has_table_privilege('authenticated', 'public.engine_providers', p) THEN
      RAISE EXCEPTION 'anon/authenticated have % on engine_providers', p;
    END IF;
    IF NOT has_table_privilege('service_role', 'public.engine_providers', p) THEN
      RAISE EXCEPTION 'service_role lacks % on engine_providers', p;
    END IF;
  END LOOP;
  IF has_function_privilege('anon', 'public.engine_switch_provider(text, text, text, boolean, text)', 'EXECUTE')
     OR has_function_privilege('authenticated', 'public.engine_switch_provider(text, text, text, boolean, text)', 'EXECUTE')
     OR NOT has_function_privilege('service_role', 'public.engine_switch_provider(text, text, text, boolean, text)', 'EXECUTE') THEN
    RAISE EXCEPTION 'engine_switch_provider grants are wrong';
  END IF;
  IF NOT (SELECT relrowsecurity FROM pg_class WHERE oid = 'public.engine_providers'::regclass) THEN
    RAISE EXCEPTION 'RLS is off on engine_providers';
  END IF;
  IF EXISTS (SELECT 1 FROM pg_policies WHERE schemaname = 'public' AND tablename = 'engine_providers') THEN
    RAISE EXCEPTION 'a policy exists on engine_providers; it is service-role only';
  END IF;
  IF (SELECT count(*) FROM pg_trigger WHERE tgrelid = 'public.engine_providers'::regclass AND NOT tgisinternal) <> 1 THEN
    RAISE EXCEPTION 'expected exactly one trigger on engine_providers after two applies';
  END IF;
END $$;

-- ---- 3. The seed: today's providers, global, after two applies --------------------------------------------------
DO $$
DECLARE got text;
BEGIN
  SELECT string_agg(role || ' ' || provider || ' ' || active || ' ' || coalesce(model, '-'), ', ' ORDER BY role, provider) INTO got
    FROM public.engine_providers WHERE organization_id IS NULL;
  IF got IS DISTINCT FROM 'reader deepseek true -, reader gemini false -, voice elevenlabs true -, writer deepseek true -, writer gemini false -' THEN
    RAISE EXCEPTION 'the seed: %', got;
  END IF;
END $$;

-- ---- 4. Keys, checks, the switch, the resolution ---------------------------------------------------------------
DO $$
DECLARE r public.engine_providers; n integer;
BEGIN
  -- One row per scope, role and provider; the global scope (NULL) counts as one scope.
  BEGIN
    INSERT INTO public.engine_providers (role, provider) VALUES ('writer', 'deepseek');
    RAISE EXCEPTION 'a second global writer deepseek row was accepted';
  EXCEPTION WHEN unique_violation THEN NULL; END;
  INSERT INTO public.engine_providers (role, provider, model) VALUES ('writer', 'gemini', 'gemini-2.5-flash')
  ON CONFLICT (organization_id, role, provider) DO UPDATE SET model = EXCLUDED.model;
  IF (SELECT model FROM public.engine_providers WHERE organization_id IS NULL AND role = 'writer' AND provider = 'gemini') <> 'gemini-2.5-flash' THEN
    RAISE EXCEPTION 'the upsert on (organization_id, role, provider) did not update the global row';
  END IF;
  -- One active row per scope and role.
  BEGIN
    UPDATE public.engine_providers SET active = true WHERE organization_id IS NULL AND role = 'writer' AND provider = 'gemini';
    RAISE EXCEPTION 'two active global writers were accepted';
  EXCEPTION WHEN unique_violation THEN NULL; END;

  -- Checks.
  BEGIN
    INSERT INTO public.engine_providers (role, provider) VALUES ('judge', 'deepseek');
    RAISE EXCEPTION 'an unknown role was accepted';
  EXCEPTION WHEN check_violation THEN NULL; END;
  BEGIN
    INSERT INTO public.engine_providers (role, provider) VALUES ('writer', 'Gemini Flash');
    RAISE EXCEPTION 'a provider that is not a lower-case word was accepted';
  EXCEPTION WHEN check_violation THEN NULL; END;
  BEGIN
    INSERT INTO public.engine_providers (role, provider, judge_passed) VALUES ('writer', 'anthropic', true);
    RAISE EXCEPTION 'a judge''s verdict with no run time was accepted';
  EXCEPTION WHEN check_violation THEN NULL; END;
  BEGIN
    INSERT INTO public.engine_providers (role, provider, judged_at, judge_score) VALUES ('writer', 'anthropic', now(), -1);
    RAISE EXCEPTION 'a negative judge score was accepted';
  EXCEPTION WHEN check_violation THEN NULL; END;
  BEGIN
    INSERT INTO public.engine_providers (organization_id, role, provider) VALUES ('org_nobody', 'writer', 'gemini');
    RAISE EXCEPTION 'a row for no organization was accepted';
  EXCEPTION WHEN foreign_key_violation THEN NULL; END;

  -- The switch refuses a provider the judge has not passed, unless forced; and a provider with no row.
  BEGIN
    PERFORM public.engine_switch_provider(NULL, 'writer', 'gemini');
    RAISE EXCEPTION 'a switch to an unjudged provider was allowed';
  EXCEPTION WHEN raise_exception THEN
    IF SQLERRM NOT LIKE 'engine_switch_provider: % not passed by the judge%' THEN RAISE; END IF;
  END;
  BEGIN
    PERFORM public.engine_switch_provider(NULL, 'writer', 'mistral');
    RAISE EXCEPTION 'a switch to a provider with no row was allowed';
  EXCEPTION WHEN no_data_found THEN NULL; END;

  -- The judge's last run on Gemini passes it; the switch then moves the one active row, stamped.
  UPDATE public.engine_providers
     SET judged_at = now(), judge_score = 86.5, judge_passed = true, judge_prompt_version = 'w-3f2a', judge_run = 'judge/2026-12-04'
   WHERE organization_id IS NULL AND role = 'writer' AND provider = 'gemini';
  r := public.engine_switch_provider(NULL, 'writer', 'gemini', false, 'zoran');
  IF r.provider <> 'gemini' OR NOT r.active OR r.switched_at IS NULL OR r.switched_by <> 'zoran' THEN
    RAISE EXCEPTION 'the switch returned %', row_to_json(r);
  END IF;
  SELECT count(*) INTO n FROM public.engine_providers WHERE organization_id IS NULL AND role = 'writer' AND active;
  IF n <> 1 THEN RAISE EXCEPTION '% active global writers after the switch', n; END IF;
  IF (SELECT active OR switched_at IS NULL FROM public.engine_providers
       WHERE organization_id IS NULL AND role = 'writer' AND provider = 'deepseek') THEN
    RAISE EXCEPTION 'deepseek is still active, or its switch time was not stamped';
  END IF;
  -- Again: nothing changes.
  r := public.engine_switch_provider(NULL, 'writer', 'gemini');
  IF r.switched_by <> 'zoran' THEN RAISE EXCEPTION 'a repeated switch changed the row: %', row_to_json(r); END IF;
  -- Forced back (an outage): no judge needed.
  r := public.engine_switch_provider(NULL, 'writer', 'deepseek', true, 'on-call');
  IF r.provider <> 'deepseek' OR NOT r.active THEN RAISE EXCEPTION 'the forced switch returned %', row_to_json(r); END IF;

  -- A workspace's own row wins over the global one; the judge's pass on the global row of that provider counts.
  INSERT INTO public.engine_providers (organization_id, role, provider) VALUES ('org_a', 'writer', 'gemini');
  r := public.engine_switch_provider('org_a', 'writer', 'gemini');
  IF NOT r.active OR r.organization_id <> 'org_a' THEN RAISE EXCEPTION 'the workspace switch returned %', row_to_json(r); END IF;
  IF (SELECT provider FROM public.engine_providers WHERE role = 'writer' AND active
        AND (organization_id = 'org_a' OR organization_id IS NULL) ORDER BY organization_id NULLS LAST LIMIT 1) <> 'gemini'
     OR (SELECT provider FROM public.engine_providers WHERE role = 'writer' AND active
        AND (organization_id = 'org_b' OR organization_id IS NULL) ORDER BY organization_id NULLS LAST LIMIT 1) <> 'deepseek' THEN
    RAISE EXCEPTION 'the resolution does not prefer the workspace''s own row';
  END IF;
  -- An unjudged provider for a workspace is refused like a global one.
  INSERT INTO public.engine_providers (organization_id, role, provider) VALUES ('org_b', 'writer', 'anthropic');
  BEGIN
    PERFORM public.engine_switch_provider('org_b', 'writer', 'anthropic');
    RAISE EXCEPTION 'a workspace switch to an unjudged provider was allowed';
  EXCEPTION WHEN raise_exception THEN
    IF SQLERRM NOT LIKE 'engine_switch_provider: % not passed by the judge%' THEN RAISE; END IF;
  END;
  -- No provider: the workspace follows the global row again.
  r := public.engine_switch_provider('org_a', 'writer', NULL, false, 'zoran');
  IF r.provider IS NOT NULL THEN RAISE EXCEPTION 'switching a workspace back returned a row: %', row_to_json(r); END IF;
  IF EXISTS (SELECT 1 FROM public.engine_providers WHERE organization_id = 'org_a' AND role = 'writer' AND active) THEN
    RAISE EXCEPTION 'the workspace still has an active writer';
  END IF;
  BEGIN
    PERFORM public.engine_switch_provider('org_a', 'judge', 'gemini');
    RAISE EXCEPTION 'an unknown role was switched';
  EXCEPTION WHEN invalid_parameter_value THEN NULL; END;

  -- The trigger keeps updated_at; a workspace's rows go with it.
  UPDATE public.engine_providers SET updated_at = '2000-01-01' WHERE organization_id IS NULL AND role = 'voice';
  UPDATE public.engine_providers SET note = 'ElevenLabs' WHERE organization_id IS NULL AND role = 'voice';
  IF (SELECT updated_at FROM public.engine_providers WHERE organization_id IS NULL AND role = 'voice') <= '2000-01-02' THEN
    RAISE EXCEPTION 'updated_at did not move';
  END IF;
  DELETE FROM public.organization WHERE id = 'org_a';
  IF EXISTS (SELECT 1 FROM public.engine_providers WHERE organization_id = 'org_a') THEN
    RAISE EXCEPTION 'a deleted workspace''s rows stayed';
  END IF;
  INSERT INTO public.organization (id, name) VALUES ('org_a', 'A');
END $$;

-- ---- 5. A signed-in user cannot read the rows ------------------------------------------------------------------
-- That they cannot switch is section 2's has_function_privilege check. Not called here: on the Supabase image
-- postgres:17.6.1.106 a call to a function the caller may not execute ends the backend with signal 11 (seen
-- 2026-12-04 on a clean container with a one-line SQL function; 15.8.1.100 answers "permission denied").
SET ROLE authenticated;
DO $$ BEGIN
  BEGIN
    PERFORM 1 FROM public.engine_providers LIMIT 1;
    RAISE EXCEPTION 'authenticated read engine_providers';
  EXCEPTION WHEN insufficient_privilege THEN NULL; END;
END $$;
RESET ROLE;

SELECT 'engine_providers contract (550) passed' AS result;
