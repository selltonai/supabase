-- Reverses 461: prepare_crm_deal_update back to its 349 body, the two backfill functions and the progress table
-- dropped, and deals.pipeline_id and source_kind nullable again. The values the backfill wrote stay until 460's
-- rollback drops the columns; the deal_people rows it added stay until 459's rollback drops the table.
SET LOCAL lock_timeout = '10s';

ALTER TABLE public.deals ALTER COLUMN pipeline_id DROP NOT NULL;
ALTER TABLE public.deals ALTER COLUMN source_kind DROP NOT NULL;

DROP FUNCTION IF EXISTS public.crm_backfill_core_all(INTEGER);
DROP FUNCTION IF EXISTS public.crm_backfill_core(TEXT, INTEGER);
DROP TABLE IF EXISTS public.crm_backfill_progress;

-- prepare_crm_deal_update as in release_1.3.0/349_crm-deals-foundation.sql.
CREATE OR REPLACE FUNCTION public.prepare_crm_deal_update()
RETURNS TRIGGER
LANGUAGE plpgsql
SET search_path = public, pg_temp
AS $$
BEGIN
  IF NEW.stage IS DISTINCT FROM OLD.stage THEN
    NEW.stage_updated_at := NOW();

    IF NEW.stage IN ('WON', 'LOST') THEN
      NEW.closed_at := NOW();
    ELSE
      NEW.closed_at := NULL;
    END IF;
  END IF;

  NEW.updated_at := NOW();
  RETURN NEW;
END;
$$;
