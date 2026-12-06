\set ON_ERROR_STOP on

-- 477 (C68, contract 6.5): crm_usage_counters, crm_usage_window, bump_crm_usage, crm_usage_counts,
-- purge_crm_usage_counters. Run with tests/run-crm-usage-limits-contract.sh. Everything rolls back.
BEGIN;

CREATE FUNCTION pg_temp.refused(p_sql TEXT, p_state TEXT, p_detail TEXT) RETURNS TEXT
LANGUAGE plpgsql AS $$
DECLARE
  v_state TEXT;
  v_detail TEXT;
  v_hint TEXT;
BEGIN
  BEGIN
    EXECUTE p_sql;
  EXCEPTION WHEN OTHERS THEN
    GET STACKED DIAGNOSTICS v_state = RETURNED_SQLSTATE, v_detail = PG_EXCEPTION_DETAIL, v_hint = PG_EXCEPTION_HINT;
    IF v_state <> p_state OR COALESCE(v_detail, '') <> COALESCE(p_detail, '') THEN
      RAISE EXCEPTION 'expected % % for [%], got % % %', p_state, p_detail, LEFT(p_sql, 160), v_state, v_detail, SQLERRM;
    END IF;
    RETURN COALESCE(v_hint, '');
  END;
  RAISE EXCEPTION 'expected % % for [%], got no error', p_state, p_detail, LEFT(p_sql, 160);
END;
$$;

CREATE FUNCTION pg_temp.eq(p_got ANYELEMENT, p_want ANYELEMENT, p_what TEXT) RETURNS VOID
LANGUAGE plpgsql AS $$
BEGIN
  IF p_got IS DISTINCT FROM p_want THEN
    RAISE EXCEPTION '%: got %, want %', p_what, p_got, p_want;
  END IF;
END;
$$;

INSERT INTO public.organization (id, name) VALUES ('org_crm_ul_a', 'Limits A'), ('org_crm_ul_b', 'Limits B');

-- 1. Windows: UTC day for followup_draft and record_summary, UTC hour for export_hour, whatever the session zone.
SET LOCAL timezone = 'Pacific/Auckland';
DO $$
BEGIN
  PERFORM pg_temp.eq(public.crm_usage_window('followup_draft', '2026-12-02 23:30:00+00'), TIMESTAMPTZ '2026-12-02 00:00:00+00', '1 day window');
  PERFORM pg_temp.eq(public.crm_usage_window('record_summary', '2026-12-03 00:00:00+00'), TIMESTAMPTZ '2026-12-03 00:00:00+00', '1 a new UTC day');
  PERFORM pg_temp.eq(public.crm_usage_window('export_hour', '2026-12-02 10:59:59+00'), TIMESTAMPTZ '2026-12-02 10:00:00+00', '1 hour window');
  PERFORM pg_temp.eq(public.crm_usage_window('export_hour', '2026-12-02 11:00:00+00'), TIMESTAMPTZ '2026-12-02 11:00:00+00', '1 next hour');
END $$;
RESET timezone;

-- 2. bump_crm_usage: counts up to the limit, then false and nothing counted.
DO $$
DECLARE
  v BOOLEAN;
