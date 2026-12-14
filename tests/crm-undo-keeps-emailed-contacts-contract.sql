\set ON_ERROR_STOP on

-- 553 (D1-28, GAP-1062): an import's undo keeps a person somebody was emailed from, and so the sent rows the cascade
-- from contacts would delete. Run with tests/run-crm-undo-keeps-emailed-contacts-contract.sh. Everything rolls back.
-- A disposable database only.
BEGIN;
SET LOCAL TIME ZONE 'UTC';

INSERT INTO public.organization (id, name) VALUES ('org_d128_a', 'D1-28 A');
INSERT INTO public."user" (id) VALUES ('user_d128_a');
INSERT INTO public.user_organizations (user_id, organization_id) VALUES ('user_d128_a', 'org_d128_a');

-- An imported person (and its company and deal, as section 5 of crm-import-undo-contract.sql builds them), then what
-- happened to it since, then the undo. Answers the undo's counts, what stays (deal/contact/company) and the sent rows left.
CREATE FUNCTION pg_temp.undo_after(p_what TEXT) RETURNS JSONB LANGUAGE plpgsql AS $$
DECLARE a TEXT := 'org_d128_a'; conn UUID; run UUID; imp UUID; co UUID; ct UUID; d UUID; play UUID; other UUID; t0 TIMESTAMPTZ := now() - interval '1 hour'; v JSONB;
BEGIN
  SELECT id INTO conn FROM public.crm_ensure_csv_connection(a);
  INSERT INTO public.crm_sync_runs (organization_id, connection_id, mode, objects) VALUES (a, conn, 'first_import', ARRAY['deal']) RETURNING id INTO run;
  INSERT INTO public.crm_imports (organization_id, kind, object, status, run_id, file_path, finished_at, undo_until)
  VALUES (a, 'import', 'deal', 'done', run, 'f.csv', now() - interval '30 minutes', now() + interval '1 day') RETURNING id INTO imp;
  INSERT INTO public.companies (organization_id, name) VALUES (a, 'E ' || p_what) RETURNING id INTO co;
  INSERT INTO public.contacts (organization_id, name, email) VALUES (a, 'E ' || p_what, md5(p_what) || '@x.test') RETURNING id INTO ct;
  INSERT INTO public.company_contacts (organization_id, company_id, contact_id) VALUES (a, co, ct);
  INSERT INTO public.deals (organization_id, company_id, primary_contact_id, name, stage, creation_source, source_kind, pipeline_id)
  VALUES (a, co, ct, 'E ' || p_what, 'LEAD', 'manual', 'import', public.ensure_crm_default_pipeline(a)) RETURNING id INTO d;
  INSERT INTO public.crm_external_ids (organization_id, connection_id, object, sellton_id, remote_id, created_run_id, created_at)
  VALUES (a, conn, 'company', co, 'n:' || co, run, t0), (a, conn, 'person', ct, 'n:' || ct, run, t0), (a, conn, 'deal', d, imp || ':1', run, t0);
  INSERT INTO public.campaigns (organization_id, user_id, name) VALUES (a, 'user_d128_a', 'Play ' || p_what) RETURNING id INTO play;
  CASE p_what
    WHEN 'the engine emailed the person' THEN
      -- as the engine's send log writes it (core/db.py, record): the web's contact, no campaign_contacts row
      INSERT INTO public.campaign_emails (campaign_id, contact_id, organization_id, status, subject, sent_at, metadata)
      VALUES (play, ct, a, 'sent', 'Intro', now() - interval '10 minutes', '{"mobile": {"replies": []}}');
    WHEN 'a reply came back' THEN
      INSERT INTO public.campaign_emails (campaign_id, contact_id, organization_id, status, subject, sent_at, metadata)
      VALUES (play, ct, a, 'sent', 'Intro', now() - interval '10 minutes', '{"mobile": {"replies": [{"kind": "positive"}]}}'),
             (play, ct, a, 'sent', 'Follow-up', now() - interval '5 minutes', '{"mobile": {"replies": []}}');
    WHEN 'another person was emailed' THEN
      INSERT INTO public.contacts (organization_id, name, email) VALUES (a, 'Other', 'other@x.test') RETURNING id INTO other;
      INSERT INTO public.campaign_emails (campaign_id, contact_id, organization_id, status, sent_at) VALUES (play, other, a, 'sent', now());
    ELSE NULL;
  END CASE;
  -- nothing moved the rows since the import (the send log's insert does not touch contacts.updated_at)
  PERFORM set_config('session_replication_role', 'replica', true);
  UPDATE public.deals SET updated_at = t0 WHERE id = d; UPDATE public.contacts SET updated_at = t0 WHERE id = ct; UPDATE public.companies SET updated_at = t0 WHERE id = co;
  PERFORM set_config('session_replication_role', 'origin', true);
  v := public.crm_undo_import(a, imp, 2000);
  RETURN v || jsonb_build_object(
    'stay', (SELECT count(*) FROM public.deals WHERE id = d) || '/' || (SELECT count(*) FROM public.contacts WHERE id = ct) || '/'
            || (SELECT count(*) FROM public.companies WHERE id = co),
    'sent', (SELECT count(*) FROM public.campaign_emails WHERE contact_id = ct));
END;
$$;

DO $$
DECLARE w RECORD; v JSONB;
BEGIN
  FOR w IN SELECT * FROM (VALUES
      -- nothing used the person: the undo takes all three, as before 553
      ('nothing', '0/0/0', 0, 0),
      -- the case of GAP-1062: kept, with its company (company_contacts) and its sent row
      ('the engine emailed the person', '0/1/1', 2, 1),
      ('a reply came back', '0/1/1', 2, 2),
      -- an email to somebody else keeps nobody of this import
      ('another person was emailed', '0/0/0', 0, 0)) AS x(what, stay, kept, sent) LOOP
    v := pg_temp.undo_after(w.what);
    IF v->>'stay' <> w.stay OR (v->>'kept')::int <> w.kept OR (v->>'sent')::int <> w.sent OR NOT (v->>'done')::boolean THEN
      RAISE EXCEPTION '%: %', w.what, v;
    END IF;
  END LOOP;
  -- the other person's sent row is untouched by the undo
  IF (SELECT count(*) FROM public.campaign_emails ce JOIN public.contacts c ON c.id = ce.contact_id WHERE c.email = 'other@x.test') <> 1 THEN
    RAISE EXCEPTION 'another person''s sent row went';
  END IF;
END;
$$;

-- What 553 leaves as it was: the signature, SECURITY DEFINER, the search_path and no EXECUTE for the app's roles
DO $$
DECLARE p RECORD;
BEGIN
  SELECT prosecdef, proconfig, proacl::text AS acl INTO p FROM pg_proc WHERE oid = 'public.crm_undo_delete(public.crm_imports, text, uuid[])'::regprocedure;
  IF NOT p.prosecdef OR NOT ('search_path=public, pg_temp' = ANY (p.proconfig)) THEN RAISE EXCEPTION 'crm_undo_delete lost its definer or path: %', p; END IF;
  IF has_function_privilege('anon', 'public.crm_undo_delete(public.crm_imports, text, uuid[])', 'EXECUTE')
     OR has_function_privilege('authenticated', 'public.crm_undo_delete(public.crm_imports, text, uuid[])', 'EXECUTE') THEN
    RAISE EXCEPTION 'crm_undo_delete is callable by the app roles: %', p.acl;
  END IF;
END;
$$;

ROLLBACK;
\echo 'D1-28 undo keeps emailed contacts (553): passed'
