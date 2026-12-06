-- ============================================================
-- Migration: 517_crm-imported-companies-back
-- Date:      2026-12-03
-- Purpose:   The scheduled-company cron marked every company of an import or a connection that is in no play 'failed',
--            failure_reason 'orphaned_no_campaign_link' (found on stage 2026-12-03). The cron leaves them alone since the Modal
--            change of the same day; this sets the marked ones back to 'imported'.
--            crm_restore_imported_companies(p_after, p_limit): one batch over the company links, in the order of their id.
--            Only a company a run created (crm_external_ids.created_run_id), in no play, and with nothing but that mark: no
--            error text, attempt, research, processing log, people search or block, its score still the import's own.
--            A row another writer holds is left for a later call. Runs twice = changes nothing the second time.
--            This file runs batches of 5,000 until the end or 100,000 companies are set back (one transaction); a database with
--            more calls the function again, batch by batch:
--            SELECT * FROM crm_restore_imported_companies(0, 5000), then again with next_after until it is NULL.
--            Not undone: the mark raised companies.updated_at (as this does), so crm_undo_import keeps these companies.
-- Projects:  selltonai-database/supabase (owner). No caller in selltonai or selltonai-modal.
-- Contract:  Additive: one function, service role only. docs/CONTRACT_CRM.md 9.15.
-- Depends:   482. Apply AFTER the Modal change is deployed: the old cron marks the companies again.
-- Rollback:  rollback/517_crm-imported-companies-back.rollback.sql
-- ============================================================

SET LOCAL lock_timeout = '10s';

CREATE OR REPLACE FUNCTION public.crm_restore_imported_companies(
  p_after bigint DEFAULT 0,
  p_limit integer DEFAULT 5000
) RETURNS TABLE (next_after bigint, restored integer)
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = public, pg_temp
SET plan_cache_mode = force_custom_plan
AS $$
DECLARE
  v_limit integer := LEAST(GREATEST(COALESCE(p_limit, 5000), 1), 10000);
  v_seen  integer;
BEGIN
  WITH page AS MATERIALIZED (
    SELECT x.id, x.organization_id, x.sellton_id
      FROM public.crm_external_ids x
     WHERE x.object = 'company' AND x.created_run_id IS NOT NULL AND x.id > COALESCE(p_after, 0)
     ORDER BY x.id
     LIMIT v_limit
  ), marked AS MATERIALIZED (
    SELECT c.id
      FROM (SELECT DISTINCT p.sellton_id, p.organization_id FROM page p) l
      JOIN public.companies c ON c.id = l.sellton_id AND c.organization_id = l.organization_id
     WHERE c.processing_status = 'failed'
       AND c.failure_reason = 'orphaned_no_campaign_link'
       AND c.icp_score ->> 'source' = 'crm_import'
       AND c.blocked_by_icp IS NOT TRUE
       AND c.processing_error IS NULL
       AND c.retry_attempts = 0
       AND c.next_retry_at IS NULL
       AND c.deep_research IS NULL
       AND c.processing_log IS NULL
       AND COALESCE(c.contact_extraction_status, 'extraction_not_started') = 'extraction_not_started'
       AND NOT EXISTS (SELECT 1 FROM public.campaign_companies cc WHERE cc.company_id = c.id)
       FOR UPDATE OF c SKIP LOCKED
  ), back AS (
    UPDATE public.companies c
       SET processing_status = 'imported', failure_reason = NULL
      FROM marked m
     WHERE c.id = m.id
    RETURNING 1
  )
  SELECT (SELECT max(p.id) FROM page p), (SELECT count(*) FROM page p)::integer, (SELECT count(*) FROM back)::integer
    INTO next_after, v_seen, restored;

  IF v_seen < v_limit THEN
    next_after := NULL;
  END IF;
  RETURN NEXT;
END;
$$;

REVOKE ALL ON FUNCTION public.crm_restore_imported_companies(bigint, integer) FROM PUBLIC, anon, authenticated;
GRANT EXECUTE ON FUNCTION public.crm_restore_imported_companies(bigint, integer) TO service_role;

COMMENT ON FUNCTION public.crm_restore_imported_companies(bigint, integer) IS
  '517: one batch: companies an import or a connection created, in no play, that the cron marked failed (orphaned_no_campaign_link) and nothing else touched, back to imported. next_after NULL = the end.';

DO $$
DECLARE
  v_after bigint := 0;
  v_next  bigint;
  v_n     integer;
  v_total integer := 0;
BEGIN
  LOOP
    SELECT r.next_after, r.restored INTO v_next, v_n FROM public.crm_restore_imported_companies(v_after, 5000) r;
    v_total := v_total + v_n;
    EXIT WHEN v_next IS NULL OR v_total >= 100000;
    v_after := v_next;
  END LOOP;
  RAISE NOTICE '517: % companies set back to imported, next batch after %', v_total, v_next;
END;
$$;
