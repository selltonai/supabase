\set ON_ERROR_STOP on

-- 519: the same file imported more than once, and the undo of one of them. Run with
-- tests/run-crm-import-undo-same-file-contract.sh. Everything rolls back. A disposable database only.
BEGIN;
SET LOCAL TIME ZONE 'UTC';

INSERT INTO public.organization (id, name) VALUES ('org_same', 'Same file');
INSERT INTO public."user" (id) VALUES ('user_same');
INSERT INTO public.user_organizations (user_id, organization_id) VALUES ('user_same', 'org_same');

CREATE FUNCTION pg_temp.sha(p TEXT) RETURNS TEXT LANGUAGE sql AS $$ SELECT md5(p) || md5(p || 'x') $$;

-- One import as the job does it: companies and people by their keys (made by the first that brings them, known to the next), then
-- the deals through crm_import_deals. Won rows with a day, one open row, one won row without a day.
CREATE FUNCTION pg_temp.bring(p_file TEXT, p_names TEXT[], p_own TEXT DEFAULT NULL) RETURNS UUID LANGUAGE plpgsql AS $$
DECLARE
  a TEXT := 'org_same'; conn UUID; run UUID; imp UUID; co UUID; ct UUID; n INTEGER := 0; rows JSONB := '[]'; nm TEXT; t0 TIMESTAMPTZ := now() - interval '1 hour';
BEGIN
  SELECT id INTO conn FROM public.crm_ensure_csv_connection(a);
  INSERT INTO public.crm_sync_runs (organization_id, connection_id, mode, objects) VALUES (a, conn, 'first_import', ARRAY['company', 'person', 'deal']) RETURNING id INTO run;
  INSERT INTO public.crm_imports (organization_id, kind, object, status, run_id, file_path, file_sha256, created_by)
  VALUES (a, 'import', 'deal', 'running', run, 'f.csv', CASE WHEN p_file = '?' THEN NULL ELSE pg_temp.sha(p_file) END, 'user_same') RETURNING id INTO imp;
  FOREACH nm IN ARRAY p_names LOOP
    n := n + 1;
    SELECT e.sellton_id INTO co FROM public.crm_external_ids e WHERE e.connection_id = conn AND e.object = 'company' AND e.remote_id = 'n:' || split_part(nm, '/', 1);
    IF co IS NULL THEN
      INSERT INTO public.companies (organization_id, name) VALUES (a, split_part(nm, '/', 1)) RETURNING id INTO co;
      INSERT INTO public.crm_external_ids (organization_id, connection_id, object, sellton_id, remote_id, created_run_id) VALUES (a, conn, 'company', co, 'n:' || split_part(nm, '/', 1), run);
    END IF;
    SELECT e.sellton_id INTO ct FROM public.crm_external_ids e WHERE e.connection_id = conn AND e.object = 'person' AND e.remote_id = 'e:' || split_part(nm, '/', 1);
    IF ct IS NULL THEN
      INSERT INTO public.contacts (organization_id, name) VALUES (a, split_part(nm, '/', 1)) RETURNING id INTO ct;
      INSERT INTO public.crm_external_ids (organization_id, connection_id, object, sellton_id, remote_id, created_run_id) VALUES (a, conn, 'person', ct, 'e:' || split_part(nm, '/', 1), run);
      INSERT INTO public.company_contacts (organization_id, company_id, contact_id) VALUES (a, co, ct);
    END IF;
    INSERT INTO public.crm_sync_records (organization_id, connection_id, run_id, object, remote_id, payload, raw_hash)
    VALUES (a, conn, run, 'company', 'n:' || split_part(nm, '/', 1), '{}', 'h' || n), (a, conn, run, 'person', 'e:' || split_part(nm, '/', 1), '{}', 'h' || n);
    rows := rows || jsonb_build_array(jsonb_build_object('key', imp || ':' || n, 'row', n, 'company_id', co, 'contact_ids', jsonb_build_array(ct), 'person_named', true,
      'status', CASE WHEN nm LIKE '%/open' THEN 'open' ELSE 'won' END, 'name', 'Deal ' || nm, 'amount', '10', 'currency', 'EUR',
      'closed_at', CASE WHEN nm LIKE '%/open' OR nm LIKE '%/undated' THEN NULL ELSE '2026-01-15' END, 'own_id', p_own));
  END LOOP;
  PERFORM public.crm_import_deals(a, imp, rows);
  UPDATE public.crm_imports SET status = 'done', finished_at = now() - interval '30 minutes', undo_until = now() + interval '1 day' WHERE id = imp;
  -- the clocks are set by hand, no trigger moves them
  PERFORM set_config('session_replication_role', 'replica', true);
  UPDATE public.deals SET updated_at = t0 WHERE organization_id = a; UPDATE public.companies SET updated_at = t0 WHERE organization_id = a; UPDATE public.contacts SET updated_at = t0 WHERE organization_id = a;
  PERFORM set_config('session_replication_role', 'origin', true);
  RETURN imp;
