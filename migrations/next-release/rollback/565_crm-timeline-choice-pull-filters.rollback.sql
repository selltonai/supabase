-- Reverses 565: crm_timeline_choice and the two triggers go back to their 511 bodies (copied as they are), so a change of
-- `pull_filters` stamps nothing again. Modal needs no change either way (it reads the stamp). Nothing stored changes.
SET LOCAL lock_timeout = '10s';

CREATE OR REPLACE FUNCTION public.crm_timeline_choice(p_settings jsonb)
RETURNS jsonb
LANGUAGE sql
IMMUTABLE
SET search_path = public, pg_temp
AS $$
  SELECT jsonb_build_object('pull_pipeline_remote_ids', p_settings->'pull_pipeline_remote_ids',
                            'pull_filter_remote_id', p_settings->'pull_filter_remote_id',
                            'pull_private_records', p_settings->'pull_private_records')
$$;

DROP TRIGGER IF EXISTS trg_crm_timeline_stamp_choice ON public.crm_connections;
CREATE TRIGGER trg_crm_timeline_stamp_choice
  BEFORE UPDATE OF settings, status ON public.crm_connections
  FOR EACH ROW
  WHEN ((NEW.settings->'pull_pipeline_remote_ids') IS DISTINCT FROM (OLD.settings->'pull_pipeline_remote_ids')
        OR (NEW.settings->'pull_filter_remote_id') IS DISTINCT FROM (OLD.settings->'pull_filter_remote_id')
        OR (NEW.settings->'pull_private_records') IS DISTINCT FROM (OLD.settings->'pull_private_records')
        OR (NEW.status = 'disconnected') <> (OLD.status = 'disconnected'))
  EXECUTE FUNCTION public.crm_timeline_stamp_choice();

DROP TRIGGER IF EXISTS trg_crm_timeline_follow_connection ON public.crm_connections;
CREATE CONSTRAINT TRIGGER trg_crm_timeline_follow_connection
  AFTER UPDATE OF settings, status ON public.crm_connections
  DEFERRABLE INITIALLY DEFERRED
  FOR EACH ROW
  WHEN ((NEW.settings->'pull_pipeline_remote_ids') IS DISTINCT FROM (OLD.settings->'pull_pipeline_remote_ids')
        OR (NEW.settings->'pull_filter_remote_id') IS DISTINCT FROM (OLD.settings->'pull_filter_remote_id')
        OR (NEW.settings->'pull_private_records') IS DISTINCT FROM (OLD.settings->'pull_private_records')
        OR (NEW.status = 'disconnected') <> (OLD.status = 'disconnected'))
  EXECUTE FUNCTION public.crm_timeline_follow_connection();
