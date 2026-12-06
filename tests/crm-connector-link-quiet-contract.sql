-- Disposable database or stage inside this transaction only, after 349, 350, 472 (DB: the quiet switch) and 480 to 483.
-- With DB's 472, crm_link_company_contacts opens no deal for a person who already has a pipeline stage (DB review of
-- #119, finding 1; C44); a plain insert into company_contacts afterwards still projects (the switch was put back).
BEGIN;
INSERT INTO organization(id) VALUES ('rev-a');
DO $$
DECLARE v_old uuid; v_new uuid; v_new2 uuid; v_ct uuid; v_ct2 uuid; v jsonb; n int;
BEGIN
  INSERT INTO companies (organization_id, name) VALUES ('rev-a', 'Old Co') RETURNING id INTO v_old;
  INSERT INTO contacts (organization_id, name, email, pipeline_stage) VALUES ('rev-a', 'Lena Lead', 'lena@example.com', 'LEAD') RETURNING id INTO v_ct;
  INSERT INTO company_contacts (organization_id, company_id, contact_id, created_at) VALUES ('rev-a', v_old, v_ct, now() - interval '1 day');
  SELECT id INTO v_new FROM crm_insert_companies('rev-a', '[{"key":"k1","name":"New Co CSV","website":"newco.example.com"}]');
  v := crm_link_company_contacts('rev-a', jsonb_build_array(jsonb_build_object('company_id', v_new, 'contact_id', v_ct)));
  IF (v->>'linked')::int <> 1 THEN RAISE EXCEPTION 'not linked'; END IF;
  SELECT count(*) INTO n FROM deals WHERE organization_id = 'rev-a' AND company_id = v_new;
  IF n <> 0 THEN RAISE EXCEPTION 'the import link opened % deal(s)', n; END IF;
  -- outside the function the projection still runs (the switch was put back): a fresh LEAD person linked by hand
  -- (a fresh person, so the newest-link order of 350 has no tie with the import link of the same transaction)
  INSERT INTO companies (organization_id, name) VALUES ('rev-a', 'Hand Co') RETURNING id INTO v_new2;
  INSERT INTO contacts (organization_id, name, email, pipeline_stage) VALUES ('rev-a', 'Hal Hand', 'hal@example.com', 'LEAD') RETURNING id INTO v_ct2;
  INSERT INTO company_contacts (organization_id, company_id, contact_id) VALUES ('rev-a', v_new2, v_ct2);
  SELECT count(*) INTO n FROM deals WHERE organization_id = 'rev-a' AND company_id = v_new2;
  RAISE NOTICE 'LANE I: deals on a company linked by hand after the import link: % (the projection is back on)', n;
  IF n < 1 THEN RAISE EXCEPTION 'the switch was not put back: a hand link opened no deal'; END IF;
END $$;
ROLLBACK;
