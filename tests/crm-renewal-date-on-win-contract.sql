\set ON_ERROR_STOP on

-- 479: a won renewal deal (decision row account_care_renewal:<company_offer id>:<renewal date>, M-12) moves that
-- owned offer's renewal_date one term on, once per term. Run with tests/run-crm-renewal-date-contract.sh.
-- Everything rolls back.
BEGIN;

-- The core fixture lacks 352's source_event_key (as the 474 suite adds it in its own transaction).
ALTER TABLE public.deal_activities ADD COLUMN IF NOT EXISTS source_event_key TEXT;

CREATE FUNCTION pg_temp.eq(p_got ANYELEMENT, p_want ANYELEMENT, p_what TEXT) RETURNS VOID
LANGUAGE plpgsql AS $$
BEGIN
  IF p_got IS DISTINCT FROM p_want THEN
    RAISE EXCEPTION '%: got %, want %', p_what, p_got, p_want;
  END IF;
END;
$$;

CREATE FUNCTION pg_temp.renewal(p_id UUID) RETURNS DATE LANGUAGE sql AS $$
  SELECT renewal_date FROM public.company_offers WHERE id = p_id
$$;

INSERT INTO public.organization (id, name) VALUES ('org_crm_rn_a', 'Renewal A');
INSERT INTO public.companies (id, organization_id, name) VALUES
  ('c4790000-0000-4000-8000-000000000001', 'org_crm_rn_a', 'Customer one'),
  ('c4790000-0000-4000-8000-000000000002', 'org_crm_rn_a', 'Customer two');
INSERT INTO public.offers (id, organization_id, name, price, currency, billing, renewal_months) VALUES
  ('f4790000-0000-4000-8000-000000000001', 'org_crm_rn_a', 'Licence', 1000, 'EUR', 'recurring', 12),
  ('f4790000-0000-4000-8000-000000000002', 'org_crm_rn_a', 'Support', 200, 'EUR', 'recurring', 6),
  ('f4790000-0000-4000-8000-000000000003', 'org_crm_rn_a', 'Setup', 500, 'EUR', 'one_off', NULL);
-- Owned offers as account care finds them: renewal dates near.
INSERT INTO public.company_offers (id, organization_id, company_id, offer_id, since, renewal_date, source) VALUES
  ('e4790000-0000-4000-8000-000000000001', 'org_crm_rn_a', 'c4790000-0000-4000-8000-000000000001',
   'f4790000-0000-4000-8000-000000000001', '2026-01-15', '2027-01-15', 'manual'),
  ('e4790000-0000-4000-8000-000000000002', 'org_crm_rn_a', 'c4790000-0000-4000-8000-000000000001',
   'f4790000-0000-4000-8000-000000000002', '2026-07-01', '2027-01-01', 'manual'),
  ('e4790000-0000-4000-8000-000000000003', 'org_crm_rn_a', 'c4790000-0000-4000-8000-000000000001',
   'f4790000-0000-4000-8000-000000000003', '2026-01-15', '2027-01-15', 'manual'),
  ('e4790000-0000-4000-8000-000000000004', 'org_crm_rn_a', 'c4790000-0000-4000-8000-000000000002',
   'f4790000-0000-4000-8000-000000000001', '2026-02-01', '2027-02-01', 'manual');

-- A deal of the given company with an optional line and an optional decision key, then won (one open deal per
-- company and pipeline at a time, 462).
CREATE FUNCTION pg_temp.won_deal(p_n INTEGER, p_company UUID, p_key TEXT, p_line_offer UUID) RETURNS UUID
LANGUAGE plpgsql AS $$
DECLARE
  v UUID := ('d4790000-0000-4000-8000-0000000000' || LPAD(p_n::TEXT, 2, '0'))::UUID;
BEGIN
  INSERT INTO public.deals (id, organization_id, company_id, name, stage, source_kind)
  VALUES (v, 'org_crm_rn_a', p_company, 'Deal ' || p_n, 'LEAD', 'manual');
  IF p_line_offer IS NOT NULL THEN
    INSERT INTO public.deal_lines (organization_id, deal_id, offer_id, name, quantity, unit_price, position)
    VALUES ('org_crm_rn_a', v, p_line_offer, 'Line', 1, 100, 0);
  END IF;
  IF p_key IS NOT NULL THEN
    INSERT INTO public.deal_activities (deal_id, organization_id, activity_type, title, metadata, source_event_key)
    VALUES (v, 'org_crm_rn_a', 'decision', 'Renewal deal made', '{}', p_key);
  END IF;
  UPDATE public.deals SET stage = 'WON', close_reason_code = 'price' WHERE id = v;
  RETURN v;
