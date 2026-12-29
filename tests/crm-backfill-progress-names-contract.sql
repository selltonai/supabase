\set ON_ERROR_STOP on

-- 564 (stage QA of lane A2, A6 and A11): a stopped backfill says what was really sent; "Take names" takes the CRM's current
-- name as Sellton last read it, never a stale issue text. No vendor is assumed: one made-up provider. Run with
-- tests/run-crm-backfill-progress-names-contract.sh. Everything rolls back.
BEGIN;
SET LOCAL TIME ZONE 'UTC';

INSERT INTO organization (id, name) VALUES ('bp-a', 'A');
INSERT INTO "user" (id, email) VALUES ('bp-u1', 'ada@example.com');
INSERT INTO user_organizations (user_id, organization_id, role) VALUES ('bp-u1', 'bp-a', 'org:admin');
INSERT INTO crm_providers (provider, display_name, is_crm) VALUES ('acme_crm', 'Acme CRM', true)
ON CONFLICT (provider) DO NOTHING;

CREATE FUNCTION pg_temp.co(p_name text) RETURNS uuid LANGUAGE sql AS $$
  INSERT INTO companies (organization_id, name) VALUES ('bp-a', p_name) RETURNING id $$;
CREATE FUNCTION pg_temp.person(p_name text) RETURNS uuid LANGUAGE sql AS $$
  INSERT INTO contacts (organization_id, name, email) VALUES ('bp-a', p_name, lower(replace(p_name, ' ', '.')) || '@example.com')
  RETURNING id $$;
CREATE FUNCTION pg_temp.link(p_object text, p_id uuid, p_connection uuid) RETURNS text LANGUAGE sql AS $$
  INSERT INTO crm_external_ids (organization_id, connection_id, object, sellton_id, remote_id)
  VALUES ('bp-a', p_connection, p_object, p_id, p_object || ':' || p_id::text) RETURNING remote_id $$;
CREATE FUNCTION pg_temp.expect(p_what text, p_got text, p_want text) RETURNS void LANGUAGE plpgsql AS $$
BEGIN IF p_got IS DISTINCT FROM p_want THEN RAISE EXCEPTION '%: got %, want %', p_what, p_got, p_want; END IF; END $$;

DO $$
DECLARE
  c crm_connections; s jsonb; n int; job uuid; job2 uuid; mixed uuid; run uuid;
  kilo uuid; lima uuid; mike uuid; nov uuid; oscar uuid; papa uuid; r text;
