\set ON_ERROR_STOP on

-- 512 (CRM C1): two moves at once, a move beside a pull of the same deal, a move beside an archive, two deals of one
-- company into one pipeline. Two sessions (dblink), so the rows are committed: a disposable database only, never a shared
-- one. Run with tests/run-crm-move-deal-contract.sh.
CREATE EXTENSION IF NOT EXISTS dblink;
ALTER TABLE public.tasks ADD COLUMN IF NOT EXISTS body TEXT, ADD COLUMN IF NOT EXISTS pre_generated_copy TEXT;
ALTER TABLE public.campaigns ADD COLUMN IF NOT EXISTS status TEXT;

CREATE TABLE public.mvc_ids (k TEXT PRIMARY KEY, id UUID);
INSERT INTO public.organization (id, name) VALUES ('org_mvc', 'Move concurrent');
INSERT INTO public."user" (id, email) VALUES ('u_mvc', 'mvc@example.com');
INSERT INTO public.user_organizations (user_id, organization_id) VALUES ('u_mvc', 'org_mvc');
INSERT INTO public.companies (id, organization_id, name)
SELECT ('c5130000-0000-4000-8000-00000000000' || n)::UUID, 'org_mvc', 'Company ' || n FROM GENERATE_SERIES(1, 5) n;
INSERT INTO public.mvc_ids VALUES ('def', public.ensure_crm_default_pipeline('org_mvc'));
INSERT INTO public.mvc_ids SELECT 'p' || n, (public.create_crm_pipeline('org_mvc', 'u_mvc', 'P' || n, 'new_business',
  '[{"name":"Check","meaning":"lead"}]')).id FROM GENERATE_SERIES(1, 5) n;
INSERT INTO public.deals (id, organization_id, company_id, name, stage, owner_user_id, currency, pipeline_id, source_kind)
SELECT ('d5130000-0000-4000-8000-00000000000' || n)::UUID, 'org_mvc', ('c5130000-0000-4000-8000-00000000000' || n)::UUID,
       'Deal ' || n, 'LEAD', 'u_mvc', 'EUR', (SELECT id FROM public.mvc_ids WHERE k = 'def'), 'manual'
FROM GENERATE_SERIES(1, 4) n;
-- the second open deal of company 4, in p1
INSERT INTO public.deals (id, organization_id, company_id, name, stage, owner_user_id, currency, pipeline_id, source_kind)
SELECT 'd5130000-0000-4000-8000-000000000005', 'org_mvc', 'c5130000-0000-4000-8000-000000000004', 'Deal 5', 'LEAD', 'u_mvc',
       'EUR', id, 'manual' FROM public.mvc_ids WHERE k = 'p1';
INSERT INTO public.crm_providers (provider, display_name, is_crm) VALUES ('madeup', 'Made Up', TRUE) ON CONFLICT DO NOTHING;
INSERT INTO public.crm_connections (organization_id, provider, status, auth_type, remote_account_id)
VALUES ('org_mvc', 'madeup', 'active', 'api_token', 'mvc');
INSERT INTO public.mvc_ids SELECT 'conn', id FROM public.crm_connections WHERE organization_id = 'org_mvc';
INSERT INTO public.mvc_ids SELECT 'def_lead', s.id FROM public.pipeline_stages s
WHERE s.pipeline_id = (SELECT id FROM public.mvc_ids WHERE k = 'def') AND s.meaning = 'lead';
INSERT INTO public.mvc_ids SELECT 'p1_lead', s.id FROM public.pipeline_stages s WHERE s.pipeline_id = (SELECT id FROM public.mvc_ids WHERE k = 'p1');
INSERT INTO public.crm_external_ids (organization_id, connection_id, object, sellton_id, remote_id)
SELECT 'org_mvc', (SELECT id FROM public.mvc_ids WHERE k = 'conn'), x.o, x.i, x.r FROM (VALUES
  ('deal', 'd5130000-0000-4000-8000-000000000002'::UUID, 'r2'),
  ('deal', 'd5130000-0000-4000-8000-000000000003'::UUID, 'r3'),
  ('pipeline', (SELECT id FROM public.mvc_ids WHERE k = 'def'), 'rp0'), ('pipeline', (SELECT id FROM public.mvc_ids WHERE k = 'p1'), 'rp1'),
  ('stage', (SELECT id FROM public.mvc_ids WHERE k = 'def_lead'), 'rs0'), ('stage', (SELECT id FROM public.mvc_ids WHERE k = 'p1_lead'), 'rs1')
) AS x(o, i, r);

CREATE FUNCTION public.mvc_id(p TEXT) RETURNS UUID LANGUAGE sql AS $$ SELECT id FROM public.mvc_ids WHERE k = p $$;
CREATE FUNCTION public.mvc_move(p_deal INTEGER, p_from TEXT, p_to TEXT) RETURNS TEXT LANGUAGE plpgsql AS $$
DECLARE v_detail TEXT;
BEGIN
  PERFORM public.move_crm_deal_to_pipeline('org_mvc', ('d5130000-0000-4000-8000-00000000000' || p_deal)::UUID, 'u_mvc',
                                           public.mvc_id(p_from), public.mvc_id(p_to));
  RETURN 'moved';