END;
$$;

-- 1. The renewal deal of the licence won: its row moves one term (12 months); still one open row; others untouched.
DO $$
BEGIN
  PERFORM pg_temp.won_deal(1, 'c4790000-0000-4000-8000-000000000001',
                           'account_care_renewal:e4790000-0000-4000-8000-000000000001:2027-01-15',
                           'f4790000-0000-4000-8000-000000000001');
  PERFORM pg_temp.eq(pg_temp.renewal('e4790000-0000-4000-8000-000000000001'), DATE '2028-01-15', '1 moved one term');
  PERFORM pg_temp.eq((SELECT COUNT(*)::INTEGER FROM public.company_offers WHERE company_id = 'c4790000-0000-4000-8000-000000000001'
                        AND offer_id = 'f4790000-0000-4000-8000-000000000001' AND ended_at IS NULL), 1, '1 one open row');
  PERFORM pg_temp.eq(pg_temp.renewal('e4790000-0000-4000-8000-000000000002'), DATE '2027-01-01', '1 the support row untouched');
END $$;

-- 2. Once per term: a repeat call, and a reopen and second win, move nothing again.
DO $$
BEGIN
  PERFORM public.crm_mark_customer_from_won_deal('d4790000-0000-4000-8000-000000000001');
  PERFORM pg_temp.eq(pg_temp.renewal('e4790000-0000-4000-8000-000000000001'), DATE '2028-01-15', '2 repeat call');
  UPDATE public.deals SET stage = 'NEGOTIATION' WHERE id = 'd4790000-0000-4000-8000-000000000001';
  UPDATE public.deals SET stage = 'WON', close_reason_code = 'price' WHERE id = 'd4790000-0000-4000-8000-000000000001';
  PERFORM pg_temp.eq(pg_temp.renewal('e4790000-0000-4000-8000-000000000001'), DATE '2028-01-15', '2 reopen and win again');
END $$;

-- 3. No move: a stale key (its date is not the row's term), a plain win with another decision key, another
--    company's row, a one-off offer.
DO $$
BEGIN
  PERFORM pg_temp.won_deal(2, 'c4790000-0000-4000-8000-000000000001',
                           'account_care_renewal:e4790000-0000-4000-8000-000000000002:2026-07-01', NULL);
  PERFORM pg_temp.won_deal(3, 'c4790000-0000-4000-8000-000000000001', 'other:key', NULL);
  PERFORM pg_temp.won_deal(4, 'c4790000-0000-4000-8000-000000000001',
                           'account_care_renewal:e4790000-0000-4000-8000-000000000004:2027-02-01', NULL);
  PERFORM pg_temp.won_deal(5, 'c4790000-0000-4000-8000-000000000001',
                           'account_care_renewal:e4790000-0000-4000-8000-000000000003:2027-01-15', NULL);
  PERFORM pg_temp.eq(pg_temp.renewal('e4790000-0000-4000-8000-000000000002'), DATE '2027-01-01', '3 stale key');
  PERFORM pg_temp.eq(pg_temp.renewal('e4790000-0000-4000-8000-000000000004'), DATE '2027-02-01', '3 another company''s row');
  PERFORM pg_temp.eq(pg_temp.renewal('e4790000-0000-4000-8000-000000000003'), DATE '2027-01-15', '3 one-off offer');
  PERFORM pg_temp.eq(pg_temp.renewal('e4790000-0000-4000-8000-000000000001'), DATE '2028-01-15', '3 licence row as after 1');
END $$;

-- 4. A 6-month term moves by 6 months; an ended row is never moved.
DO $$
BEGIN
  PERFORM pg_temp.won_deal(6, 'c4790000-0000-4000-8000-000000000001',
                           'account_care_renewal:e4790000-0000-4000-8000-000000000002:2027-01-01', NULL);
  PERFORM pg_temp.eq(pg_temp.renewal('e4790000-0000-4000-8000-000000000002'), DATE '2027-07-01', '4 six months on');
  UPDATE public.company_offers SET ended_at = '2026-12-01' WHERE id = 'e4790000-0000-4000-8000-000000000004';
  PERFORM pg_temp.won_deal(7, 'c4790000-0000-4000-8000-000000000002',
                           'account_care_renewal:e4790000-0000-4000-8000-000000000004:2027-02-01', NULL);
  PERFORM pg_temp.eq(pg_temp.renewal('e4790000-0000-4000-8000-000000000004'), DATE '2027-02-01', '4 an ended row stays');
END $$;

ROLLBACK;
\echo 'crm-renewal-date-on-win-contract passed'
