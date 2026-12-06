-- Disposable database only, after 511; this suite commits (two sessions, through dblink). The sweep and the purge wait for nobody: a
-- row somebody is saving is left for the next time.
CREATE EXTENSION IF NOT EXISTS dblink;
INSERT INTO organization(id) VALUES ('tw-a') ON CONFLICT DO NOTHING;
INSERT INTO crm_providers(provider, display_name, is_crm) VALUES ('sweep_crm', 'Sweep CRM', true) ON CONFLICT DO NOTHING;
SELECT (crm_connect('tw-a', 'sweep_crm', '1', 'api_token', '{}', 'u')).status;
INSERT INTO tasks (id, organization_id, title, status, task_type, metadata)
SELECT md5('tw' || i)::uuid, 'tw-a', 'T' || i, 'completed', 'crm_task', '{}' FROM generate_series(1, 2) i;
INSERT INTO crm_external_ids (organization_id, connection_id, object, sellton_id, remote_id, remote_fields)
SELECT 'tw-a', c.id, 'activity', md5('tw' || i)::uuid, 'a' || i, '{"k": 1}' FROM crm_connections c, generate_series(1, 2) i WHERE c.organization_id = 'tw-a';
SELECT dblink_connect('holder', format('host=%s dbname=%s user=%s', split_part(current_setting('unix_socket_directories'), ',', 1),
                                       current_database(), current_user));
SELECT dblink_exec('holder', 'BEGIN');
SELECT dblink_exec('holder', $q$UPDATE tasks SET title = 'being saved' WHERE id = md5('tw1')::uuid$q$);
SELECT dblink_exec('holder', $q$UPDATE crm_external_ids SET updated_at = now() WHERE organization_id = 'tw-a' AND remote_id = 'a1'$q$);
SET lock_timeout = '2s';
DO $$
DECLARE
  c uuid := (SELECT id FROM crm_connections WHERE organization_id = 'tw-a'); n integer;
BEGIN
  n := crm_task_sweep('tw-a', c);
  IF n <> 1 OR (SELECT count(*) FROM crm_sync_outbox WHERE connection_id = c AND sellton_id = md5('tw2')::uuid) <> 1 THEN RAISE EXCEPTION 'the sweep: %', n; END IF;
  UPDATE crm_connections SET status = 'disconnected', disconnected_at = now() - interval '40 days' WHERE id = c;
  n := purge_crm_remote_fields();
  IF n <> 1 THEN RAISE EXCEPTION 'the purge: %', n; END IF;
  UPDATE crm_connections SET status = 'active', disconnected_at = NULL WHERE id = c;
END $$;
SELECT dblink_exec('holder', 'COMMIT');
DO $$
DECLARE
  c uuid := (SELECT id FROM crm_connections WHERE organization_id = 'tw-a');
BEGIN
  IF crm_task_sweep('tw-a', c) <> 1 THEN RAISE EXCEPTION 'the one that was held'; END IF;
  IF crm_task_sweep('tw-a', c) <> 0 THEN RAISE EXCEPTION 'sent twice'; END IF;
  IF (SELECT count(*) FROM crm_sync_outbox WHERE connection_id = c) <> 2 THEN RAISE EXCEPTION 'the outbox'; END IF;
END $$;
SELECT dblink_disconnect('holder');