END;
$$;
CREATE FUNCTION pg_temp.have() RETURNS TEXT LANGUAGE sql AS $$
  SELECT (SELECT count(*) FROM public.deals WHERE organization_id = 'org_same') || '/' || (SELECT count(*) FROM public.contacts WHERE organization_id = 'org_same') || '/'
      || (SELECT count(*) FROM public.companies WHERE organization_id = 'org_same') || '/' || (SELECT count(*) FROM public.crm_external_ids WHERE organization_id = 'org_same')
$$;
CREATE FUNCTION pg_temp.undo(p_import UUID) RETURNS JSONB LANGUAGE plpgsql AS $$
DECLARE v JSONB; n INTEGER := 0; r public.crm_imports;
BEGIN
  LOOP v := public.crm_undo_import('org_same', p_import, 2000); n := n + 1; EXIT WHEN (v->>'done')::boolean OR n > 20; END LOOP;
  SELECT * INTO r FROM public.crm_imports WHERE id = p_import;
  RETURN (r.counts->'undo') || jsonb_build_object('status', r.status);
END;
$$;
CREATE FUNCTION pg_temp.want(p_got TEXT, p_want TEXT, p_what TEXT) RETURNS VOID LANGUAGE plpgsql AS $$
BEGIN IF p_got IS DISTINCT FROM p_want THEN RAISE EXCEPTION '%: % (wanted %)', p_what, p_got, p_want; END IF; END $$;

DO $$
DECLARE
  f TEXT[] := ARRAY['A/won', 'B/won', 'C/open', 'D/undated']; i1 UUID; i2 UUID; i3 UUID; v JSONB; ord INTEGER[]; imps UUID[]; k INTEGER; nm INTEGER;
