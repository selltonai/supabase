-- ============================================================
-- Migration: 565_crm-timeline-choice-pull-filters
-- Date:      2026-12-17
-- Purpose:   Stage QA of lanes B and E (reads/CRM2_LANES_B_E_ON_STAGE_2026_12_17.md): a change of the filters per kind
--            (settings `pull_filters`, 557, plan D73 and D75) did not stamp crm_connections.timeline_choice_at, because
--            511 watches only the old single key `pull_filter_remote_id`. So the lists of deals, notes and activities were
--            not read in full again under the new filters, and what the new filters leave out stayed shown.
--            Now `pull_filters` counts exactly as the old key does, in three places of 511, each replaced as it is with the
--            one key added:
--            1. crm_timeline_choice(jsonb): the choice a page was read under (crm_sync_timeline compares it).
--            2. trg_crm_timeline_stamp_choice: the stamp.
--            3. trg_crm_timeline_follow_connection: what may be seen is taken off at the commit, as for the old key.
--            One layer: no vendor name in this file. Nothing else changes.
-- Rollback:  rollback/565_crm-timeline-choice-pull-filters.rollback.sql (the 511 bodies).
-- ============================================================
SET LOCAL lock_timeout = '10s';

-- 1. The choice -------------------------------------------------------------------------------------------------------------
CREATE OR REPLACE FUNCTION public.crm_timeline_choice(p_settings jsonb)
RETURNS jsonb
LANGUAGE sql
IMMUTABLE
SET search_path = public, pg_temp
AS $$
  SELECT jsonb_build_object('pull_pipeline_remote_ids', p_settings->'pull_pipeline_remote_ids',
                            'pull_filter_remote_id', p_settings->'pull_filter_remote_id',
                            'pull_filters', p_settings->'pull_filters',
                            'pull_private_records', p_settings->'pull_private_records')
$$;

-- 2. The stamp ---------------------------------------------------------------------------------------------------------------
DROP TRIGGER IF EXISTS trg_crm_timeline_stamp_choice ON public.crm_connections;
CREATE TRIGGER trg_crm_timeline_stamp_choice
  BEFORE UPDATE OF settings, status ON public.crm_connections
  FOR EACH ROW
  WHEN ((NEW.settings->'pull_pipeline_remote_ids') IS DISTINCT FROM (OLD.settings->'pull_pipeline_remote_ids')
        OR (NEW.settings->'pull_filter_remote_id') IS DISTINCT FROM (OLD.settings->'pull_filter_remote_id')
        OR (NEW.settings->'pull_filters') IS DISTINCT FROM (OLD.settings->'pull_filters')
        OR (NEW.settings->'pull_private_records') IS DISTINCT FROM (OLD.settings->'pull_private_records')
        OR (NEW.status = 'disconnected') <> (OLD.status = 'disconnected'))
  EXECUTE FUNCTION public.crm_timeline_stamp_choice();

-- 3. What may be seen, taken off at the commit ------------------------------------------------------------------------------
DROP TRIGGER IF EXISTS trg_crm_timeline_follow_connection ON public.crm_connections;
CREATE CONSTRAINT TRIGGER trg_crm_timeline_follow_connection
  AFTER UPDATE OF settings, status ON public.crm_connections
  DEFERRABLE INITIALLY DEFERRED
  FOR EACH ROW
  WHEN ((NEW.settings->'pull_pipeline_remote_ids') IS DISTINCT FROM (OLD.settings->'pull_pipeline_remote_ids')
        OR (NEW.settings->'pull_filter_remote_id') IS DISTINCT FROM (OLD.settings->'pull_filter_remote_id')
        OR (NEW.settings->'pull_filters') IS DISTINCT FROM (OLD.settings->'pull_filters')
        OR (NEW.settings->'pull_private_records') IS DISTINCT FROM (OLD.settings->'pull_private_records')
        OR (NEW.status = 'disconnected') <> (OLD.status = 'disconnected'))
  EXECUTE FUNCTION public.crm_timeline_follow_connection();