BEGIN
  c := crm_connect('bp-a', 'acme_crm', '1', 'api_token', '{}', 'bp-u1');
  UPDATE crm_connections SET status = 'active', paused = false WHERE id = c.id;
  PERFORM crm_set_connection_switch('bp-a', c.id, 'push_fill_blanks', true, 'bp-u1');

  -- A6. 20 linked companies; the push writes 10, ends 1 folded and 1 switched off; the stop ends the other 8 ----------
  FOR n IN 1 .. 20 LOOP
    PERFORM pg_temp.link('company', pg_temp.co('Co ' || n), c.id);
  END LOOP;
  s := crm_backfill_start('bp-a', c.id, 'push_fill_blanks', 'manual', 'bp-u1');
  job := (s->>'id')::uuid;
  PERFORM pg_temp.expect('total', s->>'total', '20');
  PERFORM pg_temp.expect('queued', s->>'queued', '20');
  UPDATE crm_backfills SET started_at = now() - interval '2 hours' WHERE id = job;
  UPDATE crm_sync_outbox o SET status = 'done', finished_at = now() - interval '1 hour',
         error_code = CASE WHEN z.n = 11 THEN 'folded' WHEN z.n = 12 THEN 'switched_off' END
    FROM (SELECT id, row_number() OVER (ORDER BY id) AS n FROM crm_sync_outbox
           WHERE connection_id = c.id AND status = 'waiting') z
   WHERE o.id = z.id AND z.n <= 12;
  -- one of the waiting rows also holds a person's own change: a stop does not end it
  SELECT sellton_id INTO mixed FROM crm_sync_outbox WHERE connection_id = c.id AND status = 'waiting' ORDER BY id LIMIT 1;
  UPDATE crm_sync_outbox SET fields = ARRAY['backfill:push_fill_blanks', 'name'] WHERE connection_id = c.id
     AND sellton_id = mixed AND status = 'waiting';
  s := crm_backfill_status('bp-a', c.id);
  PERFORM pg_temp.expect('running: sent live', s->0->>'sent', '10');
  PERFORM pg_temp.expect('running: waiting', s->0->>'waiting', '8');

  s := crm_backfill_stop('bp-a', c.id, 'push_fill_blanks', 'bp-u1');
  PERFORM pg_temp.expect('stopped', s->>'status', 'stopped');
  PERFORM pg_temp.expect('stop answer sent', s->>'sent', '10');
  PERFORM pg_temp.expect('the audit line', (SELECT after_value FROM crm_sync_audit WHERE connection_id = c.id
     AND field = 'backfill:push_fill_blanks' AND after_value LIKE 'stopped%'), 'stopped, 10 of 20');
  SELECT count(*) INTO n FROM crm_sync_outbox WHERE connection_id = c.id AND error_code = 'backfill_stopped';
  PERFORM pg_temp.expect('ended by the stop', n::text, '7');
  s := crm_backfill_status('bp-a', c.id);
  PERFORM pg_temp.expect('stopped: sent', s->0->>'sent', '10');
  PERFORM pg_temp.expect('stopped: total', s->0->>'total', '20');
  PERFORM pg_temp.expect('stopped: the mixed row still waits', s->0->>'waiting', '1');
  -- the purge deletes done rows after 30 days: the count was kept on the job
  DELETE FROM crm_sync_outbox WHERE connection_id = c.id AND status = 'done';
  PERFORM pg_temp.expect('kept after the purge', crm_backfill_status('bp-a', c.id)->0->>'sent', '10');
  PERFORM pg_temp.expect('kept on the row', (SELECT sent::text FROM crm_backfills WHERE id = job), '10');

  -- a new job runs to the end: done keeps its count too
  s := crm_backfill_start('bp-a', c.id, 'push_fill_blanks', 'manual', 'bp-u1');
  job2 := (s->>'id')::uuid;
  PERFORM pg_temp.expect('a new job', (job2 <> job)::text, 'true');
  UPDATE crm_sync_outbox SET status = 'done', finished_at = now() WHERE connection_id = c.id AND status = 'waiting';
  PERFORM crm_backfill_queue('bp-a');
  s := crm_backfill_status('bp-a', c.id);
  PERFORM pg_temp.expect('done', s->0->>'status', 'done');
  PERFORM pg_temp.expect('done: all sent', s->0->>'sent', s->0->>'queued');
  DELETE FROM crm_sync_outbox WHERE connection_id = c.id AND status = 'done';
  PERFORM pg_temp.expect('done: kept after the purge', crm_backfill_status('bp-a', c.id)->0->>'sent', s->0->>'queued');

  -- A11. Take names: the CRM's current name as last read -------------------------------------------------------------
  INSERT INTO crm_sync_runs (organization_id, connection_id, mode, objects) VALUES ('bp-a', c.id, 'first_import', ARRAY['company'])
  RETURNING id INTO run;
  kilo := pg_temp.co('Kilo'); lima := pg_temp.co('Lima'); mike := pg_temp.co('Mike'); nov := pg_temp.co('November');
  oscar := pg_temp.co('Oscar'); papa := pg_temp.person('Papa Lee');

  -- renamed again after the issue: the newer name is taken, not the issue's
  r := pg_temp.link('company', kilo, c.id);
  INSERT INTO crm_sync_records (organization_id, connection_id, run_id, object, remote_id, payload, created_at) VALUES
    ('bp-a', c.id, run, 'company', r, '{"name": "Kilo Two"}', now() - interval '2 days'),
    ('bp-a', c.id, run, 'company', r, '{"name": "Kilo Three"}', now() - interval '1 day');
  -- renamed back to Sellton's name: left out
  r := pg_temp.link('company', lima, c.id);
  INSERT INTO crm_sync_records (organization_id, connection_id, run_id, object, remote_id, payload, created_at) VALUES
    ('bp-a', c.id, run, 'company', r, '{"name": "Lima New"}', now() - interval '2 days'),
    ('bp-a', c.id, run, 'company', r, '{"name": " lima. "}', now() - interval '1 day');
  -- payload cut by the purge, nothing read after the issue: the issue's name
  r := pg_temp.link('company', mike, c.id);
  INSERT INTO crm_sync_records (organization_id, connection_id, run_id, object, remote_id, payload, created_at) VALUES
    ('bp-a', c.id, run, 'company', r, NULL, now() - interval '20 days');
  -- payload cut, but read again after the issue: unknown, left out
  r := pg_temp.link('company', nov, c.id);
  INSERT INTO crm_sync_records (organization_id, connection_id, run_id, object, remote_id, payload, created_at) VALUES
    ('bp-a', c.id, run, 'company', r, NULL, now() - interval '15 days');
  -- a newer row that read nothing does not count
  r := pg_temp.link('company', oscar, c.id);
  INSERT INTO crm_sync_records (organization_id, connection_id, run_id, object, remote_id, payload, created_at) VALUES
    ('bp-a', c.id, run, 'company', r, '{"name": "Oscar New"}', now() - interval '2 days'),
    ('bp-a', c.id, run, 'company', r, '{"not_read": "rate_limited"}', now() - interval '1 day');
  -- a person: first and last name
  r := pg_temp.link('person', papa, c.id);
  INSERT INTO crm_sync_records (organization_id, connection_id, run_id, object, remote_id, payload, created_at) VALUES
    ('bp-a', c.id, run, 'person', r, '{"first_name": "Papa", "last_name": "Smith"}', now() - interval '1 day');

  INSERT INTO crm_sync_issues (organization_id, connection_id, object, remote_id, kind, reason, sellton_id, created_at) VALUES
    ('bp-a', c.id, 'company', 'k1', 'rename_not_applied', 'the source calls it Kilo Two', kilo, now() - interval '2 days'),
    ('bp-a', c.id, 'company', 'l1', 'rename_not_applied', 'the source calls it Lima New', lima, now() - interval '2 days'),
    ('bp-a', c.id, 'company', 'm1', 'rename_not_applied', 'the source calls it Mike New', mike, now() - interval '19 days'),
    ('bp-a', c.id, 'company', 'n1', 'rename_not_applied', 'the source calls it November New', nov, now() - interval '19 days'),
    ('bp-a', c.id, 'company', 'o1', 'rename_not_applied', 'the source calls it Oscar New', oscar, now() - interval '2 days'),
    ('bp-a', c.id, 'person', 'p1', 'rename_not_applied', 'the source calls them Papa Old', papa, now() - interval '2 days');

  PERFORM pg_temp.expect('candidates', (SELECT string_agg(k.name, '|' ORDER BY k.name)
     FROM crm_take_names_candidates('bp-a', c.id) k), 'Kilo Three|Mike New|Oscar New|Papa Smith');
  PERFORM pg_temp.expect('preview', crm_take_names_preview('bp-a', c.id)::text, '{"count": 4, "people": 1, "companies": 3}');
  s := crm_take_names('bp-a', c.id, 'bp-u1');
  PERFORM pg_temp.expect('taken', s->>'taken', '4');
  PERFORM pg_temp.expect('renamed again', (SELECT name FROM companies WHERE id = kilo), 'Kilo Three');
  PERFORM pg_temp.expect('came back: untouched', (SELECT name FROM companies WHERE id = lima), 'Lima');
  PERFORM pg_temp.expect('cut, not read since', (SELECT name FROM companies WHERE id = mike), 'Mike New');
  PERFORM pg_temp.expect('cut, read since: untouched', (SELECT name FROM companies WHERE id = nov), 'November');
  PERFORM pg_temp.expect('not-read row skipped', (SELECT name FROM companies WHERE id = oscar), 'Oscar New');
  PERFORM pg_temp.expect('person', (SELECT name || '|' || firstname || '|' || lastname FROM contacts WHERE id = papa),
                         'Papa Smith|Papa|Smith');
  PERFORM pg_temp.expect('the two left out stay open', (SELECT count(*)::text FROM crm_sync_issues
     WHERE connection_id = c.id AND resolved_at IS NULL AND kind = 'rename_not_applied'), '2');
  PERFORM pg_temp.expect('nothing left to take', crm_take_names_preview('bp-a', c.id)->>'count', '0');
END $$;

ROLLBACK;
\echo 'crm-backfill-progress-names-contract: ok'
