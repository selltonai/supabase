\set ON_ERROR_STOP on

-- 516 (CRM C1, review 4): crm_sync_deals never writes the old pipeline back over a move that waits to be sent. First in one
-- session, then a pull page beside a move in two (dblink), so the rows are committed: a disposable database only.
-- Run with tests/run-crm-sync-waiting-move-contract.sh.
CREATE EXTENSION IF NOT EXISTS dblink;
ALTER TABLE public.tasks ADD COLUMN IF NOT EXISTS body TEXT, ADD COLUMN IF NOT EXISTS pre_generated_copy TEXT;
ALTER TABLE public.campaigns ADD COLUMN IF NOT EXISTS status TEXT;
CREATE TABLE public.swm (k TEXT PRIMARY KEY, id UUID);
CREATE FUNCTION public.swm_id(p TEXT) RETURNS UUID LANGUAGE sql AS $$ SELECT id FROM public.swm WHERE k = p $$;
INSERT INTO public.organization (id, name) VALUES ('org_swm', 'Waiting moves');
INSERT INTO public."user" (id, email) VALUES ('u_swm', 'swm@example.com');
INSERT INTO public.user_organizations (user_id, organization_id) VALUES ('u_swm', 'org_swm');
INSERT INTO public.swm VALUES ('def', public.ensure_crm_default_pipeline('org_swm'));
INSERT INTO public.swm SELECT 'new', (public.create_crm_pipeline('org_swm', 'u_swm', 'New', 'new_business', '[{"name":"A","meaning":"lead"}]')).id;
INSERT INTO public.swm SELECT 'def_lead', id FROM public.pipeline_stages WHERE pipeline_id = public.swm_id('def') AND meaning = 'lead';
INSERT INTO public.swm SELECT 'new_lead', id FROM public.pipeline_stages WHERE pipeline_id = public.swm_id('new');
INSERT INTO public.companies (id, organization_id, name)
SELECT ('c5180000-0000-4000-8000-00000000000' || n)::UUID, 'org_swm', 'Company ' || n FROM GENERATE_SERIES(1, 3) n;
INSERT INTO public.deals (id, organization_id, company_id, name, stage, owner_user_id, currency, pipeline_id, source_kind)
SELECT ('d5180000-0000-4000-8000-00000000000' || n)::UUID, 'org_swm', ('c5180000-0000-4000-8000-00000000000' || n)::UUID, 'Deal ' || n,
       'LEAD', 'u_swm', 'EUR', public.swm_id('def'), 'manual' FROM GENERATE_SERIES(1, 3) n;
INSERT INTO public.crm_providers (provider, display_name, is_crm) VALUES ('madeup', 'Made Up', TRUE) ON CONFLICT DO NOTHING;
INSERT INTO public.crm_connections (organization_id, provider, status, auth_type, remote_account_id)
VALUES ('org_swm', 'madeup', 'active', 'api_token', 'swm');
INSERT INTO public.swm SELECT 'conn', id FROM public.crm_connections WHERE organization_id = 'org_swm';
INSERT INTO public.crm_external_ids (organization_id, connection_id, object, sellton_id, remote_id)
SELECT 'org_swm', public.swm_id('conn'), o, i, r FROM (VALUES
  ('deal', 'd5180000-0000-4000-8000-000000000001'::UUID, 'r1'), ('deal', 'd5180000-0000-4000-8000-000000000002'::UUID, 'r2'),
  ('deal', 'd5180000-0000-4000-8000-000000000003'::UUID, 'r3'),
  ('pipeline', public.swm_id('def'), 'p0'), ('pipeline', public.swm_id('new'), 'p1'),
  ('stage', public.swm_id('def_lead'), 's0'), ('stage', public.swm_id('new_lead'), 's1')) AS x(o, i, r);
CREATE FUNCTION public.swm_pull(p_key TEXT, p_pipeline TEXT, p_name TEXT) RETURNS TEXT LANGUAGE sql AS $$
  SELECT COALESCE(x.skip_reason, 'written') FROM public.crm_sync_deals('org_swm', public.swm_id('conn'), NULL,
    JSONB_BUILD_ARRAY(JSONB_BUILD_OBJECT('key', p_key, 'name', p_name)
      || CASE WHEN p_pipeline IS NULL THEN '{}'::JSONB ELSE JSONB_BUILD_OBJECT('pipeline_id', public.swm_id(p_pipeline), 'pipeline_stage_id', public.swm_id(p_pipeline || '_lead')) END)) x
