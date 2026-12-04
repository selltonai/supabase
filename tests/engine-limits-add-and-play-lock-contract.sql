-- Migration 533's contract (lane E's asks: the atomic add for engine_limits, and the play lock). Run by
-- tests/run-engine-limits-add-and-play-lock-contract.sh on a disposable database, after 444 and 533 applied twice.
-- Each block is its own transaction and runs as the engine does: SET ROLE service_role (the key PostgREST is called with).
CREATE OR REPLACE FUNCTION contract_fixture.check(ok boolean, what text) RETURNS void
LANGUAGE plpgsql AS $$
BEGIN
  IF ok IS NOT TRUE THEN RAISE EXCEPTION 'contract: %', what; END IF;
END $$;
-- The SQLSTATE a call raises, '' when it raises none.
CREATE OR REPLACE FUNCTION contract_fixture.fails(p_sql text) RETURNS text
LANGUAGE plpgsql AS $$
BEGIN
  EXECUTE p_sql;
  RETURN '';
EXCEPTION WHEN OTHERS THEN
  RETURN SQLSTATE;
END $$;
GRANT USAGE ON SCHEMA contract_fixture TO service_role;
GRANT EXECUTE ON ALL FUNCTIONS IN SCHEMA contract_fixture TO service_role;

INSERT INTO public.organization (id, name) VALUES ('org_c533_a', 'A'), ('org_c533_b', 'B');

