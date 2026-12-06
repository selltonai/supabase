-- Rollback of 512_crm-move-deal-pipeline. Deals moved keep their new pipeline; marked drafts keep their mark.
SET LOCAL lock_timeout = '10s';

DROP FUNCTION IF EXISTS public.move_crm_deal_to_pipeline(TEXT, UUID, TEXT, UUID, UUID, UUID, BOOLEAN, TIMESTAMPTZ);
DROP FUNCTION IF EXISTS public.crm_linked_to_connection(TEXT, UUID, TEXT, UUID);
DROP FUNCTION IF EXISTS public.crm_open_deal_links(TEXT, UUID);
