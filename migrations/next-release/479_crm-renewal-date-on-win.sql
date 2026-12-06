-- ============================================================
-- Migration: 479_crm-renewal-date-on-win
-- Date:      2026-12-02
-- Purpose:   CRM build, a fix found by lane M in M-12 (selltonai-modal #711, account care, C22). When a renewal deal
--            was won, crm_mark_customer_from_won_deal (465) kept the open company_offers row as it was
--            (ON CONFLICT DO NOTHING), so its renewal_date never moved to the next term and the next year got no
--            renewal deal. Now a won renewal deal moves that row's renewal_date forward by the offer's renewal_months.
--              A renewal deal: its timeline has a decision row whose source_event_key is
--              account_care_renewal:<company_offer id>:<renewal date> (M-12, account_care.py; on the deal account care
--              made, or on the open deal of that pipeline it keyed instead).
--              Once per term: only a row whose renewal_date still equals the date in the key moves, so a reopen and
--              second win, or a repeat call, moves nothing again.
--              Only the company's own open row of that workspace; an offer without renewal_months is left as it is.
--            company_offers has no updated_at; no deals row is written (the deal's updated_at is as before).
-- Projects:  selltonai-database/supabase (owner); selltonai-modal M-12 reads renewal_date.
-- Contract:  Same signature and trigger (465's trg_crm_deal_won_customer); one more write on a won renewal deal.
-- Depends:   465 (the function, company_offers, offers.renewal_months), 352 (deal_activities.source_event_key).
-- Rollback:  rollback/479_crm-renewal-date-on-win.rollback.sql (465's body; moved dates stay).
-- ============================================================

SET LOCAL lock_timeout = '10s';

CREATE OR REPLACE FUNCTION public.crm_mark_customer_from_won_deal(p_deal_id UUID)
RETURNS VOID
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = public, pg_temp
AS $$
DECLARE
  v_deal public.deals;
  v_since DATE;
  v_source TEXT;
BEGIN
  SELECT * INTO v_deal FROM public.deals WHERE id = p_deal_id;
  IF NOT FOUND OR v_deal.stage <> 'WON' OR v_deal.company_id IS NULL THEN
    RETURN;
  END IF;

  v_since := COALESCE(v_deal.closed_at, NOW())::DATE;
  v_source := CASE v_deal.source_kind WHEN 'import' THEN 'import' WHEN 'crm_sync' THEN 'crm_sync' ELSE 'won_deal' END;

  -- A company already a customer keeps its since and source; one that ended is a customer again from this win.
  UPDATE public.companies c
  SET is_customer = TRUE,
      customer_since = CASE WHEN c.is_customer THEN COALESCE(c.customer_since, v_since) ELSE v_since END,
      customer_source = CASE WHEN c.is_customer THEN COALESCE(c.customer_source, v_source) ELSE v_source END,
      customer_ended_at = NULL
  WHERE c.id = v_deal.company_id
    AND c.organization_id = v_deal.organization_id
    AND (NOT c.is_customer OR c.customer_since IS NULL OR c.customer_source IS NULL OR c.customer_ended_at IS NOT NULL);

  INSERT INTO public.company_offers (organization_id, company_id, offer_id, deal_id, since, renewal_date, source)
  SELECT DISTINCT ON (l.offer_id)
         v_deal.organization_id,
         v_deal.company_id,
         l.offer_id,
         v_deal.id,
         v_since,
         CASE WHEN o.billing = 'recurring' AND o.renewal_months IS NOT NULL
              THEN (v_since + MAKE_INTERVAL(months => o.renewal_months))::DATE END,
         v_source
  FROM public.deal_lines l
  JOIN public.offers o ON o.id = l.offer_id AND o.organization_id = v_deal.organization_id
  WHERE l.deal_id = v_deal.id
    AND l.offer_id IS NOT NULL
  ORDER BY l.offer_id, l.position, l.id
  ON CONFLICT (company_id, offer_id) WHERE ended_at IS NULL DO NOTHING;

  -- 479: a won renewal deal moves its owned offer's renewal date one term on. The deal is a renewal deal when its
  -- timeline has the decision row of M-12's account care, keyed account_care_renewal:<company_offer id>:<renewal
  -- date>. The date in the key is the term the deal was made for, so the move happens once per term: a deal reopened
  -- and won again, or a second call, finds the date already moved and changes nothing.
  UPDATE public.company_offers co
  SET renewal_date = (co.renewal_date + MAKE_INTERVAL(months => o.renewal_months))::DATE
  FROM (
    SELECT DISTINCT SPLIT_PART(a.source_event_key, ':', 2)::UUID AS company_offer_id,
                    SPLIT_PART(a.source_event_key, ':', 3)::DATE AS term_date
    FROM public.deal_activities a
    WHERE a.deal_id = v_deal.id
      AND a.organization_id = v_deal.organization_id
      AND a.activity_type = 'decision'
      AND a.source_event_key ~ '^account_care_renewal:[0-9a-fA-F-]{36}:[0-9]{4}-[0-9]{2}-[0-9]{2}$'
  ) k,
  public.offers o
  WHERE co.id = k.company_offer_id
    AND co.organization_id = v_deal.organization_id
    AND co.company_id = v_deal.company_id
    AND co.ended_at IS NULL
    AND co.renewal_date = k.term_date
    AND o.id = co.offer_id
    AND o.renewal_months IS NOT NULL
    AND o.renewal_months > 0;
END;
$$;

COMMENT ON FUNCTION public.crm_mark_customer_from_won_deal(UUID) IS
  '465 (C14): a Won deal marks its company a customer (since the close date; source won_deal, import or crm_sync by the deal''s source_kind; an existing customer keeps since and source) and adds an owned offer per offer on its lines (a recurring offer gets its renewal date). Idempotent. 479: a won renewal deal (decision row account_care_renewal:<company_offer id>:<date>) moves that offer''s renewal_date one term on, once per term.';

REVOKE ALL ON FUNCTION public.crm_mark_customer_from_won_deal(UUID) FROM PUBLIC, anon, authenticated;
GRANT EXECUTE ON FUNCTION public.crm_mark_customer_from_won_deal(UUID) TO service_role;