-- L1-L3. engine_limits_add ------------------------------------------------------------------------------
SET ROLE service_role;
DO $$
DECLARE got jsonb;
BEGIN
  got := public.engine_limits_add('org_c533_a', '', 'month', '2026-12', '{"llm_in": 100, "llm_out": 7}');
  PERFORM contract_fixture.check(got = '{"llm_in": 100, "llm_out": 7}', 'L1 the first add makes the row: ' || got::text);
  got := public.engine_limits_add('org_c533_a', '', 'month', '2026-12', '{"llm_in": 5, "search": 1}');
  PERFORM contract_fixture.check(got = '{"llm_in": 105, "llm_out": 7, "search": 1}',
                                 'L1 the second add sums key by key and keeps the others: ' || got::text);
  PERFORM contract_fixture.check((SELECT counts FROM public.engine_limits WHERE organization_id = 'org_c533_a'
                                    AND user_id = '' AND kind = 'month' AND period = '2026-12') = got,
                                 'L1 the answer is the row''s counts');
  got := public.engine_limits_add('org_c533_a', '', 'month', '2026-12', '{}');
  PERFORM contract_fixture.check(got = '{"llm_in": 105, "llm_out": 7, "search": 1}', 'L1 an empty add changes nothing');
  got := public.engine_limits_add('org_c533_a', '', 'month', '2026-12', '{"llm_in": 0.5}');
  PERFORM contract_fixture.check((got ->> 'llm_in')::numeric = 105.5, 'L1 a fraction adds: ' || got::text);

  -- L2. each row on its own: a person's month, the workspace's day, another workspace, a NULL person is ''.
  got := public.engine_limits_add('org_c533_a', 'user_1', 'month', '2026-12', '{"llm_in": 3}');
  PERFORM contract_fixture.check(got = '{"llm_in": 3}', 'L2 a person''s month is its own row');
  got := public.engine_limits_add('org_c533_a', NULL, 'day', '2026-12-04', '{"llm_in": 2}');
  PERFORM contract_fixture.check(got = '{"llm_in": 2}', 'L2 a day is its own row');
  PERFORM contract_fixture.check(EXISTS (SELECT 1 FROM public.engine_limits WHERE organization_id = 'org_c533_a'
                                          AND user_id = '' AND kind = 'day' AND period = '2026-12-04'),
                                 'L2 a NULL person is the workspace''s row ('''')');
  got := public.engine_limits_add('org_c533_b', '', 'month', '2026-12', '{"llm_in": 1}');
  PERFORM contract_fixture.check(got = '{"llm_in": 1}', 'L2 another workspace is its own row');
  PERFORM contract_fixture.check((SELECT counts ->> 'llm_in' FROM public.engine_limits WHERE organization_id = 'org_c533_a'
                                    AND user_id = '' AND kind = 'month' AND period = '2026-12') = '105.5',
                                 'L2 the other rows left the workspace''s month alone');

  -- L3. refused: what is not a count row, or not counts.
  PERFORM contract_fixture.check(contract_fixture.fails($q$SELECT public.engine_limits_add('org_c533_a', '', 'limit', '', '{"x": 1}')$q$) = '22023', 'L3 kind limit is refused');
  PERFORM contract_fixture.check(contract_fixture.fails($q$SELECT public.engine_limits_add('org_c533_a', '', 'week', '2026-49', '{"x": 1}')$q$) = '22023', 'L3 an unknown kind is refused');
  PERFORM contract_fixture.check(contract_fixture.fails($q$SELECT public.engine_limits_add('org_c533_a', '', 'month', '', '{"x": 1}')$q$) = '22023', 'L3 an empty period is refused');
  PERFORM contract_fixture.check(contract_fixture.fails($q$SELECT public.engine_limits_add('org_c533_a', '', 'month', '2026-12', '[1]')$q$) = '22023', 'L3 counts that are not an object are refused');
  PERFORM contract_fixture.check(contract_fixture.fails($q$SELECT public.engine_limits_add('org_c533_a', '', 'month', '2026-12', NULL)$q$) = '22023', 'L3 NULL counts are refused');
  PERFORM contract_fixture.check(contract_fixture.fails($q$SELECT public.engine_limits_add('org_c533_a', '', 'month', '2026-12', '{"x": "1"}')$q$) = '22023', 'L3 a count that is not a number is refused');
  PERFORM contract_fixture.check(contract_fixture.fails($q$SELECT public.engine_limits_add('org_c533_none', '', 'month', '2026-12', '{"x": 1}')$q$) = '23503', 'L3 an unknown workspace is refused by the key');
END $$;
RESET ROLE;

-- L4. updated_at moves on every add, so the engine's older read-then-write (state_rows.in_row, which checks
-- updated_at) still sees an add made meanwhile and reads again: both writers can run during the switch.
UPDATE public.engine_limits SET updated_at = '2000-01-01' WHERE organization_id = 'org_c533_b';
SET ROLE service_role;
DO $$ BEGIN
  PERFORM public.engine_limits_add('org_c533_b', '', 'month', '2026-12', '{"llm_in": 1}');
  PERFORM contract_fixture.check((SELECT updated_at > '2001-01-01' FROM public.engine_limits WHERE organization_id = 'org_c533_b'
                                    AND kind = 'month'), 'L4 an add moves updated_at');
  PERFORM contract_fixture.check((SELECT limit_usd IS NULL AND warned_month IS NULL FROM public.engine_limits
                                   WHERE organization_id = 'org_c533_b' AND kind = 'month'), 'L4 an add writes only counts');
END $$;
RESET ROLE;

-- P1-P4. engine_play_lock / engine_play_unlock -----------------------------------------------------------
SET ROLE service_role;
DO $$ BEGIN
  PERFORM contract_fixture.check(public.engine_play_lock('org_c533_a', 'play_1', 'h1', 60), 'P1 a free play is taken');
  PERFORM contract_fixture.check(NOT public.engine_play_lock('org_c533_a', 'play_1', 'h2', 60), 'P1 a held play is refused to another holder');
  PERFORM contract_fixture.check(public.engine_play_lock('org_c533_a', 'play_1', 'h1', 120), 'P1 the holder renews');
  PERFORM contract_fixture.check((SELECT expires_at > now() + interval '100 seconds' FROM public.engine_play_leases
                                   WHERE organization_id = 'org_c533_a' AND play_id = 'play_1'), 'P1 a renewal moves the end');
  PERFORM contract_fixture.check(public.engine_play_lock('org_c533_a', 'play_2', 'h2'), 'P2 another play is free (default seconds)');
  PERFORM contract_fixture.check(public.engine_play_lock('org_c533_b', 'play_1', 'h2'), 'P2 the same play id in another workspace is free');
  PERFORM contract_fixture.check((SELECT expires_at BETWEEN now() + interval '59 seconds' AND now() + interval '61 seconds'
                                    FROM public.engine_play_leases WHERE organization_id = 'org_c533_a' AND play_id = 'play_2'),
                                 'P2 the default lease is 60 seconds');
  PERFORM contract_fixture.check(NOT public.engine_play_unlock('org_c533_a', 'play_1', 'h2'), 'P3 only the holder releases');
  PERFORM contract_fixture.check(public.engine_play_unlock('org_c533_a', 'play_2', 'h2'), 'P3 the holder releases');
  PERFORM contract_fixture.check(NOT EXISTS (SELECT 1 FROM public.engine_play_leases WHERE organization_id = 'org_c533_a'
                                               AND play_id = 'play_2'), 'P3 a release removes the row');
  PERFORM contract_fixture.check(NOT public.engine_play_unlock('org_c533_a', 'play_2', 'h2'), 'P3 a second release is false');
  PERFORM contract_fixture.check(public.engine_play_lock('org_c533_a', 'play_2', 'h3'), 'P3 a released play is free');

  PERFORM contract_fixture.check(contract_fixture.fails($q$SELECT public.engine_play_lock('org_c533_a', 'play_9', '', 60)$q$) = '22023', 'P4 an empty holder is refused');
  PERFORM contract_fixture.check(contract_fixture.fails($q$SELECT public.engine_play_lock('org_c533_a', 'play_9', NULL, 60)$q$) = '22023', 'P4 a NULL holder is refused');
  PERFORM contract_fixture.check(contract_fixture.fails($q$SELECT public.engine_play_lock('org_c533_a', 'play_9', 'h', 0)$q$) = '22023', 'P4 zero seconds is refused');
  PERFORM contract_fixture.check(contract_fixture.fails($q$SELECT public.engine_play_lock('org_c533_a', 'play_9', 'h', 901)$q$) = '22023', 'P4 over 900 seconds is refused');
  PERFORM contract_fixture.check(contract_fixture.fails($q$SELECT public.engine_play_lock('org_c533_a', '', 'h', 60)$q$) = '22023', 'P4 an empty play is refused');
  PERFORM contract_fixture.check(contract_fixture.fails($q$SELECT public.engine_play_lock('org_c533_none', 'play_9', 'h', 60)$q$) = '23503', 'P4 an unknown workspace is refused by the key');
END $$;
RESET ROLE;

-- P5. A holder that died: its lease runs out and the next holder takes the play; the dead one can no longer renew
-- or release it.
UPDATE public.engine_play_leases SET expires_at = now() - interval '1 second'
 WHERE organization_id = 'org_c533_a' AND play_id = 'play_1';
SET ROLE service_role;
DO $$ BEGIN
  PERFORM contract_fixture.check(public.engine_play_lock('org_c533_a', 'play_1', 'h2', 60), 'P5 a lease that ran out is taken');
  PERFORM contract_fixture.check(NOT public.engine_play_lock('org_c533_a', 'play_1', 'h1', 60), 'P5 the old holder cannot renew');
  PERFORM contract_fixture.check(NOT public.engine_play_unlock('org_c533_a', 'play_1', 'h1'), 'P5 the old holder cannot release');
  PERFORM contract_fixture.check((SELECT holder FROM public.engine_play_leases WHERE organization_id = 'org_c533_a'
                                    AND play_id = 'play_1') = 'h2', 'P5 the new holder keeps it');
END $$;
RESET ROLE;

-- P6. A deleted workspace takes its leases and its counts with it.
DO $$ BEGIN
  DELETE FROM public.organization WHERE id = 'org_c533_b';
  PERFORM contract_fixture.check(NOT EXISTS (SELECT 1 FROM public.engine_play_leases WHERE organization_id = 'org_c533_b')
                                 AND NOT EXISTS (SELECT 1 FROM public.engine_limits WHERE organization_id = 'org_c533_b'),
                                 'P6 a deleted workspace''s rows go');
END $$;

-- G. Access: the service role only, as 444.
DO $$
DECLARE f text;
BEGIN
  FOREACH f IN ARRAY ARRAY['public.engine_limits_add(text, text, text, text, jsonb)',
                           'public.engine_play_lock(text, text, text, integer)',
                           'public.engine_play_unlock(text, text, text)'] LOOP
    PERFORM contract_fixture.check(has_function_privilege('service_role', f, 'EXECUTE'), 'G service_role runs ' || f);
    PERFORM contract_fixture.check(NOT has_function_privilege('anon', f, 'EXECUTE'), 'G anon cannot run ' || f);
    PERFORM contract_fixture.check(NOT has_function_privilege('authenticated', f, 'EXECUTE'), 'G authenticated cannot run ' || f);
    PERFORM contract_fixture.check(NOT EXISTS (SELECT 1 FROM pg_proc p WHERE p.oid = f::regprocedure AND p.prosecdef),
                                   'G ' || f || ' runs as its caller (SECURITY INVOKER)');
  END LOOP;
  PERFORM contract_fixture.check(NOT has_table_privilege('anon', 'public.engine_play_leases', 'SELECT')
                                 AND NOT has_table_privilege('authenticated', 'public.engine_play_leases', 'SELECT')
                                 AND has_table_privilege('service_role', 'public.engine_play_leases', 'INSERT'),
                                 'G engine_play_leases is the service role''s only');
  PERFORM contract_fixture.check((SELECT relrowsecurity FROM pg_class WHERE oid = 'public.engine_play_leases'::regclass),
                                 'G engine_play_leases has RLS on');
END $$;

SELECT 'engine limits add and play lock contract: passed' AS result;
