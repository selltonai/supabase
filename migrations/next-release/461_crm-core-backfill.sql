-- ============================================================
-- Migration: 461_crm-core-backfill
-- Date:      2026-12-01
-- Purpose:   CRM build DB-5 (PLAN_SELLTON_CRM_CORE_2026_11_30 4.1 backfill; A to Z plan 9.6; contract 5.6).
--              1. Table crm_backfill_progress: one row per workspace and step, so a run can stop and resume.
--              2. crm_backfill_core(org, batch): the workspace's default pipeline "Sales"; every deal into it with
--                 its pipeline stage (an open deal: the stage of its meaning; a closed deal: the stage it was closed
--                 from, read from its last stage_change, else Lead); source_kind from today's columns (contract
--                 2.5); a deal_people row for each deal's main and stage person. In batches; resumable; a second run
--                 changes nothing. deals.stage, updated_at and every other column stay as they were.
--              3. crm_backfill_core_all(batch): every workspace not yet done, one after the other.
--              4. prepare_crm_deal_update (349) keeps updated_at when the transaction set
--                 app.crm_keep_updated_at = 'on' (only the backfill sets it), so the backfill is invisible to readers
--                 that sort by updated_at.
--              5. The migration runs crm_backfill_core_all() once, then makes deals.pipeline_id and source_kind NOT
--                 NULL when no deal is left without them (460's trigger fills both on every new deal).
-- Projects:  selltonai-database/supabase (owner). No caller outside the migration.
-- Contract:  Data: fills new columns of 460 and new deal_people rows of 459 only. Counts of deals before and after are
--            equal (checked in the migration: it fails if they differ). prepare_crm_deal_update keeps its trigger
--            and behaviour unless the backfill's switch is on.
--            Production: stage has 155 deals; a large workspace count runs crm_backfill_core_all in the release
--            runbook before this file (it is resumable), so the migration's own call finds nothing left.
-- Depends:   349, 459, 460.
-- Rollback:  rollback/461_crm-core-backfill.rollback.sql
-- ============================================================

SET LOCAL lock_timeout = '10s';

CREATE TABLE IF NOT EXISTS public.crm_backfill_progress (
  organization_id TEXT NOT NULL REFERENCES public.organization(id) ON DELETE CASCADE,
  step TEXT NOT NULL,
  started_at TIMESTAMPTZ NOT NULL DEFAULT NOW(),
  done_at TIMESTAMPTZ,
  counts JSONB NOT NULL DEFAULT '{}'::JSONB,
  PRIMARY KEY (organization_id, step)
);
ALTER TABLE public.crm_backfill_progress ENABLE ROW LEVEL SECURITY;
REVOKE ALL ON TABLE public.crm_backfill_progress FROM anon, authenticated;
GRANT ALL ON TABLE public.crm_backfill_progress TO service_role;

-- 349's body plus the backfill's switch (marked "461").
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

  -- 461: the core backfill does not move updated_at.
  IF COALESCE(current_setting('app.crm_keep_updated_at', TRUE), '') = 'on' AND NEW.stage IS NOT DISTINCT FROM OLD.stage THEN
    NEW.updated_at := OLD.updated_at;
  ELSE
    NEW.updated_at := NOW();
  END IF;
  RETURN NEW;
END;
$$;

CREATE OR REPLACE FUNCTION public.crm_backfill_core(p_organization_id TEXT, p_batch INTEGER DEFAULT 1000)
RETURNS JSONB
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = public, pg_temp
AS $$
DECLARE
  v_step CONSTANT TEXT := 'core_v1';
  v_pipeline_id UUID;
  v_before BIGINT;
  v_after BIGINT;
  v_updated BIGINT := 0;
  v_rows BIGINT;
  v_people BIGINT := 0;
  v_batch INTEGER := LEAST(GREATEST(COALESCE(p_batch, 1000), 1), 10000);
  v_counts JSONB;
BEGIN
  IF p_organization_id IS NULL OR NOT EXISTS (SELECT 1 FROM public.organization o WHERE o.id = p_organization_id) THEN
    RAISE EXCEPTION 'No such workspace' USING ERRCODE = 'P0002';
  END IF;

  IF EXISTS (
    SELECT 1 FROM public.crm_backfill_progress p
    WHERE p.organization_id = p_organization_id AND p.step = v_step AND p.done_at IS NOT NULL
  ) AND NOT EXISTS (
    SELECT 1 FROM public.deals d
    WHERE d.organization_id = p_organization_id AND (d.pipeline_id IS NULL OR d.source_kind IS NULL)
  ) THEN
    RETURN (SELECT p.counts || JSONB_BUILD_OBJECT('already_done', TRUE)
            FROM public.crm_backfill_progress p
            WHERE p.organization_id = p_organization_id AND p.step = v_step);
  END IF;

  INSERT INTO public.crm_backfill_progress (organization_id, step)
  VALUES (p_organization_id, v_step)
  ON CONFLICT (organization_id, step) DO UPDATE SET started_at = NOW(), done_at = NULL;

  SELECT COUNT(*) INTO v_before FROM public.deals d WHERE d.organization_id = p_organization_id;

  v_pipeline_id := public.ensure_crm_default_pipeline(p_organization_id);

  PERFORM set_config('app.crm_keep_updated_at', 'on', TRUE);
  PERFORM set_config('app.crm_actor', 'system', TRUE);
  PERFORM set_config('app.crm_actor_user_id', '', TRUE);
  PERFORM set_config('app.crm_contact_id', '', TRUE);

  LOOP
    WITH batch AS (
      SELECT d.id
      FROM public.deals d
      WHERE d.organization_id = p_organization_id
        AND (d.pipeline_id IS NULL OR d.source_kind IS NULL)
      ORDER BY d.id
      LIMIT v_batch
      FOR UPDATE
    )
    UPDATE public.deals d
    SET pipeline_id = COALESCE(d.pipeline_id, v_pipeline_id),
        source_kind = COALESCE(
          d.source_kind,
          CASE WHEN d.creation_source = 'manual' THEN 'manual' ELSE 'play' END
        ),
        pipeline_stage_id = CASE
          WHEN d.pipeline_stage_id IS NOT NULL THEN d.pipeline_stage_id
          WHEN d.stage IN ('WON', 'LOST') THEN public.crm_pipeline_stage_for_meaning(
            COALESCE(d.pipeline_id, v_pipeline_id),
            COALESCE(
              public.crm_stage_meaning((
                SELECT a.metadata->>'from'
                FROM public.deal_activities a
                WHERE a.deal_id = d.id
                  AND a.activity_type = 'stage_change'
                  AND a.metadata->>'to' = d.stage
                ORDER BY a.created_at DESC, a.id DESC
                LIMIT 1
              )),
              'lead'
            )
          )
          -- An open deal: 460's trigger picks the stage of its meaning.
          ELSE NULL
        END
    FROM batch
    WHERE d.id = batch.id;

    GET DIAGNOSTICS v_rows = ROW_COUNT;
    v_updated := v_updated + v_rows;
    EXIT WHEN v_rows < v_batch;
  END LOOP;

  INSERT INTO public.deal_people (deal_id, organization_id, contact_id, role, added_by)
  SELECT DISTINCT d.id, d.organization_id, person.contact_id, 'other', 'system'
  FROM public.deals d
  CROSS JOIN LATERAL (VALUES (d.primary_contact_id), (d.stage_contact_id)) AS person(contact_id)
  JOIN public.contacts c ON c.id = person.contact_id AND c.organization_id = d.organization_id
  WHERE d.organization_id = p_organization_id
    AND person.contact_id IS NOT NULL
  ON CONFLICT (deal_id, contact_id) DO NOTHING;
  GET DIAGNOSTICS v_people = ROW_COUNT;

  PERFORM set_config('app.crm_keep_updated_at', '', TRUE);

  SELECT COUNT(*) INTO v_after FROM public.deals d WHERE d.organization_id = p_organization_id;
  IF v_after <> v_before THEN
    RAISE EXCEPTION 'Backfill changed the deal count of % from % to %', p_organization_id, v_before, v_after;
  END IF;

  v_counts := JSONB_BUILD_OBJECT(
    'deals', v_after,
    'deals_updated', v_updated,
    'deal_people_added', v_people,
    'default_pipeline_id', v_pipeline_id
  );

  UPDATE public.crm_backfill_progress
  SET done_at = NOW(), counts = v_counts
  WHERE organization_id = p_organization_id AND step = v_step;

  RETURN v_counts;
END;
$$;

COMMENT ON FUNCTION public.crm_backfill_core(TEXT, INTEGER) IS
  '461 (CRM DB-5): one workspace''s deals into its default pipeline with their stage, source_kind and deal_people. Resumable, batched; a second run changes nothing.';

CREATE OR REPLACE FUNCTION public.crm_backfill_core_all(p_batch INTEGER DEFAULT 1000)
RETURNS JSONB
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = public, pg_temp
AS $$
DECLARE
  v_org RECORD;
  v_done INTEGER := 0;
  v_deals BIGINT := 0;
  v_result JSONB;
BEGIN
  FOR v_org IN
    SELECT o.id
    FROM public.organization o
    WHERE EXISTS (
      SELECT 1 FROM public.deals d
      WHERE d.organization_id = o.id AND (d.pipeline_id IS NULL OR d.source_kind IS NULL)
    )
       OR EXISTS (
      SELECT 1 FROM public.deals d
      WHERE d.organization_id = o.id
        AND NOT EXISTS (SELECT 1 FROM public.crm_backfill_progress p WHERE p.organization_id = o.id AND p.step = 'core_v1' AND p.done_at IS NOT NULL)
    )
    ORDER BY o.id
  LOOP
    v_result := public.crm_backfill_core(v_org.id, p_batch);
    v_done := v_done + 1;
    v_deals := v_deals + COALESCE((v_result->>'deals_updated')::BIGINT, 0);
  END LOOP;

  RETURN JSONB_BUILD_OBJECT('workspaces', v_done, 'deals_updated', v_deals);
END;
$$;

COMMENT ON FUNCTION public.crm_backfill_core_all(INTEGER) IS
  '461 (CRM DB-5): crm_backfill_core for every workspace that has deals and is not done.';

REVOKE ALL ON FUNCTION public.prepare_crm_deal_update() FROM PUBLIC, anon, authenticated;
REVOKE ALL ON FUNCTION public.crm_backfill_core(TEXT, INTEGER) FROM PUBLIC, anon, authenticated;
REVOKE ALL ON FUNCTION public.crm_backfill_core_all(INTEGER) FROM PUBLIC, anon, authenticated;
GRANT EXECUTE ON FUNCTION public.crm_backfill_core(TEXT, INTEGER) TO service_role;
GRANT EXECUTE ON FUNCTION public.crm_backfill_core_all(INTEGER) TO service_role;

-- Run it once, then require both columns.
DO $$
DECLARE
  v_total_before BIGINT;
  v_total_after BIGINT;
  v_result JSONB;
BEGIN
  SELECT COUNT(*) INTO v_total_before FROM public.deals;
  v_result := public.crm_backfill_core_all(1000);
  SELECT COUNT(*) INTO v_total_after FROM public.deals;
  IF v_total_after <> v_total_before THEN
    RAISE EXCEPTION '461: deal count changed from % to %', v_total_before, v_total_after;
  END IF;
  RAISE NOTICE '461 backfill: % (deals %)', v_result, v_total_after;

  IF NOT EXISTS (SELECT 1 FROM public.deals WHERE pipeline_id IS NULL OR source_kind IS NULL) THEN
    ALTER TABLE public.deals ALTER COLUMN pipeline_id SET NOT NULL;
    ALTER TABLE public.deals ALTER COLUMN source_kind SET NOT NULL;
  ELSE
    RAISE NOTICE '461: deals without a pipeline remain; pipeline_id and source_kind stay nullable';
  END IF;
END $$;
