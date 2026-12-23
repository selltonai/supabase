\set ON_ERROR_STOP on

-- 573 at the size of a first import: 30,000 notes on 3,000 open deals, each written at its deal, its person and its company by
-- crm_sync_timeline in pages of 500, as the connector does. The same pages with the marks of 573 off and on, turn by turn every five
-- pages, because a machine is not equally fast from one minute to the next; the marks may cost at most a tenth (the median page of
-- each). Prints both. Everything rolls back.
BEGIN;
SET LOCAL TIME ZONE 'UTC';
INSERT INTO organization (id, name) VALUES ('ns-a', 'A');
INSERT INTO "user" (id, email) VALUES ('ns-u1', 'ada@example.com');
INSERT INTO user_organizations (user_id, organization_id, role) VALUES ('ns-u1', 'ns-a', 'org:admin');
INSERT INTO crm_providers (provider, display_name, is_crm) VALUES ('acme_crm', 'Acme CRM', true) ON CONFLICT (provider) DO NOTHING;
CREATE TABLE pg_temp.w (n integer PRIMARY KEY, co uuid DEFAULT gen_random_uuid(), ct uuid DEFAULT gen_random_uuid(), d uuid DEFAULT gen_random_uuid());
INSERT INTO pg_temp.w (n) SELECT generate_series(1, 3000);
CREATE TABLE pg_temp.took (round integer, marked boolean, ms numeric);

-- without marks, the page's own two functions answer at once
CREATE TABLE pg_temp.held AS SELECT pg_get_functiondef('crm_note_page(uuid, text, jsonb)'::regprocedure) AS f1,
       pg_get_functiondef('crm_mark_note_page(uuid, text, jsonb, jsonb)'::regprocedure) AS f2;
CREATE FUNCTION pg_temp.triggers(p_on boolean) RETURNS void LANGUAGE plpgsql AS $$
DECLARE r record;
BEGIN
  FOR r IN SELECT tgname, tgrelid::regclass AS t FROM pg_trigger WHERE tgname LIKE 'trg\_crm\_note\_sources\_%' LOOP
    EXECUTE format('ALTER TABLE %s %s TRIGGER %I', r.t, CASE WHEN p_on THEN 'ENABLE' ELSE 'DISABLE' END, r.tgname);
  END LOOP;
  IF p_on THEN
    FOR r IN SELECT f1, f2 FROM pg_temp.held LOOP EXECUTE r.f1; EXECUTE r.f2; END LOOP;
  ELSE
    CREATE OR REPLACE FUNCTION public.crm_note_page(p_connection_id uuid, p_object text, p_rows jsonb)
    RETURNS TABLE (id uuid, place text, parent uuid, at timestamptz, words text) LANGUAGE sql AS $f$ SELECT NULL::uuid, '', NULL::uuid, NULL::timestamptz, '' WHERE false $f$;
    CREATE OR REPLACE FUNCTION public.crm_mark_note_page(p_connection_id uuid, p_object text, p_rows jsonb, p_was jsonb)
    RETURNS void LANGUAGE plpgsql AS $f$ BEGIN RETURN; END $f$;
  END IF;
END $$;

DO $$
DECLARE
  c uuid; pl uuid := ensure_crm_default_pipeline('ns-a'); b timestamptz; k integer; page integer; rows jsonb; ch jsonb; ms numeric := 0; v_on boolean;
  off_ms numeric; on_ms numeric; n integer; bad integer;