EXCEPTION WHEN OTHERS THEN
  GET STACKED DIAGNOSTICS v_detail = PG_EXCEPTION_DETAIL;
  RETURN COALESCE(NULLIF(v_detail, ''), SQLERRM);
END $$;
CREATE FUNCTION public.mvc_open(p TEXT) RETURNS VOID LANGUAGE plpgsql AS $$
BEGIN
  PERFORM dblink_connect(p, FORMAT('host=%s dbname=%s user=%s', SPLIT_PART(current_setting('unix_socket_directories'), ',', 1),
                                   current_database(), current_user));
  PERFORM dblink_exec(p, 'SET lock_timeout = ''20s''');
END $$;

SELECT public.mvc_open('a');
SELECT public.mvc_open('b');

CREATE FUNCTION public.mvc_both(p_name TEXT, p_first TEXT, p_second TEXT) RETURNS TEXT LANGUAGE plpgsql AS $$
DECLARE a TEXT; b TEXT;
BEGIN
  -- the first holds its locks, the second starts, the first commits, the second goes on
  PERFORM dblink_exec('a', 'BEGIN');
  SELECT r INTO a FROM dblink('a', 'SELECT (' || p_first || ')::TEXT') AS t(r TEXT);
  PERFORM dblink_send_query('b', 'SELECT (' || p_second || ')::TEXT');
  PERFORM pg_sleep(0.6);
  IF dblink_is_busy('b') = 0 AND p_name NOT LIKE '%free%' THEN
    RAISE EXCEPTION '%: the second did not wait for the first', p_name;
  END IF;
  PERFORM dblink_exec('a', 'COMMIT');
  SELECT r INTO b FROM dblink_get_result('b') AS t(r TEXT);
  PERFORM * FROM dblink_get_result('b') AS t(r TEXT);
  RETURN a || ' | ' || b;
END $$;

DO $$
DECLARE
  v TEXT;
  pull TEXT := 'SELECT STRING_AGG(COALESCE(x.skip_reason, ''written''), '','') FROM public.crm_sync_deals(''org_mvc'', public.mvc_id(''conn''), NULL, %L) x';
  rows TEXT;
BEGIN
  -- two moves of one deal: the second is refused and told
  v := public.mvc_both('two moves', 'public.mvc_move(1, ''def'', ''p1'')', 'public.mvc_move(1, ''def'', ''p2'')');
  IF v <> 'moved | deal_moved_already' THEN RAISE EXCEPTION 'two moves: %', v; END IF;

  -- a move, then a pull of the same deal that waited: the pull names the remote's pipeline and stage, both are written
  rows := JSONB_BUILD_ARRAY(JSONB_BUILD_OBJECT('key', 'r2', 'name', 'Renamed there', 'pipeline_id', public.mvc_id('def'),
                                               'pipeline_stage_id', public.mvc_id('def_lead')))::TEXT;
  v := public.mvc_both('move then pull', 'public.mvc_move(2, ''def'', ''p1'')', FORMAT(pull, rows));
  IF v <> 'moved | not_stored' THEN RAISE EXCEPTION 'move then pull: %', v; END IF;

  -- a pull, then a move that waited: the move goes on what the pull left
  rows := JSONB_BUILD_ARRAY(JSONB_BUILD_OBJECT('key', 'r3', 'name', 'Pulled first'))::TEXT;
  v := public.mvc_both('pull then move', FORMAT(pull, rows), 'public.mvc_move(3, ''def'', ''p1'')');
  IF v <> 'written | moved' THEN RAISE EXCEPTION 'pull then move: %', v; END IF;
  IF (SELECT name FROM public.deals WHERE id = 'd5130000-0000-4000-8000-000000000003') <> 'Pulled first'
     OR (SELECT pipeline_id FROM public.deals WHERE id = 'd5130000-0000-4000-8000-000000000003') <> public.mvc_id('p1') THEN
    RAISE EXCEPTION 'pull then move left something behind';
  END IF;

  -- a pipeline closed to new deals in the same moment
  v := public.mvc_both('close then move', '(public.set_crm_pipeline_state(''org_mvc'', public.mvc_id(''p5''), ''u_mvc'', ''closed_to_new'')->>''state'')',
                       'public.mvc_move(4, ''def'', ''p5'')');
  IF v <> 'closed_to_new | pipeline_not_active' THEN RAISE EXCEPTION 'close then move: %', v; END IF;

  -- two deals of one company into one pipeline
  v := public.mvc_both('one company', 'public.mvc_move(4, ''def'', ''p3'')', 'public.mvc_move(5, ''p1'', ''p3'')');
  IF v <> 'moved | open_deal_in_pipeline' THEN RAISE EXCEPTION 'one company: %', v; END IF;

  IF EXISTS (SELECT 1 FROM public.deals d LEFT JOIN public.pipeline_stages s ON s.id = d.pipeline_stage_id
             WHERE d.organization_id = 'org_mvc' AND s.pipeline_id IS DISTINCT FROM d.pipeline_id) THEN
    RAISE EXCEPTION 'a deal sits in a stage of another pipeline';
  END IF;
END $$;
SELECT dblink_disconnect('a'), dblink_disconnect('b');
