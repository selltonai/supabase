\set ON_ERROR_STOP on

-- 539 (CRM deal owner, cut 3 QA "S5 after #182"; plan F2, supabase #181 and #182): reconcile_crm_deals keeps a deal's
-- live main person and replaces a non-live one only from the deal's own people. A disposable database only; everything
-- rolls back.
BEGIN;
SET LOCAL TIME ZONE 'UTC';

INSERT INTO public.organization (id, name) VALUES ('org_rec_f2', 'Reconcile F2');
INSERT INTO public."user" (id, email) VALUES ('rec_ada', 'ada@example.com');
INSERT INTO public.user_organizations (user_id, organization_id, role) VALUES ('rec_ada', 'org_rec_f2', 'org:admin');
INSERT INTO public.organization_settings (organization_id) VALUES ('org_rec_f2') ON CONFLICT DO NOTHING;

CREATE FUNCTION pg_temp.is(p_ok BOOLEAN, p_what TEXT) RETURNS VOID LANGUAGE plpgsql AS $$
BEGIN
  IF p_ok IS NOT TRUE THEN RAISE EXCEPTION 'failed: %', p_what; END IF;
END;
$$;
CREATE TEMP TABLE k (k text PRIMARY KEY, id uuid) ON COMMIT DROP;
CREATE FUNCTION pg_temp.id(p_k TEXT) RETURNS UUID LANGUAGE sql AS $$ SELECT id FROM k WHERE k = p_k $$;
CREATE FUNCTION pg_temp.main(p_k TEXT) RETURNS UUID LANGUAGE sql AS $$
  SELECT primary_contact_id FROM public.deals WHERE id = pg_temp.id(p_k)
$$;

DO $$
DECLARE
  a TEXT := 'org_rec_f2'; pipe UUID := public.ensure_crm_default_pipeline('org_rec_f2');
  co_q UUID; co_r UUID; clara UUID; tom UUID; rita UUID; ivy UUID; uma UUID; dan UUID; fay UUID; d_q UUID; d_r UUID;
BEGIN
  ALTER TABLE public.contacts DISABLE TRIGGER trg_sync_crm_deal_from_contact_stage;
  ALTER TABLE public.company_contacts DISABLE TRIGGER trg_sync_crm_deal_from_company_contact;
  INSERT INTO public.companies (organization_id, name) VALUES (a, 'Q23 Co') RETURNING id INTO co_q;
  INSERT INTO public.companies (organization_id, name) VALUES (a, 'Rota Co') RETURNING id INTO co_r;
  -- Q23: Clara is the main person (LEAD); Tom, on the deal, is further along
  INSERT INTO public.contacts (organization_id, name, pipeline_stage, stage_updated_at) VALUES (a, 'Clara', 'LEAD', now() - interval '3 days') RETURNING id INTO clara;
  INSERT INTO public.contacts (organization_id, name, pipeline_stage, stage_updated_at) VALUES (a, 'Tom', 'APPOINTMENT_REQUESTED', now()) RETURNING id INTO tom;
  -- Rota: Rita (main) said no; on the deal Dan (decision maker) said no too, Ivy (champion) and Uma (user) are live,
  -- and the follow state follows Uma; Fay is a live contact of the company who is not on the deal and is furthest along
  INSERT INTO public.contacts (organization_id, name, pipeline_stage) VALUES (a, 'Rita', 'NOT_INTERESTED') RETURNING id INTO rita;
  INSERT INTO public.contacts (organization_id, name, pipeline_stage) VALUES (a, 'Dan', 'NOT_INTERESTED') RETURNING id INTO dan;
  INSERT INTO public.contacts (organization_id, name, pipeline_stage) VALUES (a, 'Ivy', 'LEAD') RETURNING id INTO ivy;
  INSERT INTO public.contacts (organization_id, name, pipeline_stage) VALUES (a, 'Uma', 'LEAD') RETURNING id INTO uma;
  INSERT INTO public.contacts (organization_id, name, pipeline_stage, stage_updated_at) VALUES (a, 'Fay', 'APPOINTMENT_REQUESTED', now()) RETURNING id INTO fay;
  INSERT INTO public.company_contacts (organization_id, company_id, contact_id) VALUES
    (a, co_q, clara), (a, co_q, tom), (a, co_r, rita), (a, co_r, dan), (a, co_r, ivy), (a, co_r, uma), (a, co_r, fay);
  INSERT INTO public.deals (organization_id, company_id, name, stage, owner_user_id, currency, pipeline_id, source_kind, primary_contact_id)
  VALUES (a, co_q, 'Q23 deal', 'MEETING_REQUESTED', 'rec_ada', 'EUR', pipe, 'manual', clara) RETURNING id INTO d_q;
  INSERT INTO public.deals (organization_id, company_id, name, stage, owner_user_id, currency, pipeline_id, source_kind, primary_contact_id)
  VALUES (a, co_r, 'Rota deal', 'MEETING_REQUESTED', 'rec_ada', 'EUR', pipe, 'manual', rita) RETURNING id INTO d_r;
  INSERT INTO public.deal_people (deal_id, organization_id, contact_id, role, added_by) VALUES
    (d_q, a, tom, 'champion', 'user'),
    (d_r, a, dan, 'decision_maker', 'user'), (d_r, a, ivy, 'champion', 'user'), (d_r, a, uma, 'user', 'user');
  INSERT INTO public.deal_follow_state (deal_id, organization_id, followed_contact_id, previous_contact_id, reason)
  VALUES (d_r, a, uma, rita, 'rotated_no');
  ALTER TABLE public.contacts ENABLE TRIGGER trg_sync_crm_deal_from_contact_stage;
  ALTER TABLE public.company_contacts ENABLE TRIGGER trg_sync_crm_deal_from_company_contact;
  INSERT INTO k VALUES ('clara', clara), ('tom', tom), ('rita', rita), ('ivy', ivy), ('uma', uma), ('fay', fay),
                       ('d_q', d_q), ('d_r', d_r);
END;
$$;

SELECT public.reconcile_crm_deals('org_rec_f2');

DO $$
DECLARE
  v JSONB := public.crm_deal_reconciliation_readiness('org_rec_f2');
BEGIN
  -- Q23: a live main person stays, though Tom is further along
  PERFORM pg_temp.is(pg_temp.main('d_q') = pg_temp.id('clara'), 'Q23 stays Clara after a reconcile');
  -- Rota: Rita is not live, so she is replaced from the deal: the followed person (Uma) first, never Fay
  PERFORM pg_temp.is(pg_temp.main('d_r') = pg_temp.id('uma'), 'a non-live main person is replaced by the followed person on the deal');
  PERFORM pg_temp.is(NOT EXISTS (SELECT 1 FROM public.deal_people WHERE deal_id = pg_temp.id('d_r') AND contact_id = pg_temp.id('fay')),
                     'no outside contact joins the deal');
  -- the readiness check agrees right after the reconcile
  PERFORM pg_temp.is((v->>'primary_contact_mismatch_count')::INT = 0, 'readiness: mismatch 0 after a reconcile: ' || v::TEXT);
END;
$$;

-- Without a follow state, the role order decides (Ivy, the champion, before Uma); a second reconcile changes nothing
DELETE FROM public.deal_follow_state WHERE deal_id = (SELECT id FROM k WHERE k = 'd_r');
-- the reconcile's projection left its actor settings in this transaction; a hand change starts clean
SELECT set_config('app.crm_contact_id', '', true), set_config('app.crm_actor', '', true);
UPDATE public.deals SET primary_contact_id = (SELECT id FROM k WHERE k = 'rita') WHERE id = (SELECT id FROM k WHERE k = 'd_r');
SELECT public.reconcile_crm_deals('org_rec_f2');
SELECT public.reconcile_crm_deals('org_rec_f2');
DO $$
BEGIN
  PERFORM pg_temp.is(pg_temp.main('d_r') = pg_temp.id('ivy'), 'no follow state: the champion by role order');
  PERFORM pg_temp.is(pg_temp.main('d_q') = pg_temp.id('clara'), 'Q23 still Clara after two more reconciles');
  PERFORM pg_temp.is((public.crm_deal_reconciliation_readiness('org_rec_f2')->>'primary_contact_mismatch_count')::INT = 0,
                     'readiness: still mismatch 0');
END;
$$;

ROLLBACK;
SELECT 'crm-reconcile-f2-contract: ok' AS result;
