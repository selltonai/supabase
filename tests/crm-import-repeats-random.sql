-- Disposable database only, after migration 518. Random worlds: each has a pool of sales and five files drawn from it (equal rows,
-- and rows that differ in one thing), each imported twice. Ids of the rows: none, true (one per sale), the row's number, a UUID per
-- sale, or mixed. What must hold, counted apart from the function: of the rows of a new file that say the same, as many are made as
-- there are more of them than of their equals that are there; a row with no day or no name is made; the same bytes make nothing.
-- A lost sale is a row that should have been made and was not. Worlds: \set worlds 1000 before, else 100.
\set ON_ERROR_STOP on
\if :{?worlds}
\else
  \set worlds 100
\endif
SELECT set_config('rnd.worlds', :'worlds', false);
INSERT INTO organization (id, name) VALUES ('rnd', 'Random'); INSERT INTO "user" (id) VALUES ('u_rnd'); INSERT INTO user_organizations (user_id, organization_id) VALUES ('u_rnd', 'rnd');
CREATE TABLE rnd_total (scheme text, files bigint, rows bigint, made bigint, lost bigint, twice bigint, repeats bigint, again_made bigint);

CREATE PROCEDURE rnd_run(p_worlds integer) LANGUAGE plpgsql AS $$
DECLARE
  conn uuid; pipes uuid[]; schemes text[] := ARRAY['none', 'true', 'row', 'uuid', 'mixed']; scheme text; w integer; f integer; n integer; k integer; i integer;
  cos uuid[]; cts uuid[]; pool jsonb[]; sale jsonb; row jsonb; rows jsonb; imp uuid; run uuid; sha text; saleid text; x record; c integer;
  names text[] := ARRAY['Licence', 'licence', 'Renewal', 'Setup fee', ' ', 'Licence 2'];
  days text[] := ARRAY['2026-01-15', '2026-02-15', '2026-03-15', '2025-01-15', NULL];
  amounts text[] := ARRAY['100', '100.00', '250.5', '99', NULL];
  currencies text[] := ARRAY['EUR', 'USD', 'CHF', NULL];
  v_made bigint; v_lost bigint; v_twice bigint; v_rep bigint; v_again bigint;
