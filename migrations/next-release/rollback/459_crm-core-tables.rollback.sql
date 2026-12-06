-- Reverses 459: crm_deal_has_contact back to its 457 body (no deal_people), the helper functions, the two campaigns
-- columns and the ten tables dropped. Roll back 460 (and 461) first: deals.pipeline_id points at pipelines.
SET LOCAL lock_timeout = '10s';

-- crm_deal_has_contact as in 457.
CREATE OR REPLACE FUNCTION public.crm_deal_has_contact(p_deal_id UUID, p_contact_id UUID)
RETURNS BOOLEAN
LANGUAGE sql
STABLE
SECURITY DEFINER
SET search_path = public, pg_temp
AS $$
  SELECT EXISTS (
    SELECT 1 FROM public.deals d
    WHERE d.id = p_deal_id
      AND (d.primary_contact_id = p_contact_id OR d.stage_contact_id = p_contact_id)
  )
  OR EXISTS (
    SELECT 1 FROM public.deal_activities a
    WHERE a.deal_id = p_deal_id
      AND a.contact_id = p_contact_id
      AND a.activity_type IN ('email_out', 'linkedin_out', 'note', 'call_connected', 'linkedin_connected', 'task_completed')
  )
  OR EXISTS (
    SELECT 1 FROM public.tasks t
    WHERE t.deal_id = p_deal_id
      AND t.contact_id = p_contact_id
  );
$$;

REVOKE ALL ON FUNCTION public.crm_deal_has_contact(UUID, UUID) FROM PUBLIC, anon, authenticated;
GRANT EXECUTE ON FUNCTION public.crm_deal_has_contact(UUID, UUID) TO service_role;

DROP FUNCTION IF EXISTS public.crm_pipeline_stage_for_meaning(UUID, TEXT);
DROP FUNCTION IF EXISTS public.ensure_crm_default_pipeline(TEXT);
DROP FUNCTION IF EXISTS public.crm_meaning_probability(TEXT);
DROP FUNCTION IF EXISTS public.crm_meaning_stage(TEXT);
DROP FUNCTION IF EXISTS public.crm_stage_meaning(TEXT);

ALTER TABLE public.campaigns
  DROP COLUMN IF EXISTS deal_offer_id,
  DROP COLUMN IF EXISTS deal_pipeline_id;

DROP TABLE IF EXISTS public.deal_label_links;
DROP TABLE IF EXISTS public.deal_labels;
DROP TABLE IF EXISTS public.deal_people;
DROP TABLE IF EXISTS public.deal_lines;
DROP TABLE IF EXISTS public.pipeline_materials;
DROP TABLE IF EXISTS public.pipeline_offers;
DROP TABLE IF EXISTS public.pipeline_stages;
DROP TABLE IF EXISTS public.pipelines;
DROP TABLE IF EXISTS public.offer_files;
DROP TABLE IF EXISTS public.offers;
