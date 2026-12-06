\set ON_ERROR_STOP on

-- 538 (CRM deal owner, cut 3 QA rerun S5; plan F2, supabase #181): crm_deal_reconciliation_readiness counts a primary
-- contact mismatch only when the main person is not live on the deal, and its missing-deal count agrees with the
-- projection. A disposable database only; everything rolls back.
BEGIN;
SET LOCAL TIME ZONE 'UTC';

INSERT INTO public.organization (id, name) VALUES ('org_rdy_f2', 'Readiness F2');
INSERT INTO public."user" (id, email) VALUES ('rdy_ada', 'ada@example.com');
INSERT INTO public.user_organizations (user_id, organization_id, role) VALUES ('rdy_ada', 'org_rdy_f2', 'org:admin');
INSERT INTO public.organization_settings (organization_id) VALUES ('org_rdy_f2') ON CONFLICT DO NOTHING;

CREATE FUNCTION pg_temp.is(p_ok BOOLEAN, p_what TEXT) RETURNS VOID LANGUAGE plpgsql AS $$
BEGIN
  IF p_ok IS NOT TRUE THEN RAISE EXCEPTION 'failed: %', p_what; END IF;
END;
$$;
CREATE FUNCTION pg_temp.r(p_key TEXT) RETURNS INT LANGUAGE sql AS $$
  SELECT (public.crm_deal_reconciliation_readiness('org_rdy_f2')->>p_key)::INT
$$;
CREATE TEMP TABLE k (k text PRIMARY KEY, id uuid) ON COMMIT DROP;
CREATE FUNCTION pg_temp.id(p_k TEXT) RETURNS UUID LANGUAGE sql AS $$ SELECT id FROM k WHERE k = p_k $$;

DO $$
DECLARE
  a TEXT := 'org_rdy_f2'; pipe UUID := public.ensure_crm_default_pipeline('org_rdy_f2');
  coT UUID; coO UUID; coR UUID; clara UUID; tom UUID; ola UUID; cea UUID; rita UUID; d_q23 UUID; d_ola UUID; d_real UUID;
BEGIN
  ALTER TABLE public.contacts DISABLE TRIGGER trg_sync_crm_deal_from_contact_stage;
  ALTER TABLE public.company_contacts DISABLE TRIGGER trg_sync_crm_deal_from_company_contact;
  INSERT INTO public.companies (organization_id, name) VALUES (a, 'Q23 Co') RETURNING id INTO coT;
  INSERT INTO public.companies (organization_id, name) VALUES (a, 'Q21e Co') RETURNING id INTO coO;
  INSERT INTO public.companies (organization_id, name) VALUES (a, 'Real Co') RETURNING id INTO coR;
  -- Q23: Clara is the main person (LEAD); Tom, on the deal, is further along (Meeting requested)
  INSERT INTO public.contacts (organization_id, name, pipeline_stage, stage_updated_at) VALUES (a, 'Clara', 'LEAD', now() - interval '3 days') RETURNING id INTO clara;
  INSERT INTO public.contacts (organization_id, name, pipeline_stage, stage_updated_at) VALUES (a, 'Tom', 'APPOINTMENT_REQUESTED', now()) RETURNING id INTO tom;
  -- Q21e: everyone on the deal said no, the deal closed Lost; Ola (LEAD) was never on it
  INSERT INTO public.contacts (organization_id, name, pipeline_stage) VALUES (a, 'Cea', 'NOT_INTERESTED') RETURNING id INTO cea;
  INSERT INTO public.contacts (organization_id, name, pipeline_stage) VALUES (a, 'Ola', 'LEAD') RETURNING id INTO ola;
  -- Real Co: Rita is the main person (LEAD)
  INSERT INTO public.contacts (organization_id, name, pipeline_stage) VALUES (a, 'Rita', 'LEAD') RETURNING id INTO rita;
  INSERT INTO public.company_contacts (organization_id, company_id, contact_id) VALUES
    (a, coT, clara), (a, coT, tom), (a, coO, cea), (a, coO, ola), (a, coR, rita);
  INSERT INTO public.deals (organization_id, company_id, name, stage, owner_user_id, currency, pipeline_id, source_kind, primary_contact_id)
  VALUES (a, coT, 'Q23 deal', 'MEETING_REQUESTED', 'rdy_ada', 'EUR', pipe, 'manual', clara) RETURNING id INTO d_q23;
  INSERT INTO public.deal_people (deal_id, organization_id, contact_id, role, added_by) VALUES (d_q23, a, tom, 'champion', 'user');
  INSERT INTO public.deals (organization_id, company_id, name, stage, owner_user_id, currency, pipeline_id, source_kind,
                            primary_contact_id, closed_at)
  VALUES (a, coO, 'Q21e deal', 'LOST', 'rdy_ada', 'EUR', pipe, 'manual', cea, now()) RETURNING id INTO d_ola;
  INSERT INTO public.deals (organization_id, company_id, name, stage, owner_user_id, currency, pipeline_id, source_kind, primary_contact_id)
  VALUES (a, coR, 'Real deal', 'LEAD', 'rdy_ada', 'EUR', pipe, 'manual', rita) RETURNING id INTO d_real;
  ALTER TABLE public.contacts ENABLE TRIGGER trg_sync_crm_deal_from_contact_stage;
  ALTER TABLE public.company_contacts ENABLE TRIGGER trg_sync_crm_deal_from_company_contact;
  INSERT INTO k VALUES ('coT', coT), ('coO', coO), ('coR', coR), ('clara', clara), ('tom', tom), ('ola', ola), ('rita', rita),
                       ('d_q23', d_q23), ('d_ola', d_ola), ('d_real', d_real);
END;
$$;

-- 1. Q23: another person on the deal outranks the main person by stage: no mismatch -----------------------------------------
DO $$
BEGIN
  PERFORM pg_temp.is(pg_temp.r('primary_contact_mismatch_count') = 0,
                     'Tom outranks Clara on her own deal: no mismatch, got ' || pg_temp.r('primary_contact_mismatch_count'));
END;
$$;

-- 2. Q21e: the missing deal agrees with the projection ------------------------------------------------------------------------
-- The projection (536) opens a new deal for Ola when she is projected (reconcile_crm_deals runs it), so readiness counts
-- her company as missing a deal, and the count clears once the projection has run.
DO $$
BEGIN
  PERFORM pg_temp.is(pg_temp.r('missing_deal_count') = 1, 'Ola''s company counts as missing a deal, as before');
  PERFORM public.project_contact_to_crm_deal(pg_temp.id('ola'));
  PERFORM pg_temp.is(EXISTS (SELECT 1 FROM public.deals WHERE company_id = pg_temp.id('coO') AND closed_at IS NULL
                               AND primary_contact_id = pg_temp.id('ola')), 'the projection opens a deal for Ola');
  PERFORM pg_temp.is(pg_temp.r('missing_deal_count') = 0, 'then nothing is missing');
  PERFORM pg_temp.is(pg_temp.r('primary_contact_mismatch_count') = 0, 'and the new deal is no mismatch');
END;
$$;

-- 3. A real mismatch still counts -----------------------------------------------------------------------------------------------
DO $$
BEGIN
  -- the main person is not on the deal
  DELETE FROM public.deal_people WHERE deal_id = pg_temp.id('d_real') AND contact_id = pg_temp.id('rita');
  PERFORM pg_temp.is(pg_temp.r('primary_contact_mismatch_count') = 1, 'main person not in deal_people: a mismatch');
  PERFORM pg_temp.is(NOT (public.crm_deal_reconciliation_readiness('org_rdy_f2')->>'ready_for_flag_enablement')::BOOLEAN,
                     'not ready');
  -- on the deal but left
  INSERT INTO public.deal_people (deal_id, organization_id, contact_id, role, added_by, left_at)
  VALUES (pg_temp.id('d_real'), 'org_rdy_f2', pg_temp.id('rita'), 'other', 'user', now());
  PERFORM pg_temp.is(pg_temp.r('primary_contact_mismatch_count') = 1, 'main person with left_at: a mismatch');
  -- back on the deal and live
  UPDATE public.deal_people SET left_at = NULL WHERE deal_id = pg_temp.id('d_real') AND contact_id = pg_temp.id('rita');
  PERFORM pg_temp.is(pg_temp.r('primary_contact_mismatch_count') = 0, 'live main person on the deal: no mismatch');
  -- on Do Not Contact
  ALTER TABLE public.contacts DISABLE TRIGGER trg_sync_crm_deal_from_contact_stage;
  UPDATE public.contacts SET do_not_contact = true WHERE id = pg_temp.id('rita');
  ALTER TABLE public.contacts ENABLE TRIGGER trg_sync_crm_deal_from_contact_stage;
  PERFORM pg_temp.is(pg_temp.r('primary_contact_mismatch_count') = 1, 'main person on Do Not Contact: a mismatch');
END;
$$;

ROLLBACK;
SELECT 'crm-readiness-f2-contract: ok' AS result;