$$;

DO $$
DECLARE
  d1 UUID := 'd5180000-0000-4000-8000-000000000001';
  v TEXT;
BEGIN
  PERFORM public.move_crm_deal_to_pipeline('org_swm', d1, 'u_swm', public.swm_id('def'), public.swm_id('new'));
  IF public.swm_pull('r1', 'def', 'Old page') <> 'not_stored' THEN RAISE EXCEPTION 'a waiting move'; END IF;
  UPDATE public.crm_sync_outbox SET attempts = 3, run_after = NOW() + INTERVAL '30 minutes' WHERE sellton_id = d1;
  IF public.swm_pull('r1', 'def', 'Old page') <> 'not_stored' THEN RAISE EXCEPTION 'a delayed retry'; END IF;
  UPDATE public.crm_sync_outbox SET status = 'in_flight', in_flight_until = NOW() + INTERVAL '5 minutes' WHERE sellton_id = d1;
  IF public.swm_pull('r1', 'def', 'Old page') <> 'not_stored' THEN RAISE EXCEPTION 'in flight'; END IF;
  IF (SELECT name FROM public.deals WHERE id = d1) <> 'Deal 1' OR (SELECT pipeline_id FROM public.deals WHERE id = d1) <> public.swm_id('new') THEN RAISE EXCEPTION 'something was written'; END IF;
  -- a page that agrees with the move, or names no pipeline, is written
  IF public.swm_pull('r1', 'new', 'Agrees') <> 'written' THEN RAISE EXCEPTION 'a page that agrees'; END IF;
  IF public.swm_pull('r1', NULL, 'No pipeline') <> 'written' THEN RAISE EXCEPTION 'a page without a pipeline'; END IF;
  -- sent or failed for good: the remote is followed again
  UPDATE public.crm_sync_outbox SET status = 'failed', finished_at = NOW() WHERE sellton_id = d1;
  v := public.swm_pull('r1', 'def', 'Followed again');
  IF v <> 'written' OR (SELECT pipeline_id FROM public.deals WHERE id = d1) <> public.swm_id('def') THEN RAISE EXCEPTION 'after the push failed for good: %', v; END IF;
  -- another waiting field holds nothing back
  PERFORM public.crm_outbox_add('org_swm', public.swm_id('conn'), JSONB_BUILD_ARRAY(JSONB_BUILD_OBJECT('object', 'deal', 'sellton_id',
    'd5180000-0000-4000-8000-000000000003', 'operation', 'update', 'fields', '["amount", "pipeline_stage_id"]'::JSONB)));
  IF public.swm_pull('r3', 'new', 'Other field') <> 'written' THEN RAISE EXCEPTION 'another field'; END IF;
END $$;

-- beside: the page was read before the move, waits for the deal's row lock, and then sees the move
DO $$
DECLARE
  c TEXT := FORMAT('host=%s dbname=%s user=%s', SPLIT_PART(current_setting('unix_socket_directories'), ',', 1), current_database(), current_user);
  v TEXT;
BEGIN
  PERFORM dblink_connect('a', c);
  PERFORM dblink_connect('b', c);
  PERFORM dblink_exec('b', 'SET lock_timeout = ''20s''');
  PERFORM dblink_exec('a', 'BEGIN');
  PERFORM * FROM dblink('a', 'SELECT public.move_crm_deal_to_pipeline(''org_swm'', ''d5180000-0000-4000-8000-000000000002'', ''u_swm'', public.swm_id(''def''), public.swm_id(''new''))::TEXT') AS t(x TEXT);
  PERFORM dblink_send_query('b', 'SELECT public.swm_pull(''r2'', ''def'', ''Old page'')');
  PERFORM pg_sleep(0.6);
  IF dblink_is_busy('b') = 0 THEN RAISE EXCEPTION 'the page did not wait for the move'; END IF;
  PERFORM dblink_exec('a', 'COMMIT');
  SELECT x INTO v FROM dblink_get_result('b') AS t(x TEXT);
  IF v <> 'not_stored' THEN RAISE EXCEPTION 'move beside a page: %', v; END IF;
  IF (SELECT pipeline_id FROM public.deals WHERE id = 'd5180000-0000-4000-8000-000000000002') <> public.swm_id('new') THEN RAISE EXCEPTION 'the move was written back'; END IF;
  PERFORM dblink_disconnect('a');
  PERFORM dblink_disconnect('b');
END $$;
