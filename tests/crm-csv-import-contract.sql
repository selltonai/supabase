\set ON_ERROR_STOP on

-- 485 (CRM I-12): the deal rows of a CSV import and the undo. Run with tests/run-crm-csv-import-contract.sh.
-- Everything rolls back. A disposable database only.
BEGIN;
SET LOCAL TIME ZONE 'UTC';

INSERT INTO public.organization (id, name) VALUES ('org_imp_a', 'Import A'), ('org_imp_b', 'Import B');
INSERT INTO public."user" (id) VALUES ('user_imp_a'), ('user_imp_b'), ('user_imp_other');
INSERT INTO public.user_organizations (user_id, organization_id) VALUES
  ('user_imp_a', 'org_imp_a'), ('user_imp_b', 'org_imp_a'), ('user_imp_other', 'org_imp_b');

DO $$
DECLARE
  a TEXT := 'org_imp_a';
  conn UUID; run UUID; imp UUID; imp_b UUID;
  p_default UUID; p_up UUID; s_neg UUID; s_up_lead UUID;
  co1 UUID; co2 UUID; co_b UUID; ct1 UUID; ct2 UUID;
  lab UUID; off UUID; lost_reason UUID;
  r RECORD; n INTEGER; v JSONB; d1 UUID; d_won UUID; d_lost UUID;
  hint TEXT;
