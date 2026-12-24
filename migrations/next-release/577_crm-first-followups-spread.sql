-- ============================================================
-- Migration: 577_crm-first-followups-spread
-- Date:      2026-12-24
-- Purpose:   The pipelines that follow-ups were on for when 513 ran start spread out too (reads/REVIEW_CRM_FOR_PRODUCTION_
--            FABLE_2026_12_24.md, M1). 513 spreads a pipeline's first follow-ups only from its trigger on a later change of
--            the switch. A pipeline that 461 made from old deals (every workspace's "Sales") has follow-ups on from its first
--            moment, so it never got a row in crm_followup_starts, and the daily cron (seed_crm_next_nurture, 475) would make
--            every open deal due at once. This file gives such a pipeline its row; 513's own crm_run_followup_starts does the
--            rest: nothing before the pipeline's early days (14 by default), the quietest deal first, at most 20 a day (more
--            only when that would take over 60 days).
--            Only a pipeline with follow-ups on, at least one open deal with its own switch on, no row yet, and no deal that
--            ever had a time. A pipeline whose follow-ups already run (stage) has a deal with a time and stays as it is.
-- Projects:  selltonai-database/supabase (owner). selltonai-modal reads the times as today; no app change.
-- Contract:  Data only: rows in crm_followup_starts. No table, column, function, trigger or grant changes.
-- Order:     In the same run as 461 and 513, before the first daily cron on the new backend. Once the cron has given the
--            deals a time this file finds nothing to do.
-- Depends:   460 (deals.pipeline_id, next_nurture_at), 461, 475, 513.
-- Rollback:  rollback/577_crm-first-followups-spread.rollback.sql
-- ============================================================
SET LOCAL lock_timeout = '10s';

INSERT INTO public.crm_followup_starts (pipeline_id, organization_id, started_at)
SELECT p.id, p.organization_id, NOW()
FROM public.pipelines p
WHERE p.followups_enabled
  AND EXISTS (
    SELECT 1 FROM public.deals d
    WHERE d.organization_id = p.organization_id AND d.pipeline_id = p.id AND d.closed_at IS NULL AND d.nurture_enabled)
  AND NOT EXISTS (
    SELECT 1 FROM public.deals d
    WHERE d.organization_id = p.organization_id AND d.pipeline_id = p.id AND d.next_nurture_at IS NOT NULL)
ON CONFLICT (pipeline_id) DO NOTHING;
