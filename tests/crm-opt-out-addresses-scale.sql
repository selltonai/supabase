-- Disposable database only, after migration 508; this suite commits (it uses several sessions, through dblink). What a page costs in
-- a workspace of 100,000 contacts, 3,000 of them with a tag; pages at once.
CREATE EXTENSION IF NOT EXISTS dblink;
INSERT INTO organization(id) VALUES ('os-a') ON CONFLICT DO NOTHING;
INSERT INTO crm_providers(provider, display_name, is_crm) VALUES ('os_crm', 'Scale CRM', true) ON CONFLICT DO NOTHING;
SELECT count(crm_connect('os-a', 'os_crm', '1', 'api_token', '{}', 'u'));
INSERT INTO contacts (organization_id, name, email)
SELECT 'os-a', 'S' || g, 'w' || g || CASE WHEN g % 33 = 0 THEN '+t' ELSE '' END || '@scale.example' FROM generate_series(1, 100000) g;
ANALYZE contacts;
CREATE FUNCTION os_page(p_from integer, p_to integer, p_check text[] DEFAULT '{}') RETURNS jsonb LANGUAGE sql AS $$
  SELECT crm_take_opt_outs('os-a', (SELECT id FROM crm_connections WHERE organization_id = 'os-a'), COALESCE((SELECT jsonb_agg(jsonb_build_object(
    'record', g::text, 'emails', jsonb_build_array('w' || g || '@scale.example'))) FROM generate_series(p_from, p_to) g), '[]'), '{}', p_check);
$$;
DO $$
DECLARE t0 timestamptz; a numeric; b numeric; c numeric; n integer; v jsonb;
BEGIN
  t0 := clock_timestamp(); v := os_page(1, 1000); a := extract(epoch FROM clock_timestamp() - t0) * 1000;
  IF jsonb_array_length(v->'set') <> 1000 THEN RAISE EXCEPTION 'set %', jsonb_array_length(v->'set'); END IF;
  t0 := clock_timestamp(); v := os_page(1, 1000); b := extract(epoch FROM clock_timestamp() - t0) * 1000;
  IF v->'set' <> '[]' THEN RAISE EXCEPTION 'again: %', v->'set'; END IF;
  t0 := clock_timestamp(); v := os_page(1, 0, ARRAY(SELECT 'w' || g || '+x@scale.example' FROM generate_series(501, 1500) g)); c := extract(epoch FROM clock_timestamp() - t0) * 1000;
  IF jsonb_array_length(v->'listed') <> 500 THEN RAISE EXCEPTION 'listed %', jsonb_array_length(v->'listed'); END IF;
  RAISE NOTICE 'a page of 1,000 new opt-outs % ms, the same again % ms, 1,000 addresses looked up % ms', round(a), round(b), round(c);
  IF a > 8000 OR b > 2000 OR c > 2000 THEN RAISE EXCEPTION 'too slow'; END IF;
END $$;
SELECT dblink_connect(n, format('host=%s dbname=%s user=%s', split_part(current_setting('unix_socket_directories'), ',', 1), current_database(), current_user))
  FROM unnest(ARRAY['one', 'two']) n;
DO $$
DECLARE bad integer := 0; i integer;
BEGIN
  FOR i IN 1..50 LOOP   -- two pages with the same people, and a person who takes one off meanwhile
    PERFORM dblink_send_query('one', format('SELECT os_page(%s, %s)::text', 2000 + i * 20, 2030 + i * 20));
    PERFORM dblink_send_query('two', CASE WHEN i % 2 = 0 THEN format('SELECT os_page(%s, %s)::text', 2000 + i * 20, 2030 + i * 20)
      ELSE format($q$UPDATE contacts SET do_not_contact = false WHERE organization_id = 'os-a' AND email = 'w%s@scale.example' RETURNING 'x'::text$q$, 2010 + i * 20) END);
    BEGIN
      PERFORM * FROM dblink_get_result('one') AS t(x text); PERFORM * FROM dblink_get_result('one') AS t(x text);
      PERFORM * FROM dblink_get_result('two') AS t(x text); PERFORM * FROM dblink_get_result('two') AS t(x text);
    EXCEPTION WHEN OTHERS THEN bad := bad + 1; RAISE NOTICE '%', SQLERRM;
    END;
  END LOOP;
  IF bad > 0 THEN RAISE EXCEPTION 'failed % times', bad; END IF;
END $$;
SELECT dblink_disconnect('one'), dblink_disconnect('two');