BEGIN
  FOR i IN 1..3 LOOP
    v := public.bump_crm_usage('org_crm_ul_a', 'followup_draft', 3, '2026-12-02 09:00:00+00');
    PERFORM pg_temp.eq(v, TRUE, '2 bump ' || i || ' under the limit');
  END LOOP;
  v := public.bump_crm_usage('org_crm_ul_a', 'followup_draft', 3, '2026-12-02 18:00:00+00');
  PERFORM pg_temp.eq(v, FALSE, '2 the fourth is refused');
  PERFORM pg_temp.eq((SELECT count FROM public.crm_usage_counters WHERE organization_id = 'org_crm_ul_a' AND kind = 'followup_draft'),
                     3, '2 a refused bump counts nothing');
  -- A higher limit (a changed Modal constant) lets the same window go on.
  PERFORM pg_temp.eq(public.bump_crm_usage('org_crm_ul_a', 'followup_draft', 4, '2026-12-02 19:00:00+00'), TRUE, '2 a higher limit counts');
  PERFORM pg_temp.eq(public.bump_crm_usage('org_crm_ul_a', 'followup_draft', 4, '2026-12-02 19:00:00+00'), FALSE, '2 then stops again');
  -- The next UTC day starts from zero; another workspace and another kind are apart.
  PERFORM pg_temp.eq(public.bump_crm_usage('org_crm_ul_a', 'followup_draft', 3, '2026-12-03 00:00:01+00'), TRUE, '2 next day');
  PERFORM pg_temp.eq(public.bump_crm_usage('org_crm_ul_b', 'followup_draft', 3, '2026-12-02 09:00:00+00'), TRUE, '2 workspace B');
  PERFORM pg_temp.eq(public.bump_crm_usage('org_crm_ul_a', 'record_summary', 500, '2026-12-02 09:00:00+00'), TRUE, '2 another kind');
END $$;

-- 3. export_hour: 5 an hour, the next hour starts again.
DO $$
BEGIN
  FOR i IN 1..5 LOOP
    PERFORM pg_temp.eq(public.bump_crm_usage('org_crm_ul_a', 'export_hour', 5, ('2026-12-02 10:' || LPAD((i * 10)::TEXT, 2, '0') || ':00+00')::TIMESTAMPTZ), TRUE, '3 export ' || i);
  END LOOP;
  PERFORM pg_temp.eq(public.bump_crm_usage('org_crm_ul_a', 'export_hour', 5, '2026-12-02 10:59:00+00'), FALSE, '3 the sixth in the hour');
  PERFORM pg_temp.eq(public.bump_crm_usage('org_crm_ul_a', 'export_hour', 5, '2026-12-02 11:00:00+00'), TRUE, '3 the next hour');
END $$;

-- 4. A limit of 0 or less never counts and writes no row.
DO $$
BEGIN
  PERFORM pg_temp.eq(public.bump_crm_usage('org_crm_ul_b', 'record_summary', 0, '2026-12-02 09:00:00+00'), FALSE, '4 limit 0');
  PERFORM pg_temp.eq(public.bump_crm_usage('org_crm_ul_b', 'record_summary', -1, '2026-12-02 09:00:00+00'), FALSE, '4 limit below 0');
  PERFORM pg_temp.eq((SELECT COUNT(*)::INTEGER FROM public.crm_usage_counters WHERE organization_id = 'org_crm_ul_b' AND kind = 'record_summary'),
                     0, '4 no row');
END $$;

-- 5. Bad input: 22023 input_invalid with the field in the hint.
DO $$
BEGIN
  PERFORM pg_temp.eq(pg_temp.refused($q$SELECT public.bump_crm_usage('org_crm_ul_a', 'lessons_build', 1)$q$, '22023', 'input_invalid'),
                     '{"field": "p_kind"}', '5 unknown kind');
  PERFORM pg_temp.eq(pg_temp.refused($q$SELECT public.bump_crm_usage('org_crm_ul_a', 'import_running', 3)$q$, '22023', 'input_invalid'),
                     '{"field": "p_kind"}', '5 running imports are not a counter');
  PERFORM pg_temp.eq(pg_temp.refused($q$SELECT public.bump_crm_usage(' ', 'followup_draft', 1)$q$, '22023', 'input_invalid'),
                     '{"field": "p_organization_id"}', '5 no workspace');
  PERFORM pg_temp.eq(pg_temp.refused($q$SELECT public.bump_crm_usage('org_crm_ul_a', 'followup_draft', NULL)$q$, '22023', 'input_invalid'),
                     '{"field": "p_limit"}', '5 no limit');
  PERFORM pg_temp.eq(pg_temp.refused($q$SELECT public.bump_crm_usage('org_crm_ul_a', 'followup_draft', 1, NULL)$q$, '22023', 'input_invalid'),
                     '{"field": "p_at"}', '5 no moment');
  PERFORM pg_temp.eq(pg_temp.refused($q$SELECT public.purge_crm_usage_counters(NOW(), 0)$q$, '22023', 'input_invalid'),
                     '{"field": "p_days"}', '5 purge needs days');
