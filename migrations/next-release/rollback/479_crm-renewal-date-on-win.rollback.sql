-- Reverses 479: 465's body of crm_mark_customer_from_won_deal. Renewal dates moved since 479 stay moved.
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
END;
$$;

COMMENT ON FUNCTION public.crm_mark_customer_from_won_deal(UUID) IS
  '465 (C14): a Won deal marks its company a customer (since the close date; source won_deal, import or crm_sync by the deal''s source_kind; an existing customer keeps since and source) and adds an owned offer per offer on its lines (a recurring offer gets its renewal date). Idempotent.';

REVOKE ALL ON FUNCTION public.crm_mark_customer_from_won_deal(UUID) FROM PUBLIC, anon, authenticated;
GRANT EXECUTE ON FUNCTION public.crm_mark_customer_from_won_deal(UUID) TO service_role;
