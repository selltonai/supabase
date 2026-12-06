-- Disposable database only, after migration 507; this suite commits (it uses two sessions, through dblink): a raised budget waits
-- for nobody (fourth check F7).
CREATE EXTENSION IF NOT EXISTS dblink;
INSERT INTO organization(id) VALUES ('wk-a') ON CONFLICT DO NOTHING;
INSERT INTO crm_providers(provider, display_name, is_crm) VALUES ('wake_crm', 'Wake CRM', true) ON CONFLICT DO NOTHING;
SELECT (crm_connect('wk-a', 'wake_crm', '1', 'api_token', '{}', 'u')).status;
SELECT dblink_connect('holder', format('host=%s dbname=%s user=%s', split_part(current_setting('unix_socket_directories'), ',', 1),
                                       current_database(), current_user));

-- a raised budget waits for nobody: a row somebody holds is left out, a locked table is left with a warning (F7)
DO $$
DECLARE c uuid := (SELECT id FROM crm_connections WHERE organization_id = 'wk-a');
BEGIN
  INSERT INTO crm_jobs (organization_id, kind, payload, dedupe_key, status, run_after, result)
  SELECT 'wk-a', 'sync_run', jsonb_build_object('connection_id', c), 'wkw' || g, 'waiting', now() + interval '5 hours', '{"waiting_for": "budget"}' FROM generate_series(1, 2) g;
END $$;
SELECT dblink_exec('holder', 'BEGIN');
SELECT dblink_exec('holder', $q$UPDATE crm_jobs SET dedupe_key = dedupe_key WHERE dedupe_key = 'wkw1'$q$);
SELECT dblink_exec('holder', 'LOCK TABLE crm_sync_outbox IN ACCESS EXCLUSIVE MODE');
DO $$
DECLARE t0 timestamptz := clock_timestamp(); ms numeric;
BEGIN
  UPDATE crm_connections SET settings = settings || '{"day_budget_override": 5000}' WHERE organization_id = 'wk-a';
  ms := extract(epoch FROM clock_timestamp() - t0) * 1000;
  RAISE NOTICE 'F7: the save took % ms', round(ms);
  IF ms > 1000 THEN RAISE EXCEPTION 'the save waited % ms', ms; END IF;
END $$;
SELECT dblink_exec('holder', 'COMMIT');
DO $$
BEGIN
  IF (SELECT array_agg(dedupe_key ORDER BY dedupe_key) FROM crm_jobs WHERE dedupe_key LIKE 'wkw%' AND run_after <= now()) IS DISTINCT FROM ARRAY['wkw2']
     OR (SELECT (settings->>'day_budget_override')::int FROM crm_connections WHERE organization_id = 'wk-a') <> 5000 THEN RAISE EXCEPTION 'woken'; END IF;
END $$;
SELECT dblink_disconnect('holder');