END $$;

DO $$
DECLARE
  v_state TEXT;
BEGIN
  BEGIN
    PERFORM public.bump_crm_usage('org_missing', 'followup_draft', 1);
  EXCEPTION WHEN OTHERS THEN
    GET STACKED DIAGNOSTICS v_state = RETURNED_SQLSTATE;
  END;
  PERFORM pg_temp.eq(v_state, '23503', '5 an unknown workspace');
END $$;

-- 6. crm_usage_counts: the current windows, 0 when there is no row.
DO $$
DECLARE
  j JSONB;
BEGIN
  j := public.crm_usage_counts('org_crm_ul_a', '2026-12-02 10:30:00+00');
  PERFORM pg_temp.eq(j, '{"followup_draft": 4, "record_summary": 1, "export_hour": 5}'::JSONB, '6 counts of A at 10:30');
  j := public.crm_usage_counts('org_crm_ul_a', '2026-12-02 12:30:00+00');
  PERFORM pg_temp.eq(j->'export_hour', '0'::JSONB, '6 no export in this hour');
  j := public.crm_usage_counts('org_crm_ul_b', '2026-12-04 00:00:00+00');
  PERFORM pg_temp.eq(j, '{"followup_draft": 0, "record_summary": 0, "export_hour": 0}'::JSONB, '6 a day with nothing');
END $$;

-- 7. purge: windows that started more than 30 days before p_now go, newer ones stay.
DO $$
DECLARE
  v INTEGER;
BEGIN
  INSERT INTO public.crm_usage_counters (organization_id, kind, window_start, count) VALUES
    ('org_crm_ul_b', 'followup_draft', '2026-10-01 00:00:00+00', 7),
    ('org_crm_ul_b', 'export_hour', '2026-11-01 08:00:00+00', 2);
  v := public.purge_crm_usage_counters('2026-12-02 09:00:00+00');
  PERFORM pg_temp.eq(v, 2, '7 two old windows deleted');
  PERFORM pg_temp.eq((SELECT COUNT(*)::INTEGER FROM public.crm_usage_counters WHERE window_start < '2026-11-02'), 0, '7 nothing old left');
  PERFORM pg_temp.eq((SELECT COUNT(*)::INTEGER FROM public.crm_usage_counters WHERE organization_id = 'org_crm_ul_a') > 0, TRUE, '7 current windows kept');
END $$;

-- 8. Service role only; RLS on; a deleted workspace takes its counters.
DO $$
BEGIN
  PERFORM pg_temp.eq(has_function_privilege('anon', 'public.bump_crm_usage(text, text, integer, timestamptz)', 'EXECUTE'), FALSE, '8 anon');
  PERFORM pg_temp.eq(has_function_privilege('authenticated', 'public.bump_crm_usage(text, text, integer, timestamptz)', 'EXECUTE'), FALSE, '8 authenticated');
  PERFORM pg_temp.eq(has_function_privilege('service_role', 'public.bump_crm_usage(text, text, integer, timestamptz)', 'EXECUTE'), TRUE, '8 service role');
  PERFORM pg_temp.eq(has_function_privilege('authenticated', 'public.crm_usage_counts(text, timestamptz)', 'EXECUTE'), FALSE, '8 counts not for the app user');
  PERFORM pg_temp.eq(has_table_privilege('authenticated', 'public.crm_usage_counters', 'SELECT'), FALSE, '8 table closed');
  PERFORM pg_temp.eq((SELECT relrowsecurity FROM pg_class WHERE oid = 'public.crm_usage_counters'::REGCLASS), TRUE, '8 RLS on');
  DELETE FROM public.organization WHERE id = 'org_crm_ul_b';
  PERFORM pg_temp.eq((SELECT COUNT(*)::INTEGER FROM public.crm_usage_counters WHERE organization_id = 'org_crm_ul_b'), 0, '8 cascade');
END $$;

ROLLBACK;
\echo 'crm-usage-limits-contract passed'
