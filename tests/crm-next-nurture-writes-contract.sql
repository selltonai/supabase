\set ON_ERROR_STOP on

-- 475 (for lane M's M-7): set_crm_deal_next_nurture and seed_crm_next_nurture write next_nurture_at of open deals of
-- one workspace and keep updated_at (so I-12's undo still sees an imported deal as untouched). Run with
-- tests/run-crm-next-nurture-writes-contract.sh. Everything rolls back.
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

INSERT INTO public.organization (id, name) VALUES ('org_crm_nw_a', 'Writes A'), ('org_crm_nw_b', 'Writes B');
INSERT INTO public.companies (id, organization_id, name)
SELECT ('c4750000-0000-4000-8000-0000000000' || LPAD(n::TEXT, 2, '0'))::UUID, 'org_crm_nw_a', 'Co ' || n
FROM GENERATE_SERIES(1, 6) n;
INSERT INTO public.companies (id, organization_id, name) VALUES ('c4750000-0000-4000-8000-000000000099', 'org_crm_nw_b', 'B co');

-- A: 1 to 4 open with follow-ups on, 5 open with follow-ups off, 6 Won. B: one open deal.
INSERT INTO public.deals (id, organization_id, company_id, name, stage, source_kind, nurture_enabled, created_at)
SELECT ('d4750000-0000-4000-8000-0000000000' || LPAD(n::TEXT, 2, '0'))::UUID, 'org_crm_nw_a',
       ('c4750000-0000-4000-8000-0000000000' || LPAD(n::TEXT, 2, '0'))::UUID, 'Deal ' || n, 'LEAD', 'import', n <> 5,
       NOW() - (10 - n) * INTERVAL '1 day'
FROM GENERATE_SERIES(1, 6) n;
INSERT INTO public.deals (id, organization_id, company_id, name, stage, source_kind)
VALUES ('d4750000-0000-4000-8000-000000000099', 'org_crm_nw_b', 'c4750000-0000-4000-8000-000000000099', 'B deal', 'LEAD', 'import');
UPDATE public.deals SET stage = 'WON' WHERE id = 'd4750000-0000-4000-8000-000000000006';
-- An old updated_at on every deal, as when an import finished a while ago (NOW() is one value in this transaction,
-- so without it a write that moved updated_at could not be told apart). Written past 349's trigger.
CREATE TEMP TABLE before_rows AS SELECT id, updated_at FROM public.deals WHERE organization_id IN ('org_crm_nw_a', 'org_crm_nw_b');
DO $$
BEGIN
  ALTER TABLE public.deals DISABLE TRIGGER trg_prepare_crm_deal_update;
  UPDATE public.deals SET updated_at = TIMESTAMPTZ '2026-11-01 00:00:00+00'
  WHERE organization_id IN ('org_crm_nw_a', 'org_crm_nw_b');
  ALTER TABLE public.deals ENABLE TRIGGER trg_prepare_crm_deal_update;
  UPDATE before_rows SET updated_at = TIMESTAMPTZ '2026-11-01 00:00:00+00';
END $$;

-- 1. set_crm_deal_next_nurture: open deals of the workspace only, updated_at kept, the count of rows written.
DO $$
DECLARE
  v INTEGER;
BEGIN
  v := public.set_crm_deal_next_nurture('org_crm_nw_a', '[
    {"deal_id": "d4750000-0000-4000-8000-000000000001", "next_nurture_at": "2026-12-05T09:00:00Z"},
    {"deal_id": "d4750000-0000-4000-8000-000000000005", "next_nurture_at": "2026-12-06T09:00:00+01:00"},
    {"deal_id": "d4750000-0000-4000-8000-000000000006", "next_nurture_at": "2026-12-05T09:00:00Z"},
    {"deal_id": "d4750000-0000-4000-8000-000000000099", "next_nurture_at": "2026-12-05T09:00:00Z"},
    {"deal_id": "00000000-0000-4000-8000-000000000000", "next_nurture_at": "2026-12-05T09:00:00Z"}
  ]');
  PERFORM pg_temp.eq(v, 2, '1 two open deals of A written');
  PERFORM pg_temp.eq((SELECT next_nurture_at FROM public.deals WHERE id = 'd4750000-0000-4000-8000-000000000001'),
                     TIMESTAMPTZ '2026-12-05 09:00:00+00', '1 deal 1');
  PERFORM pg_temp.eq((SELECT next_nurture_at FROM public.deals WHERE id = 'd4750000-0000-4000-8000-000000000005'),
                     TIMESTAMPTZ '2026-12-06 08:00:00+00', '1 deal 5 (follow-ups off is still written)');
  PERFORM pg_temp.eq((SELECT next_nurture_at FROM public.deals WHERE id = 'd4750000-0000-4000-8000-000000000006'),
                     NULL::TIMESTAMPTZ, '1 Won deal untouched');
  PERFORM pg_temp.eq((SELECT next_nurture_at FROM public.deals WHERE id = 'd4750000-0000-4000-8000-000000000099'),
                     NULL::TIMESTAMPTZ, '1 B deal untouched');
  PERFORM pg_temp.eq((SELECT COUNT(*) FROM public.deals d JOIN before_rows b ON b.id = d.id
                      WHERE d.updated_at IS DISTINCT FROM b.updated_at), 0::BIGINT, '1 updated_at kept');
  PERFORM pg_temp.eq(COALESCE(current_setting('app.crm_keep_updated_at', TRUE), ''), '', '1 switch put back');

  -- The same value again writes nothing; null clears it.
  v := public.set_crm_deal_next_nurture('org_crm_nw_a',
    '[{"deal_id": "d4750000-0000-4000-8000-000000000001", "next_nurture_at": "2026-12-05T09:00:00Z"}]');
  PERFORM pg_temp.eq(v, 0, '1 same value');
  v := public.set_crm_deal_next_nurture('org_crm_nw_a',
    '[{"deal_id": "d4750000-0000-4000-8000-000000000001", "next_nurture_at": null}]');
  PERFORM pg_temp.eq(v, 1, '1 cleared');
  PERFORM pg_temp.eq((SELECT next_nurture_at FROM public.deals WHERE id = 'd4750000-0000-4000-8000-000000000001'),
                     NULL::TIMESTAMPTZ, '1 null');
  PERFORM pg_temp.eq((SELECT COUNT(*) FROM public.deal_activities WHERE deal_id::TEXT LIKE 'd4750000%'
                      AND activity_type <> 'deal_created' AND activity_type <> 'stage_change'), 0::BIGINT,
                     '1 no timeline row');
END $$;

-- 2. Refusals: 22023 items_invalid with the place.
DO $$
DECLARE
  v_sql TEXT := 'SELECT public.set_crm_deal_next_nurture(''org_crm_nw_a'', ';
BEGIN
  PERFORM pg_temp.eq(pg_temp.refused(v_sql || '''[]'')', '22023', 'items_invalid')::JSONB, '{"field": "items"}'::JSONB, '2 empty');
  PERFORM pg_temp.eq(pg_temp.refused(v_sql || '''{}'')', '22023', 'items_invalid')::JSONB, '{"field": "items"}'::JSONB, '2 object');
  PERFORM pg_temp.eq(pg_temp.refused(v_sql || 'NULL)', '22023', 'items_invalid')::JSONB, '{"field": "items"}'::JSONB, '2 null');
  PERFORM pg_temp.refused(v_sql || QUOTE_LITERAL((SELECT JSONB_AGG(JSONB_BUILD_OBJECT('deal_id', GEN_RANDOM_UUID(),
                            'next_nurture_at', NULL)) FROM GENERATE_SERIES(1, 501))::TEXT) || ')', '22023', 'items_invalid');
  PERFORM pg_temp.eq(pg_temp.refused(v_sql || '''[{"deal_id": "d4750000-0000-4000-8000-000000000001", "next_nurture_at": null},
                       {"deal_id": "x", "next_nurture_at": null}]'')', '22023', 'items_invalid')::JSONB,
                     '{"index": 1, "field": "deal_id"}'::JSONB, '2 bad id');
  PERFORM pg_temp.eq(pg_temp.refused(v_sql || '''[{"deal_id": "d4750000-0000-4000-8000-000000000001", "next_nurture_at": null},
                       {"deal_id": "d4750000-0000-4000-8000-000000000001", "next_nurture_at": null}]'')', '22023', 'items_invalid')::JSONB,
                     '{"index": 1, "field": "deal_id"}'::JSONB, '2 twice');
  PERFORM pg_temp.eq(pg_temp.refused(v_sql || '''[{"deal_id": "d4750000-0000-4000-8000-000000000001", "next_nurture_at": "soon"}]'')',
                     '22023', 'items_invalid')::JSONB, '{"index": 0, "field": "next_nurture_at"}'::JSONB, '2 bad time');
  PERFORM pg_temp.eq(pg_temp.refused(v_sql || '''[{"deal_id": "d4750000-0000-4000-8000-000000000001", "next_nurture_at": 5}]'')',
                     '22023', 'items_invalid')::JSONB, '{"index": 0, "field": "next_nurture_at"}'::JSONB, '2 number');
  PERFORM pg_temp.eq(pg_temp.refused(v_sql || '''[{"deal_id": "d4750000-0000-4000-8000-000000000001", "next_nurture_at": "infinity"}]'')',
                     '22023', 'items_invalid')::JSONB, '{"index": 0, "field": "next_nurture_at"}'::JSONB, '2 infinity');
  PERFORM pg_temp.eq(pg_temp.refused(v_sql || '''[{"deal_id": "d4750000-0000-4000-8000-000000000001"}]'')',
                     '22023', 'items_invalid')::JSONB, '{"index": 0, "field": "item"}'::JSONB, '2 no time key');
  PERFORM pg_temp.eq(pg_temp.refused(v_sql || '''[{"deal_id": "d4750000-0000-4000-8000-000000000001", "next_nurture_at": null, "x": 1}]'')',
                     '22023', 'items_invalid')::JSONB, '{"index": 0, "field": "item"}'::JSONB, '2 unknown key');
  PERFORM pg_temp.refused('SELECT public.set_crm_deal_next_nurture(NULL, ''[{"deal_id": "d4750000-0000-4000-8000-000000000001", "next_nurture_at": null}]'')',
                          '22023', 'items_invalid');
END $$;

-- 3. seed_crm_next_nurture: open, follow-ups on, no time yet; oldest first; p_limit; updated_at kept; again gives 0.
DO $$
DECLARE
  v INTEGER;
BEGIN
  UPDATE public.deals SET next_nurture_at = TIMESTAMPTZ '2026-12-09 00:00:00+00'
  WHERE id = 'd4750000-0000-4000-8000-000000000004';
  -- Due: deals 1, 2, 3 of A (4 has a time, 5 has follow-ups off, 6 is Won).
  v := public.seed_crm_next_nurture('org_crm_nw_a', TIMESTAMPTZ '2026-12-02 10:00:00+00', 2);
  PERFORM pg_temp.eq(v, 2, '3 limit');
  PERFORM pg_temp.eq((SELECT ARRAY_AGG(RIGHT(id::TEXT, 1) ORDER BY id) FROM public.deals
                      WHERE organization_id = 'org_crm_nw_a' AND next_nurture_at = TIMESTAMPTZ '2026-12-02 10:00:00+00'),
                     ARRAY['1', '2'], '3 oldest first');
  v := public.seed_crm_next_nurture('org_crm_nw_a', TIMESTAMPTZ '2026-12-02 10:00:00+00');
  PERFORM pg_temp.eq(v, 1, '3 the rest');
  v := public.seed_crm_next_nurture('org_crm_nw_a', TIMESTAMPTZ '2026-12-02 10:00:00+00');
  PERFORM pg_temp.eq(v, 0, '3 nothing left');
  PERFORM pg_temp.eq((SELECT next_nurture_at FROM public.deals WHERE id = 'd4750000-0000-4000-8000-000000000004'),
                     TIMESTAMPTZ '2026-12-09 00:00:00+00', '3 a set time stays');
  PERFORM pg_temp.eq((SELECT next_nurture_at FROM public.deals WHERE id = 'd4750000-0000-4000-8000-000000000005'),
                     TIMESTAMPTZ '2026-12-06 08:00:00+00', '3 follow-ups off untouched');
  PERFORM pg_temp.eq((SELECT next_nurture_at FROM public.deals WHERE id = 'd4750000-0000-4000-8000-000000000099'),
                     NULL::TIMESTAMPTZ, '3 other workspace untouched');
  PERFORM pg_temp.eq((SELECT COUNT(*) FROM public.deals d JOIN before_rows b ON b.id = d.id
                      WHERE d.id <> 'd4750000-0000-4000-8000-000000000004' AND d.updated_at IS DISTINCT FROM b.updated_at),
                     0::BIGINT, '3 updated_at kept');
  PERFORM pg_temp.refused('SELECT public.seed_crm_next_nurture(''org_crm_nw_a'', NULL)', '22023', 'input_invalid');
  PERFORM pg_temp.refused('SELECT public.seed_crm_next_nurture(''org_crm_nw_a'', NOW(), 0)', '22023', 'input_invalid');
  PERFORM pg_temp.refused('SELECT public.seed_crm_next_nurture(''org_crm_nw_a'', NOW(), 501)', '22023', 'input_invalid');
  PERFORM pg_temp.refused('SELECT public.seed_crm_next_nurture('''', NOW())', '22023', 'input_invalid');
END $$;

-- 4. A caller's own switch is put back; grants are the service role's only.
DO $$
DECLARE
  v_fn TEXT;
BEGIN
  PERFORM set_config('app.crm_keep_updated_at', 'on', TRUE);
  PERFORM public.seed_crm_next_nurture('org_crm_nw_b', NOW());
  PERFORM pg_temp.eq(current_setting('app.crm_keep_updated_at', TRUE), 'on', '4 switch put back to on');
  PERFORM set_config('app.crm_keep_updated_at', '', TRUE);
  FOREACH v_fn IN ARRAY ARRAY['public.set_crm_deal_next_nurture(TEXT, JSONB)',
                              'public.seed_crm_next_nurture(TEXT, TIMESTAMPTZ, INTEGER)'] LOOP
    PERFORM pg_temp.eq(HAS_FUNCTION_PRIVILEGE('service_role', v_fn, 'EXECUTE'), TRUE, '4 service_role ' || v_fn);
    PERFORM pg_temp.eq(HAS_FUNCTION_PRIVILEGE('authenticated', v_fn, 'EXECUTE'), FALSE, '4 authenticated ' || v_fn);
    PERFORM pg_temp.eq(HAS_FUNCTION_PRIVILEGE('anon', v_fn, 'EXECUTE'), FALSE, '4 anon ' || v_fn);
    PERFORM pg_temp.eq(HAS_FUNCTION_PRIVILEGE('public', v_fn, 'EXECUTE'), FALSE, '4 public ' || v_fn);
  END LOOP;
END $$;

ROLLBACK;
\echo 'crm-next-nurture-writes contract passed'