BEGIN
  -- the same bytes twice, the first undone first
  i1 := pg_temp.bring('one', f); i2 := pg_temp.bring('one', f);
  PERFORM pg_temp.want(pg_temp.have(), '4/4/4/12', 'twice: nothing made twice');
  v := pg_temp.undo(i1);
  PERFORM pg_temp.want((v - 'status')::text, '{"kept": 0, "deals": 4, "contacts": 4, "companies": 4}', 'the first undone first');
  PERFORM pg_temp.want(pg_temp.have(), '0/0/0/0', 'and all of it is gone');
  v := pg_temp.undo(i2);
  PERFORM pg_temp.want(v::text, '{"kept": 0, "deals": 0, "status": "undone", "contacts": 0, "companies": 0}', 'the second then has nothing, and ends');
  -- the file again makes it again
  i3 := pg_temp.bring('one', f);
  PERFORM pg_temp.want(pg_temp.have(), '4/4/4/12', 'after both were undone');
  PERFORM pg_temp.undo(i3);

  -- the second undone first
  i1 := pg_temp.bring('two', f); i2 := pg_temp.bring('two', f);
  v := pg_temp.undo(i2);
  PERFORM pg_temp.want((v - 'status')::text || pg_temp.have(), '{"kept": 0, "deals": 0, "contacts": 0, "companies": 0}4/4/4/12', 'the second undone first takes nothing of the first');
  v := pg_temp.undo(i1);
  PERFORM pg_temp.want((v - 'status')::text || pg_temp.have(), '{"kept": 0, "deals": 4, "contacts": 4, "companies": 4}0/0/0/0', 'then the first');

  -- the same bytes three times, in every order
  FOR ord IN SELECT * FROM (VALUES (ARRAY[1,2,3]), (ARRAY[1,3,2]), (ARRAY[2,1,3]), (ARRAY[2,3,1]), (ARRAY[3,1,2]), (ARRAY[3,2,1])) AS o(x) LOOP
    imps := ARRAY[pg_temp.bring('three' || ord::text, f), pg_temp.bring('three' || ord::text, f), pg_temp.bring('three' || ord::text, f)];
    PERFORM pg_temp.want(pg_temp.have(), '4/4/4/12', 'three times');
    FOREACH k IN ARRAY ord LOOP
      v := pg_temp.undo(imps[k]);
      PERFORM pg_temp.want(v->>'status' || ' ' || (v->>'kept') || ' ' || (v->>'deals'), 'undone 0 ' || CASE k WHEN 1 THEN '4' ELSE '0' END, 'three times, ' || ord::text || ' at ' || k);
    END LOOP;
    PERFORM pg_temp.want(pg_temp.have(), '0/0/0/0', 'three times, ' || ord::text);
  END LOOP;

  -- another file with the same sales keeps them, and it is said: two won deals with a day; the open and the undated one are no repeats
  i1 := pg_temp.bring('four', f); i2 := pg_temp.bring('five', ARRAY['A/won', 'B/won']);
  v := pg_temp.undo(i1);
  PERFORM pg_temp.want((v - 'status')::text, '{"kept": 6, "deals": 2, "contacts": 2, "companies": 2, "also_imported": 2}', 'another file');
  PERFORM pg_temp.want(pg_temp.have(), '2/2/2/6', 'what stays');
  DELETE FROM public.deals WHERE organization_id = 'org_same'; DELETE FROM public.contacts WHERE organization_id = 'org_same'; DELETE FROM public.companies WHERE organization_id = 'org_same';

  -- the same bytes and another file: the other file keeps its own
  i1 := pg_temp.bring('six', f); i2 := pg_temp.bring('six', f); i3 := pg_temp.bring('seven', ARRAY['A/won']);
  v := pg_temp.undo(i1);
  PERFORM pg_temp.want((v - 'status')::text, '{"kept": 3, "deals": 3, "contacts": 3, "companies": 3, "also_imported": 1}', 'the same bytes and another file');
  DELETE FROM public.deals WHERE organization_id = 'org_same'; DELETE FROM public.contacts WHERE organization_id = 'org_same'; DELETE FROM public.companies WHERE organization_id = 'org_same';

  -- the other file undone first keeps nothing
  i1 := pg_temp.bring('eight', f); i2 := pg_temp.bring('nine', ARRAY['A/won']);
  PERFORM pg_temp.undo(i2);
  v := pg_temp.undo(i1);
  PERFORM pg_temp.want((v - 'status')::text || pg_temp.have(), '{"kept": 0, "deals": 4, "contacts": 4, "companies": 4}0/0/0/0', 'the other file undone first');

  -- bytes that are not known are another file's, on either side
  i1 := pg_temp.bring('ten', ARRAY['A/won']); i2 := pg_temp.bring('?', ARRAY['A/won']);
  v := pg_temp.undo(i1);
  PERFORM pg_temp.want((v - 'status')::text, '{"kept": 3, "deals": 0, "contacts": 0, "companies": 0, "also_imported": 1}', 'bytes not known');
  DELETE FROM public.deals WHERE organization_id = 'org_same'; DELETE FROM public.contacts WHERE organization_id = 'org_same'; DELETE FROM public.companies WHERE organization_id = 'org_same';
  i1 := pg_temp.bring('?', ARRAY['A/won']); i2 := pg_temp.bring('?', ARRAY['A/won']);
  v := pg_temp.undo(i1);
  PERFORM pg_temp.want((v - 'status')::text, '{"kept": 3, "deals": 0, "contacts": 0, "companies": 0, "also_imported": 1}', 'neither known');
  DELETE FROM public.deals WHERE organization_id = 'org_same'; DELETE FROM public.contacts WHERE organization_id = 'org_same'; DELETE FROM public.companies WHERE organization_id = 'org_same';

  -- a company with another import's own link is also in another import; what a person changed is not
  i1 := pg_temp.bring('eleven', f);
  INSERT INTO public.crm_external_ids (organization_id, connection_id, object, sellton_id, remote_id)
  SELECT 'org_same', conn.id, 'company', c.id, 'd:a.example.com' FROM public.companies c, public.crm_ensure_csv_connection('org_same') conn WHERE c.organization_id = 'org_same' AND c.name = 'A';
  PERFORM set_config('session_replication_role', 'replica', true);
  UPDATE public.deals SET updated_at = now() WHERE organization_id = 'org_same' AND name = 'Deal B/won';
  PERFORM set_config('session_replication_role', 'origin', true);
  v := pg_temp.undo(i1);
  PERFORM pg_temp.want((v - 'status')::text, '{"kept": 4, "deals": 3, "contacts": 3, "companies": 2, "also_imported": 1}', 'another import''s link, and an edit');
END;
$$;

DO $$
BEGIN
  IF has_function_privilege('authenticated', 'public.crm_undo_also_imported(public.crm_imports, text, uuid[])', 'EXECUTE')
     OR has_function_privilege('anon', 'public.crm_undo_import(text, uuid, integer)', 'EXECUTE')
     OR NOT has_function_privilege('service_role', 'public.crm_undo_import(text, uuid, integer)', 'EXECUTE') THEN
    RAISE EXCEPTION 'service role only';
  END IF;
END;
$$;
ROLLBACK;
