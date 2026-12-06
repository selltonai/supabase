-- Disposable database only, after migration 518; this suite commits (it uses several sessions, through dblink). What a person
-- changes while the undo runs is theirs, and the undo does not wait for it (review 2 and 16).
CREATE EXTENSION IF NOT EXISTS dblink;
INSERT INTO organization (id, name) VALUES ('ul-a', 'Undo locks');
CREATE FUNCTION ul_connect(p_name text) RETURNS void LANGUAGE sql AS $$
  SELECT dblink_connect(p_name, format('host=%s dbname=%s user=%s', split_part(current_setting('unix_socket_directories'), ',', 1),
                                       current_database(), current_user))::text;
$$;
CREATE TABLE ul (imp uuid);
DO $$
DECLARE conn uuid; run uuid; imp uuid;
BEGIN
  SELECT id INTO conn FROM crm_ensure_csv_connection('ul-a');
  INSERT INTO crm_sync_runs (organization_id, connection_id, mode, objects) VALUES ('ul-a', conn, 'first_import', ARRAY['person']) RETURNING id INTO run;
  INSERT INTO crm_imports (organization_id, kind, object, status, run_id, file_path, finished_at, undo_until)
  VALUES ('ul-a', 'import', 'person', 'done', run, 'f', now() - interval '30 minutes', now() + interval '1 day') RETURNING id INTO imp;
  INSERT INTO ul VALUES (imp);
  INSERT INTO contacts (organization_id, name) SELECT 'ul-a', 'L ' || g FROM generate_series(1, 20) g;
  SET LOCAL session_replication_role = replica;
  UPDATE contacts SET updated_at = now() - interval '1 hour' WHERE organization_id = 'ul-a';
  SET LOCAL session_replication_role = origin;
  INSERT INTO crm_external_ids (organization_id, connection_id, object, sellton_id, remote_id, created_run_id)
  SELECT 'ul-a', conn, 'person', id, 'n:' || name, run FROM contacts WHERE organization_id = 'ul-a';
END $$;

SELECT ul_connect('person'), ul_connect('undo');
SELECT dblink_exec('undo', $q$SET statement_timeout = '3s'$q$);
SELECT dblink_exec('person', 'BEGIN');
SELECT dblink_exec('person', $q$UPDATE contacts SET headline = 'mine', updated_at = clock_timestamp() WHERE organization_id = 'ul-a' AND name = 'L 7'$q$);
DO $$
DECLARE t0 timestamptz := clock_timestamp(); v jsonb;
BEGIN
  SELECT r INTO v FROM dblink('undo', format('SELECT crm_undo_import(%L, %L, 2000)', 'ul-a', (SELECT imp FROM ul))) AS x(r jsonb);
  IF clock_timestamp() - t0 > interval '2 seconds' THEN RAISE EXCEPTION 'the undo waited'; END IF;
  IF (v->>'done')::boolean OR (v->>'contacts')::int <> 19 OR (v->>'left')::int <> 1 OR (v->>'kept')::int <> 0 THEN RAISE EXCEPTION 'while it is held: %', v; END IF;
END $$;
SELECT dblink_exec('person', 'COMMIT');
DO $$
DECLARE v jsonb;
BEGIN
  SELECT r INTO v FROM dblink('undo', format('SELECT crm_undo_import(%L, %L, 2000)', 'ul-a', (SELECT imp FROM ul))) AS x(r jsonb);
  IF NOT (v->>'done')::boolean OR (v->>'kept')::int <> 1 OR (SELECT headline FROM contacts WHERE organization_id = 'ul-a') IS DISTINCT FROM 'mine' THEN
    RAISE EXCEPTION 'the edit of a person: %', v;
  END IF;
END $$;
-- the delete asks again what was asked before the lock: called with a record changed since, it takes nothing
DO $$
DECLARE i crm_imports; k uuid;
BEGIN
  SELECT * INTO i FROM crm_imports WHERE id = (SELECT imp FROM ul);
  SELECT id INTO k FROM contacts WHERE organization_id = 'ul-a';
  UPDATE crm_external_ids SET created_run_id = i.run_id WHERE sellton_id = k;
  IF crm_undo_delete(i, 'person', ARRAY[k]) <> '{}' THEN RAISE EXCEPTION 'the delete must ask for itself'; END IF;
END $$;
SELECT dblink_disconnect('person'), dblink_disconnect('undo');
