-- Reverses 463: deal_hold_companies goes back to its 452 form (three arguments, seven columns, no pipeline), and
-- crm_company_open_deal_owners is dropped. Modal (M-4, M-5) and the app (W-3) must stop passing p_pipeline_id and
-- reading the new columns first.
SET LOCAL lock_timeout = '10s';

DROP FUNCTION IF EXISTS public.crm_company_open_deal_owners(TEXT, UUID[]);
DROP FUNCTION IF EXISTS public.deal_hold_companies(TEXT, UUID[], TIMESTAMPTZ, UUID);

-- deal_hold_companies as in next-release/452_deal-hold-and-aged-close.sql.
CREATE OR REPLACE FUNCTION public.deal_hold_companies(
  p_organization_id text,
  p_company_ids uuid[] DEFAULT NULL,
  p_now timestamptz DEFAULT now()
)
RETURNS TABLE (
  company_id uuid,
  deal_id uuid,
  deal_name text,
  stage text,
  closed_at timestamptz,
  free_on timestamptz,
  primary_contact_id uuid
)
LANGUAGE sql
STABLE
SECURITY DEFINER
SET search_path = public
AS $$
  SELECT d.company_id,
         d.id,
         d.name,
         d.stage,
         d.closed_at,
         CASE WHEN d.closed_at IS NULL THEN NULL ELSE d.closed_at + interval '365 days' END,
         d.primary_contact_id
  FROM public.deals d
  WHERE d.organization_id = p_organization_id
    AND (p_company_ids IS NULL OR d.company_id = ANY (p_company_ids))
    AND (
      d.closed_at IS NULL
      OR (
        d.closed_at > p_now - interval '365 days'
        AND NOT EXISTS (
          SELECT 1
          FROM public.deal_activities a
          WHERE a.deal_id = d.id
            AND a.activity_type = 'aged_close'
            AND a.created_at >= d.closed_at - interval '1 minute'
        )
      )
    )
  ORDER BY d.company_id, d.closed_at NULLS FIRST, d.updated_at DESC;
$$;

COMMENT ON FUNCTION public.deal_hold_companies(text, uuid[], timestamptz) IS
  '452: companies held from new plays by a deal: open, or closed within 365 days (a deal closed by age frees at once). Open deals first per company.';

REVOKE ALL ON FUNCTION public.deal_hold_companies(text, uuid[], timestamptz) FROM PUBLIC;
GRANT EXECUTE ON FUNCTION public.deal_hold_companies(text, uuid[], timestamptz) TO service_role;