BEGIN
  INSERT INTO companies (id, organization_id, name) SELECT co, 'ns-a', 'Company ' || w.n FROM pg_temp.w;
  INSERT INTO contacts (id, organization_id, name) SELECT ct, 'ns-a', 'Person ' || w.n FROM pg_temp.w;
  INSERT INTO company_contacts (organization_id, company_id, contact_id) SELECT 'ns-a', co, ct FROM pg_temp.w;
  INSERT INTO deals (id, organization_id, company_id, primary_contact_id, name, pipeline_id, source_kind)
  SELECT d, 'ns-a', co, ct, 'Deal ' || w.n, pl, 'crm_sync' FROM pg_temp.w;
  INSERT INTO crm_connections (organization_id, provider, status, auth_type, created_by) VALUES ('ns-a', 'acme_crm', 'active', 'oauth', 'ns-u1') RETURNING id INTO c;
  INSERT INTO crm_external_ids (organization_id, connection_id, object, sellton_id, remote_id)
  SELECT 'ns-a', c, 'deal', d, w.n::text FROM pg_temp.w UNION ALL SELECT 'ns-a', c, 'person', ct, w.n::text FROM pg_temp.w
  UNION ALL SELECT 'ns-a', c, 'company', co, w.n::text FROM pg_temp.w;
  ANALYZE companies; ANALYZE contacts; ANALYZE deals; ANALYZE deal_people; ANALYZE crm_external_ids;
  SELECT settings INTO ch FROM crm_connections WHERE id = c;
  FOR k IN 0..4 LOOP   -- round 0 is the first import, with the marks; the others compare
    FOR page IN 0..59 LOOP
      IF page % 5 = 0 THEN
        v_on := k = 0 OR (page / 5 + k) % 2 = 0;
        PERFORM pg_temp.triggers(v_on);
      END IF;
      SELECT jsonb_agg(jsonb_build_object('key', 'r' || k || 'n' || i, 'names', jsonb_build_array('deal:' || w.n, 'person:' || w.n, 'company:' || w.n),
               'title', 'Note', 'content', 'Words of note ' || i || ' ' || repeat('lorem ipsum ', 60), 'at', now() - interval '200 days',
               'deal_id', w.d, 'contact_id', w.ct, 'company_id', w.co))
        INTO rows FROM generate_series(page * 500 + 1, page * 500 + 500) i JOIN pg_temp.w ON w.n = 1 + (i * 7) % 3000;
      b := clock_timestamp();
      SELECT count(*) FILTER (WHERE s.written <> 3) INTO bad FROM crm_sync_timeline('ns-a', c, 'note', rows, ch) s;
      ms := extract(epoch FROM clock_timestamp() - b) * 1000;
      IF bad > 0 THEN RAISE EXCEPTION '% notes were not written', bad; END IF;
      IF k > 0 AND page % 5 > 0 THEN INSERT INTO pg_temp.took VALUES (k, v_on, ms); END IF;   -- not the page that plans anew
    END LOOP;
    IF k = 0 THEN
      SELECT count(*) INTO n FROM deal_note_readings WHERE organization_id = 'ns-a' AND dirty_at IS NOT NULL AND read_after IS NULL;
      IF n <> 3000 THEN RAISE EXCEPTION '% deals are marked, not 3000', n; END IF;
      -- what autovacuum does between two pages of a real import, and cannot do inside this one transaction
      ANALYZE deal_activities; ANALYZE contact_activities; ANALYZE company_activities; ANALYZE crm_timeline_items; ANALYZE deal_note_readings;
    ELSE   -- as if every page came at another time: each deal is marked anew
      UPDATE deal_note_readings SET dirty_at = now() - interval '1 hour' WHERE organization_id = 'ns-a';
    END IF;
  END LOOP;
  SELECT percentile_cont(0.5) WITHIN GROUP (ORDER BY t.ms) FILTER (WHERE NOT marked), percentile_cont(0.5) WITHIN GROUP (ORDER BY t.ms) FILTER (WHERE marked)
    INTO off_ms, on_ms FROM pg_temp.took t;
  RAISE NOTICE 'a page of 500 notes: without marks % ms, with marks % ms: % percent more', round(off_ms), round(on_ms), round(100 * (on_ms / off_ms - 1), 1);
  IF on_ms > off_ms * 1.10 THEN RAISE EXCEPTION 'the marks cost more than a tenth: % to % ms', round(off_ms), round(on_ms); END IF;
END $$;
ROLLBACK;
\echo 'crm-deal-notes-reading-scale: ok'