BEGIN
  SELECT id INTO conn FROM public.crm_ensure_csv_connection(a);
  INSERT INTO public.crm_sync_runs (organization_id, connection_id, mode, objects)
  VALUES (a, conn, 'first_import', ARRAY['company', 'person', 'deal']) RETURNING id INTO run;
  INSERT INTO public.crm_imports (organization_id, kind, object, status, run_id, created_by, options)
  VALUES (a, 'import', 'deal', 'running', run, 'user_imp_a', '{}'::JSONB) RETURNING id INTO imp;

  p_default := public.ensure_crm_default_pipeline(a);
  SELECT id INTO s_neg FROM public.pipeline_stages WHERE pipeline_id = p_default AND meaning = 'negotiation' LIMIT 1;
  INSERT INTO public.pipelines (organization_id, name, kind) VALUES (a, 'Upsell', 'upsell') RETURNING id INTO p_up;
  INSERT INTO public.pipeline_stages (organization_id, pipeline_id, name, meaning, position, probability)
  VALUES (a, p_up, 'New', 'lead', 0, 10) RETURNING id INTO s_up_lead;

  INSERT INTO public.companies (organization_id, name) VALUES (a, 'Acme Import') RETURNING id INTO co1;
  INSERT INTO public.companies (organization_id, name) VALUES (a, 'Beta Import') RETURNING id INTO co2;
  INSERT INTO public.companies (organization_id, name) VALUES ('org_imp_b', 'Other Co') RETURNING id INTO co_b;
  INSERT INTO public.contacts (organization_id, name, email) VALUES (a, 'Ann Acme', 'ann@example.com') RETURNING id INTO ct1;
  INSERT INTO public.contacts (organization_id, name, email) VALUES (a, 'Bo Acme', 'bo@example.com') RETURNING id INTO ct2;
  INSERT INTO public.company_contacts (organization_id, company_id, contact_id) VALUES (a, co1, ct1), (a, co1, ct2);
  INSERT INTO public.deal_labels (organization_id, name) VALUES (a, 'Hot') RETURNING id INTO lab;
  INSERT INTO public.offers (organization_id, name, price, currency) VALUES (a, 'Seat', 15, 'USD') RETURNING id INTO off;
  INSERT INTO public.close_reasons (organization_id, outcome, code, label) VALUES (a, 'lost', 'price_import', 'Price')
  RETURNING id INTO lost_reason;

  -- 1. one page: created, second open deal in the same pipeline skipped, an open deal in another pipeline created,
  --    won and lost created, and every refusal listed
  CREATE TEMP TABLE out ON COMMIT DROP AS
  SELECT * FROM public.crm_import_deals(a, imp, JSONB_BUILD_ARRAY(
    JSONB_BUILD_OBJECT('key', 'r1', 'company_id', co1, 'contact_ids', JSONB_BUILD_ARRAY(ct2, ct1), 'name', 'Acme renewal',
      'pipeline_stage_id', s_neg, 'amount', '1200.50', 'currency', 'eur', 'owner_user_id', 'user_imp_b',
      'label_ids', JSONB_BUILD_ARRAY(lab), 'lines', JSONB_BUILD_ARRAY(JSONB_BUILD_OBJECT('offer_id', off, 'quantity', '3')),
      'note', 'Met at the fair', 'expected_close_date', '2027-01-31'),
    JSONB_BUILD_OBJECT('key', 'r2', 'company_id', co1, 'name', 'Acme second open'),
    JSONB_BUILD_OBJECT('key', 'r3', 'company_id', co1, 'pipeline_id', p_up, 'pipeline_stage_id', s_up_lead,
      'owner_user_id', 'user_imp_other'),
    JSONB_BUILD_OBJECT('key', 'r4', 'company_id', co1, 'status', 'won', 'amount', '500', 'closed_at', '2026-06-01T00:00:00Z'),
    JSONB_BUILD_OBJECT('key', 'r5', 'company_id', co2, 'status', 'lost', 'close_reason_id', lost_reason,
      'close_reason_text', 'Too dear', 'close_competitor', 'Rival'),
    JSONB_BUILD_OBJECT('key', 'r6', 'company_id', co_b),
    JSONB_BUILD_OBJECT('key', 'r7', 'company_id', co2, 'pipeline_stage_id', s_up_lead),
    JSONB_BUILD_OBJECT('key', 'r8', 'company_id', co2, 'currency', 'EURO'),
    JSONB_BUILD_OBJECT('key', 'r9', 'company_id', co2, 'amount', '-4'),
    JSONB_BUILD_OBJECT('key', 'r10', 'company_id', co2, 'status', 'maybe')
  ));

  SELECT deal_id INTO d1 FROM out WHERE key = 'r1' AND created;
  IF d1 IS NULL THEN RAISE EXCEPTION 'r1 not created: %', (SELECT skip_reason FROM out WHERE key = 'r1'); END IF;
  IF (SELECT skip_reason FROM out WHERE key = 'r2') <> 'open_deal_in_pipeline'
     OR (SELECT existing_deal_id FROM out WHERE key = 'r2') IS DISTINCT FROM d1 THEN
    RAISE EXCEPTION 'second open deal in the pipeline not skipped with the deal named';
  END IF;
  IF NOT (SELECT created FROM out WHERE key = 'r3') THEN RAISE EXCEPTION 'open deal in another pipeline refused'; END IF;
  SELECT deal_id INTO d_won FROM out WHERE key = 'r4' AND created;
  SELECT deal_id INTO d_lost FROM out WHERE key = 'r5' AND created;
  IF d_won IS NULL OR d_lost IS NULL THEN RAISE EXCEPTION 'closed deals not created'; END IF;
  FOR r IN SELECT * FROM (VALUES ('r6', 'company_not_found'), ('r7', 'stage_not_in_pipeline'), ('r8', 'bad_currency'),
                                 ('r9', 'bad_amount'), ('r10', 'bad_status')) AS t(k, why) LOOP
    IF (SELECT skip_reason FROM out WHERE key = r.k) IS DISTINCT FROM r.why THEN
      RAISE EXCEPTION '% expected %, got %', r.k, r.why, (SELECT skip_reason FROM out WHERE key = r.k);
    END IF;
  END LOOP;

  -- the created deal: quiet, its stage, owner, people, label, line, note
  SELECT * INTO r FROM public.deals WHERE id = d1;
  IF r.source_kind <> 'import' OR r.nurture_enabled OR r.stage <> 'NEGOTIATION' OR r.pipeline_id <> p_default
     OR r.pipeline_stage_id <> s_neg OR r.currency <> 'EUR' OR r.amount IS NULL OR r.owner_user_id <> 'user_imp_b'
     OR r.primary_contact_id <> ct2 OR r.expected_close_date <> DATE '2027-01-31' THEN
    RAISE EXCEPTION 'r1 deal fields wrong: % % % % % %', r.source_kind, r.nurture_enabled, r.stage, r.currency,
      r.owner_user_id, r.primary_contact_id;
  END IF;
  IF (SELECT COUNT(*) FROM public.deal_people WHERE deal_id = d1 AND added_by = 'import') <> 2 THEN
    RAISE EXCEPTION 'deal people not imported';
  END IF;
  IF NOT EXISTS (SELECT 1 FROM public.deal_label_links WHERE deal_id = d1 AND label_id = lab) THEN
    RAISE EXCEPTION 'label not linked';
  END IF;
  IF NOT EXISTS (SELECT 1 FROM public.deal_lines WHERE deal_id = d1 AND offer_id = off AND quantity = 3 AND unit_price = 15) THEN
    RAISE EXCEPTION 'line not imported';
  END IF;
  IF NOT EXISTS (SELECT 1 FROM public.deal_activities WHERE deal_id = d1 AND activity_type = 'note'
                   AND metadata->>'content' = 'Met at the fair' AND NOT bumps_last_activity) THEN
    RAISE EXCEPTION 'note not imported';
  END IF;
  -- an owner who is not a member falls back to the importing user
  IF (SELECT owner_user_id FROM public.deals WHERE id = (SELECT deal_id FROM out WHERE key = 'r3')) <> 'user_imp_a' THEN
    RAISE EXCEPTION 'non-member owner did not fall back to the importer';
  END IF;
  SELECT * INTO r FROM public.deals WHERE id = d_won;
  IF r.stage <> 'WON' OR r.closed_at <> TIMESTAMPTZ '2026-06-01 00:00:00+00' OR r.closed_by <> 'import' THEN
    RAISE EXCEPTION 'won deal wrong: % % %', r.stage, r.closed_at, r.closed_by;
  END IF;
  SELECT * INTO r FROM public.deals WHERE id = d_lost;
  IF r.stage <> 'LOST' OR r.close_reason_id <> lost_reason OR r.close_reason_code <> 'price_import'
     OR r.close_reason_text <> 'Too dear' OR r.close_competitor <> 'Rival' THEN
    RAISE EXCEPTION 'lost deal close fields wrong';
  END IF;

  -- 2. follow-ups only when the import asks
  UPDATE public.crm_imports SET options = '{"start_follow_ups": true}' WHERE id = imp;
  SELECT * INTO r FROM public.crm_import_deals(a, imp, JSONB_BUILD_ARRAY(
    JSONB_BUILD_OBJECT('key', 'f1', 'company_id', co2)));
  IF NOT r.created OR NOT (SELECT nurture_enabled FROM public.deals WHERE id = r.deal_id) THEN
    RAISE EXCEPTION 'start_follow_ups not honoured';
  END IF;

  -- 3. the other workspace never reaches this import; an import that is not running takes no rows
  BEGIN
    PERFORM public.crm_import_deals('org_imp_b', imp, '[]'::JSONB);
    RAISE EXCEPTION 'another workspace used the import';
  EXCEPTION WHEN no_data_found THEN NULL;
  END;
  INSERT INTO public.crm_imports (organization_id, kind, object, status) VALUES ('org_imp_b', 'import', 'deal', 'done')
  RETURNING id INTO imp_b;
  BEGIN
    PERFORM public.crm_import_deals('org_imp_b', imp_b, '[]'::JSONB);
    RAISE EXCEPTION 'a finished import took rows';
  EXCEPTION WHEN invalid_parameter_value THEN NULL;
  END;