BEGIN
  SELECT id INTO conn FROM crm_ensure_csv_connection('rnd');
  pipes := ARRAY[ensure_crm_default_pipeline('rnd'),
                 (SELECT id FROM create_crm_pipeline('rnd', NULL, 'Second', 'new_business', '[{"name": "Lead", "meaning": "lead", "probability": 10}]'::jsonb))];
  -- everything a world's deals say, kept by the test itself
  CREATE TEMP TABLE IF NOT EXISTS rnd_there (says text, n integer) ON COMMIT PRESERVE ROWS;
  FOR w IN 1..p_worlds LOOP
    scheme := schemes[1 + (w % 5)];
    TRUNCATE rnd_there;
    cos := ARRAY(SELECT gen_random_uuid() FROM generate_series(1, 3)); cts := ARRAY(SELECT gen_random_uuid() FROM generate_series(1, 4));
    INSERT INTO companies (id, organization_id, name) SELECT u, 'rnd', 'W' || w || ' ' || u FROM unnest(cos) u;
    INSERT INTO contacts (id, organization_id, name) SELECT u, 'rnd', 'P' || u FROM unnest(cts) u;
    INSERT INTO company_contacts (organization_id, company_id, contact_id) SELECT 'rnd', a, b FROM unnest(cos) a, unnest(cts) b;
    pool := '{}';
    FOR i IN 1..(6 + floor(random() * 10))::int LOOP
      sale := jsonb_build_object('company_id', cos[1 + floor(random() * 3)::int], 'contact_ids', CASE WHEN random() < 0.2 THEN '[]'::jsonb ELSE jsonb_build_array(cts[1 + floor(random() * 4)::int]) END,
        'status', CASE WHEN random() < 0.7 THEN 'won' ELSE 'lost' END, 'name', names[1 + floor(random() * 6)::int], 'amount', amounts[1 + floor(random() * 5)::int],
        'currency', currencies[1 + floor(random() * 4)::int], 'closed_at', days[1 + floor(random() * 5)::int], 'pipeline_id', pipes[1 + floor(random() * 2)::int],
        'sale', gen_random_uuid());
      pool := pool || sale;
      -- its neighbour: another sale that differs in one thing
      IF random() < 0.6 THEN
        sale := sale || jsonb_build_object('sale', gen_random_uuid()) || CASE floor(random() * 8)::int
          WHEN 0 THEN jsonb_build_object('amount', '101') WHEN 1 THEN jsonb_build_object('currency', 'GBP') WHEN 2 THEN jsonb_build_object('closed_at', '2026-01-16')
          WHEN 3 THEN jsonb_build_object('name', 'Licence B') WHEN 4 THEN jsonb_build_object('contact_ids', jsonb_build_array(cts[1 + floor(random() * 4)::int]))
          WHEN 5 THEN jsonb_build_object('status', 'lost') WHEN 6 THEN jsonb_build_object('pipeline_id', pipes[2]) ELSE '{}'::jsonb END;
        pool := pool || sale;
      END IF;
    END LOOP;
    FOR f IN 1..5 LOOP
      n := 3 + floor(random() * 22)::int; rows := '[]'; sha := md5(random()::text) || md5(random()::text);
      FOR k IN 1..n LOOP
        sale := pool[1 + floor(random() * array_length(pool, 1))::int];
        saleid := CASE CASE WHEN scheme = 'mixed' THEN schemes[1 + floor(random() * 4)::int] ELSE scheme END
          WHEN 'none' THEN NULL WHEN 'true' THEN 'S-' || left(sale->>'sale', 8) WHEN 'row' THEN k::text ELSE sale->>'sale' END;
        row := (sale - 'sale') || jsonb_build_object('row', k, 'own_id', saleid, 'person_named', jsonb_array_length(sale->'contact_ids') > 0,
          'sellton_id', CASE WHEN saleid ~ '^[0-9a-f]{8}-' THEN saleid END);
        rows := rows || jsonb_build_array(row);
      END LOOP;
      FOR c IN 1..2 LOOP   -- the file, and the same bytes again
        INSERT INTO crm_sync_runs (organization_id, connection_id, mode, objects) VALUES ('rnd', conn, 'first_import', ARRAY['deal']) RETURNING id INTO run;
        INSERT INTO crm_imports (organization_id, kind, object, status, run_id, file_sha256, created_by) VALUES ('rnd', 'import', 'deal', 'running', run, sha, 'u_rnd') RETURNING id INTO imp;
        CREATE TEMP TABLE rnd_answer ON COMMIT DROP AS
          SELECT q.r, (q.r->>'row')::int AS nr, a.created, a.skip_reason,
                 -- what the row says, in the words of the rule; NULL: too little to be anybody's repeat
                 CASE WHEN btrim(q.r->>'name') = '' OR q.r->>'closed_at' IS NULL THEN NULL
                      ELSE concat_ws('|', q.r->>'company_id', COALESCE(q.r->'contact_ids'->>0, '-'), btrim(q.r->>'name'), COALESCE(((q.r->>'amount')::numeric)::float::text, '-'),
                                     COALESCE(q.r->>'currency', 'USD'), q.r->>'status', q.r->>'closed_at', q.r->>'pipeline_id', COALESCE(q.r->>'own_id', '-')) END AS says
          FROM jsonb_array_elements(rows) AS q(r)
          JOIN (SELECT * FROM crm_import_deals('rnd', imp, (SELECT jsonb_agg(e.v || jsonb_build_object('key', imp || ':' || (e.v->>'row')) ORDER BY (e.v->>'row')::int) FROM jsonb_array_elements(rows) AS e(v)))) a
            ON a.key = imp || ':' || (q.r->>'row');
        IF c = 1 THEN
          SELECT count(*) FILTER (WHERE created) INTO v_made FROM rnd_answer;
          -- expected of each group of rows that say the same: all but those that are there; of the rest: all
          SELECT COALESCE(sum(GREATEST(g.want - g.got, 0)), 0), COALESCE(sum(GREATEST(g.got - g.want, 0)), 0), COALESCE(sum(g.cnt - g.got), 0) INTO v_lost, v_twice, v_rep FROM (
            SELECT count(*) AS cnt, count(*) FILTER (WHERE a.created) AS got,
                   CASE WHEN a.says IS NULL THEN count(*) ELSE GREATEST(count(*) - COALESCE(max(t.n), 0), 0) END AS want
              FROM rnd_answer a LEFT JOIN rnd_there t ON t.says = a.says GROUP BY a.says) g;
          INSERT INTO rnd_there SELECT a.says, 0 FROM rnd_answer a WHERE a.says IS NOT NULL GROUP BY 1 HAVING NOT EXISTS (SELECT 1 FROM rnd_there t WHERE t.says = a.says);
          UPDATE rnd_there t SET n = t.n + g.got FROM (SELECT says, count(*) FILTER (WHERE created) AS got FROM rnd_answer GROUP BY 1) g WHERE g.says = t.says;
          v_again := 0;
        ELSE
          SELECT count(*) FILTER (WHERE created) INTO v_again FROM rnd_answer;
          INSERT INTO rnd_total VALUES (scheme, 1, n, v_made, v_lost, v_twice, v_rep, v_again);
        END IF;
        DROP TABLE rnd_answer;
        UPDATE crm_imports SET status = 'done' WHERE id = imp;
      END LOOP;
    END LOOP;
    COMMIT;
    IF w IN (2, 5, 10, 20, 50, 100, 200, 400, 700) THEN   -- nobody analyzes a database this young
      ANALYZE crm_external_ids; ANALYZE deals; ANALYZE crm_import_repeats; ANALYZE crm_imports; ANALYZE company_contacts; ANALYZE companies; ANALYZE contacts;
    END IF;
  END LOOP;
END;
$$;
SELECT setseed(0.518);
CALL rnd_run(current_setting('rnd.worlds')::integer);
SELECT COALESCE(scheme, 'ALL') AS ids, sum(files) AS files, sum(rows) AS rows, sum(made) AS made, sum(repeats) AS repeats, sum(lost) AS lost, sum(twice) AS made_twice,
       sum(again_made) AS same_bytes_made FROM rnd_total GROUP BY ROLLUP (scheme) ORDER BY scheme NULLS LAST;
DO $$
DECLARE r record;
BEGIN
  SELECT sum(lost) AS lost, sum(twice) AS twice, sum(again_made) AS again, sum(repeats) AS repeats INTO r FROM rnd_total;
  IF r.lost <> 0 OR r.twice <> 0 OR r.again <> 0 OR r.repeats = 0 THEN RAISE EXCEPTION 'lost %, made twice %, same bytes made %, repeats %', r.lost, r.twice, r.again, r.repeats; END IF;
END;
$$;