END $$;

-- 4. Undo -----------------------------------------------------------------------------------------------------------
DO $$
DECLARE
  a TEXT := 'org_imp_a';
  conn UUID; run UUID; imp UUID; t0 TIMESTAMPTZ := NOW() - INTERVAL '1 hour';
  c_new UUID; c_kept UUID; c_old UUID; p_new UUID; p_touched UUID; p_play UUID; d_new UUID; d_touched UUID;
  camp UUID; v JSONB; calls INTEGER := 0; st TEXT;
BEGIN
  SELECT id INTO conn FROM public.crm_ensure_csv_connection(a);
  INSERT INTO public.crm_sync_runs (organization_id, connection_id, mode, objects, status, finished_at)
  VALUES (a, conn, 'first_import', ARRAY['company', 'person', 'deal'], 'done', t0) RETURNING id INTO run;
  INSERT INTO public.crm_imports (organization_id, kind, object, status, run_id, finished_at, undo_until)
  VALUES (a, 'import', 'deal', 'done', run, t0, NOW() + INTERVAL '7 days') RETURNING id INTO imp;

  -- what the import made (updated_at at or before the import's end) and what was touched after it
  INSERT INTO public.companies (organization_id, name, updated_at) VALUES (a, 'Undo New', t0) RETURNING id INTO c_new;
  INSERT INTO public.companies (organization_id, name, updated_at) VALUES (a, 'Undo Kept', t0) RETURNING id INTO c_kept;
  INSERT INTO public.companies (organization_id, name, updated_at) VALUES (a, 'Undo Older', t0) RETURNING id INTO c_old;
  INSERT INTO public.contacts (organization_id, name, updated_at) VALUES (a, 'P new', t0) RETURNING id INTO p_new;
  INSERT INTO public.contacts (organization_id, name, updated_at) VALUES (a, 'P touched', NOW()) RETURNING id INTO p_touched;
  INSERT INTO public.contacts (organization_id, name, updated_at) VALUES (a, 'P play', t0) RETURNING id INTO p_play;
  INSERT INTO public.company_contacts (organization_id, company_id, contact_id) VALUES (a, c_new, p_new), (a, c_kept, p_touched);
  INSERT INTO public.campaigns (organization_id, name) VALUES (a, 'A play') RETURNING id INTO camp;
  INSERT INTO public.campaign_contacts (campaign_id, contact_id, organization_id) VALUES (camp, p_play, a);
  INSERT INTO public.deals (organization_id, company_id, name, stage, source_kind) VALUES (a, c_new, 'D new', 'LEAD', 'import')
  RETURNING id INTO d_new;
  INSERT INTO public.deals (organization_id, company_id, name, stage, source_kind) VALUES (a, c_old, 'D touched', 'LEAD', 'import')
  RETURNING id INTO d_touched;
  -- test setup only (rolled back): 349's update trigger stamps now(), so it is off while the import's time is set
  ALTER TABLE public.deals DISABLE TRIGGER trg_prepare_crm_deal_update;
  UPDATE public.deals SET updated_at = t0 WHERE id = d_new;
  ALTER TABLE public.deals ENABLE TRIGGER trg_prepare_crm_deal_update;   -- the touched deal keeps updated_at = now()

  INSERT INTO public.crm_external_ids (organization_id, connection_id, object, sellton_id, remote_id, created_run_id) VALUES
    (a, conn, 'company', c_new, 'n:undo new', run), (a, conn, 'company', c_kept, 'n:undo kept', run),
    (a, conn, 'company', c_old, 'n:undo older', run),
    (a, conn, 'person', p_new, 'e:pnew', run), (a, conn, 'person', p_touched, 'e:ptouched', run),
    (a, conn, 'person', p_play, 'e:pplay', run),
    (a, conn, 'deal', d_new, 'imp:1', run), (a, conn, 'deal', d_touched, 'imp:2', run);

  -- the other workspace cannot undo it; a running import cannot be undone
  BEGIN
    PERFORM public.crm_undo_import('org_imp_b', imp, 10);
    RAISE EXCEPTION 'another workspace undid the import';
  EXCEPTION WHEN no_data_found THEN NULL;
  END;

  LOOP
    v := public.crm_undo_import(a, imp, 2);
    calls := calls + 1;
    EXIT WHEN (v->>'done')::BOOLEAN OR calls > 10;
  END LOOP;
  IF calls < 3 THEN RAISE EXCEPTION 'the limit was not honoured (% calls)', calls; END IF;

  IF EXISTS (SELECT 1 FROM public.deals WHERE id = d_new) OR EXISTS (SELECT 1 FROM public.contacts WHERE id = p_new)
     OR EXISTS (SELECT 1 FROM public.companies WHERE id = c_new) THEN
    RAISE EXCEPTION 'untouched records of the import not deleted';
  END IF;
  IF NOT EXISTS (SELECT 1 FROM public.deals WHERE id = d_touched) OR NOT EXISTS (SELECT 1 FROM public.companies WHERE id = c_old)
     OR NOT EXISTS (SELECT 1 FROM public.contacts WHERE id = p_touched) OR NOT EXISTS (SELECT 1 FROM public.companies WHERE id = c_kept)
     OR NOT EXISTS (SELECT 1 FROM public.contacts WHERE id = p_play) THEN
    RAISE EXCEPTION 'a touched or used record was deleted';
  END IF;
  IF EXISTS (SELECT 1 FROM public.crm_external_ids WHERE created_run_id = run) THEN
    RAISE EXCEPTION 'undo marks left';
  END IF;
  IF EXISTS (SELECT 1 FROM public.crm_external_ids WHERE remote_id IN ('n:undo new', 'e:pnew', 'imp:1')) THEN
    RAISE EXCEPTION 'links of deleted records left';
  END IF;
  SELECT status INTO st FROM public.crm_imports WHERE id = imp;
  IF st <> 'undone' OR (SELECT counts->'undo' FROM public.crm_imports WHERE id = imp)
       <> '{"deals": 1, "contacts": 1, "companies": 1, "kept": 5}'::JSONB THEN
    RAISE EXCEPTION 'undo counts or status wrong: % %', st, (SELECT counts FROM public.crm_imports WHERE id = imp);
  END IF;
  -- a second undo changes nothing
  v := public.crm_undo_import(a, imp, 10);
  IF (v->>'deals')::INTEGER <> 0 OR NOT (v->>'done')::BOOLEAN THEN RAISE EXCEPTION 'second undo did something'; END IF;

  -- the window and the state
  UPDATE public.crm_imports SET status = 'done', undone_at = NULL, undo_until = NOW() - INTERVAL '1 minute' WHERE id = imp;
  BEGIN
    PERFORM public.crm_undo_import(a, imp, 10);
    RAISE EXCEPTION 'undo after the window';
  EXCEPTION WHEN invalid_parameter_value THEN NULL;
  END;
  UPDATE public.crm_imports SET status = 'running', undo_until = NOW() + INTERVAL '1 day' WHERE id = imp;
  BEGIN
    PERFORM public.crm_undo_import(a, imp, 10);
    RAISE EXCEPTION 'undo of a running import';
  EXCEPTION WHEN invalid_parameter_value THEN NULL;
  END;
END $$;

-- 5. service role only
DO $$
BEGIN
  IF has_function_privilege('authenticated', 'public.crm_import_deals(text, uuid, jsonb)', 'EXECUTE')
     OR has_function_privilege('anon', 'public.crm_undo_import(text, uuid, integer)', 'EXECUTE') THEN
    RAISE EXCEPTION '485 functions open to a client role';
  END IF;
END $$;

ROLLBACK;
SELECT '485 CSV import contract: PASS' AS result;
