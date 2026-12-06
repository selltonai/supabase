-- ============================================================
-- Migration: 516_crm-sync-deals-waiting-move
-- Date:      2026-12-03
-- Purpose:   CRM lane C, review of 2026-12-03 item 4 (C1, F4). A page of a pull that still knows the old pipeline never
--            writes it back over a person's move (512) that waits to be sent. The engine asks before it writes a page
--            (resolver_sync, Modal); this asks again inside crm_sync_deals, under the deal's row lock, so a move that is
--            made between the two is seen. 503's body plus one block, marked "516"; nothing else differs.
-- Projects:  selltonai-database/supabase (owner); selltonai-modal calls it as before.
-- Contract:  Additive: one more reason for the skip not_stored (507's retry list reads such a record again).
-- Depends:   502, 503, 512.
-- Rollback:  rollback/516_crm-sync-deals-waiting-move.rollback.sql (503's body)
-- ============================================================

SET LOCAL lock_timeout = '10s';

CREATE OR REPLACE FUNCTION public.crm_sync_deals(
  p_organization_id text,
  p_connection_id   uuid,
  p_run_id          uuid,
  p_rows            jsonb
) RETURNS TABLE (key text, deal_id uuid, created boolean, updated boolean, skip_reason text, existing_deal_id uuid)
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = public, pg_temp
AS $$
#variable_conflict use_column
DECLARE
  v_rows        jsonb := public.crm_sync_rows(p_organization_id, p_rows);
  v_default_currency text;
  r             jsonb;
  v_people      jsonb;
  v_labels      jsonb;
  v_here        boolean;
  v_dead        boolean;
  v_elsewhere   boolean;
  v_skip        text;
  v_existing    uuid;
  v_deal        public.deals;
  v_id          uuid;
  v_link        public.crm_external_ids;
  v_company     uuid;
  v_pipeline    uuid;
  v_stage_id    uuid;
  v_meaning     text;
  v_status      text;
  v_stage       text;
  v_currency    text;
  v_amount      numeric;
  v_owner       text;
  v_main        uuid;
  v_closed      timestamptz;
  v_reason      uuid;
  v_reason_code text;
  v_reason_text text;
  v_changes     boolean;
  v_new         boolean;
  v_touched     uuid[] := '{}'::uuid[];
  v_won         uuid[] := '{}'::uuid[];
  v_state text; v_detail text;
  v_old_suppress text := current_setting('app.crm_suppress_notifications', true);
BEGIN
  PERFORM public.crm_connection_of(p_organization_id, p_connection_id);
  IF p_run_id IS NOT NULL AND NOT EXISTS (
    SELECT 1 FROM public.crm_sync_runs s WHERE s.id = p_run_id AND s.connection_id = p_connection_id
  ) THEN
    RAISE EXCEPTION 'crm_sync_deals: no such run of this connection' USING ERRCODE = 'P0002', DETAIL = 'run_not_found';
  END IF;

  SELECT os.default_deal_currency INTO v_default_currency
  FROM public.organization_settings os WHERE os.organization_id = p_organization_id LIMIT 1;
  PERFORM public.ensure_crm_close_reasons(p_organization_id);

  PERFORM set_config('app.crm_suppress_notifications', 'true', true);
  PERFORM set_config('app.crm_actor', 'system', true);
  PERFORM set_config('app.crm_actor_user_id', '', true);
  PERFORM set_config('app.crm_contact_id', '', true);

  FOR r IN SELECT value FROM jsonb_array_elements(v_rows) LOOP
    v_skip := NULL; v_existing := NULL; v_id := NULL; v_deal := NULL; v_link := NULL; v_company := NULL;
    v_pipeline := NULL; v_stage_id := NULL; v_meaning := NULL; v_amount := NULL; v_main := NULL; v_reason := NULL;
    v_reason_code := NULL; v_reason_text := NULL; v_new := false;
    BEGIN
      -- the deal: the row's, else the one this remote id is linked to already
      v_id := NULLIF(r->>'deal_id', '')::uuid;
      SELECT * INTO v_link FROM public.crm_external_ids x
       WHERE x.connection_id = p_connection_id AND x.organization_id = p_organization_id
         AND x.object = 'deal' AND x.remote_id = r->>'key';
      IF v_link.tombstoned_at IS NOT NULL THEN
        v_skip := 'tombstoned';
      ELSIF v_id IS NULL THEN
        SELECT d.id INTO v_id FROM public.deals d
         WHERE d.id = v_link.sellton_id AND d.organization_id = p_organization_id;
      END IF;
      IF v_skip IS NULL AND v_id IS NOT NULL THEN
        SELECT * INTO v_deal FROM public.deals d
         WHERE d.id = v_id AND d.organization_id = p_organization_id FOR UPDATE;
      END IF;

      -- 516 (F4): a person moved the deal to another pipeline and that waits to be sent, or is being sent, whatever its
      -- attempts: a row that names another pipeline does not write it back. Asked under the deal's row lock, which the move
      -- (512) takes too, so a move beside this page is seen. `not_stored` is read again by id (507).
      IF v_skip IS NULL AND v_deal.id IS NOT NULL AND r ? 'pipeline_id'
         AND NULLIF(r->>'pipeline_id', '')::uuid IS DISTINCT FROM v_deal.pipeline_id
         AND (EXISTS (
                SELECT 1 FROM public.crm_sync_outbox o
                 WHERE o.connection_id = p_connection_id AND o.object = 'deal' AND o.sellton_id = v_deal.id
                   AND o.status = 'waiting' AND 'pipeline_id' = ANY (o.fields))
              OR EXISTS (
                SELECT 1 FROM public.crm_sync_outbox o
                 WHERE o.connection_id = p_connection_id AND o.object = 'deal' AND o.sellton_id = v_deal.id
                   AND o.status = 'in_flight' AND 'pipeline_id' = ANY (o.fields))) THEN
        v_skip := 'not_stored';
      END IF;

      IF v_id IS NULL OR r ? 'company_id' THEN
        v_company := NULLIF(r->>'company_id', '')::uuid;
        IF v_skip IS NULL AND (v_company IS NULL OR NOT EXISTS (
          SELECT 1 FROM public.companies c WHERE c.id = v_company AND c.organization_id = p_organization_id)) THEN
          v_skip := 'company_not_found';
        END IF;
      ELSE
        v_company := v_deal.company_id;
      END IF;

      IF v_id IS NULL OR r ? 'pipeline_id' THEN
        v_pipeline := NULLIF(r->>'pipeline_id', '')::uuid;
        IF v_skip IS NULL AND (v_pipeline IS NULL OR NOT EXISTS (
          SELECT 1 FROM public.pipelines p WHERE p.id = v_pipeline AND p.organization_id = p_organization_id)) THEN
          v_skip := 'pipeline_not_found';
        END IF;
      ELSE
        v_pipeline := v_deal.pipeline_id;
      END IF;

      v_stage_id := NULLIF(r->>'pipeline_stage_id', '')::uuid;
      IF v_skip IS NULL AND v_stage_id IS NOT NULL THEN
        SELECT s.meaning INTO v_meaning FROM public.pipeline_stages s
         WHERE s.id = v_stage_id AND s.pipeline_id = v_pipeline AND s.organization_id = p_organization_id;
        IF v_meaning IS NULL THEN
          v_skip := 'stage_not_in_pipeline';
        END IF;
      END IF;

      v_status := lower(COALESCE(NULLIF(btrim(r->>'status'), ''),
                                 CASE v_deal.stage WHEN 'WON' THEN 'won' WHEN 'LOST' THEN 'lost' ELSE 'open' END));
      IF v_skip IS NULL AND v_status NOT IN ('open', 'won', 'lost') THEN
        v_skip := 'bad_status';
      END IF;

      v_currency := upper(NULLIF(btrim(r->>'currency'), ''));
      IF v_skip IS NULL AND v_currency IS NOT NULL AND v_currency !~ '^[A-Z]{3}$' THEN
        v_skip := 'bad_currency';
      END IF;

      IF v_skip IS NULL THEN
        BEGIN
          v_amount := NULLIF(btrim(r->>'amount'), '')::numeric(14, 2);
          IF v_amount < 0 OR v_amount = 'NaN'::numeric THEN
            v_skip := 'bad_amount';
          END IF;
        EXCEPTION WHEN invalid_text_representation OR numeric_value_out_of_range THEN
          v_skip := 'bad_amount';
        END;
      END IF;

      IF v_skip IS NULL AND v_id IS NOT NULL AND v_deal.id IS NULL THEN
        v_skip := 'deal_not_found';
      END IF;

      -- a deal the row names must be this connection's (or linked to none): never another connection's
      IF v_skip IS NULL AND NULLIF(r->>'deal_id', '') IS NOT NULL THEN
        IF v_link.sellton_id <> v_id THEN
          v_skip := 'deal_not_linked';
        ELSE
          SELECT COALESCE(bool_or(x.connection_id = p_connection_id AND x.tombstoned_at IS NULL), false),
                 COALESCE(bool_or(x.connection_id = p_connection_id AND x.tombstoned_at IS NOT NULL), false),
                 COALESCE(bool_or(x.connection_id <> p_connection_id), false)
            INTO v_here, v_dead, v_elsewhere
            FROM public.crm_external_ids x
           WHERE x.organization_id = p_organization_id AND x.object = 'deal' AND x.sellton_id = v_id;
          v_skip := CASE WHEN v_here THEN NULL WHEN v_dead THEN 'tombstoned' WHEN v_elsewhere THEN 'deal_not_linked' END;
        END IF;
      END IF;

      IF v_skip IS NULL AND v_status = 'open' THEN
        SELECT d.id INTO v_existing FROM public.deals d
         WHERE d.organization_id = p_organization_id AND d.company_id = v_company AND d.pipeline_id = v_pipeline
           AND d.closed_at IS NULL AND d.id IS DISTINCT FROM v_id
         LIMIT 1;
        IF v_existing IS NOT NULL THEN
          v_skip := 'open_deal_in_pipeline';
        END IF;
      END IF;

      IF v_skip IS NOT NULL THEN
        key := r->>'key'; deal_id := NULL; created := false; updated := false; skip_reason := v_skip;
        existing_deal_id := v_existing;
        RETURN NEXT; CONTINUE;
      END IF;

      v_owner := public.crm_member_or_null(p_organization_id, r->>'owner_user_id');
      v_people := COALESCE(NULLIF(r->'contact_ids', 'null'::jsonb), '[]'::jsonb);

      -- the main person: the first of the row's people who is linked to the company (349's activity scope)
      SELECT x.id::uuid INTO v_main
      FROM jsonb_array_elements_text(v_people) WITH ORDINALITY AS x(id, n)
      JOIN public.company_contacts cc
        ON cc.contact_id = x.id::uuid AND cc.company_id = v_company AND cc.organization_id = p_organization_id
      ORDER BY x.n LIMIT 1;

      v_stage := CASE v_status WHEN 'won' THEN 'WON' WHEN 'lost' THEN 'LOST' ELSE public.crm_meaning_stage(v_meaning) END;
      v_closed := NULLIF(r->>'closed_at', '')::timestamptz;

      -- the close reason: the row's code, else (a text without a code of this workspace) the CRM's own reason
      IF v_status <> 'open' THEN
        v_reason_text := left(NULLIF(btrim(r->>'close_reason_text'), ''), 2000);
        SELECT cr.id, cr.code INTO v_reason, v_reason_code FROM public.close_reasons cr
         WHERE cr.organization_id = p_organization_id AND cr.outcome = v_status
           AND cr.code = NULLIF(btrim(r->>'close_reason_code'), '');
        IF v_reason IS NULL AND v_reason_text IS NOT NULL THEN
          SELECT cr.id, cr.code INTO v_reason, v_reason_code FROM public.close_reasons cr
           WHERE cr.organization_id = p_organization_id AND cr.outcome = v_status AND cr.code = 'crm_reason';
        END IF;
      END IF;

      IF v_id IS NULL THEN
        INSERT INTO public.deals (
          organization_id, company_id, primary_contact_id, owner_user_id, name, stage, amount, currency,
          creation_source, source_kind, nurture_enabled, pipeline_id, pipeline_stage_id, expected_close_date,
          closed_at, closed_by, close_reason_id, close_reason_code, close_reason_text,
          created_at, stage_updated_at, last_activity_at
        ) VALUES (
          p_organization_id, v_company, v_main, v_owner,
          COALESCE(NULLIF(btrim(r->>'name'), ''), (SELECT c.name FROM public.companies c WHERE c.id = v_company)),
          COALESCE(v_stage, 'LEAD'), v_amount, COALESCE(v_currency, v_default_currency, 'USD'),
          'manual', 'crm_sync', false, v_pipeline, v_stage_id, NULLIF(r->>'expected_close_date', '')::date,
          CASE WHEN v_status <> 'open' THEN COALESCE(v_closed, now()) END,
          CASE WHEN v_status <> 'open' THEN 'crm_sync' END,
          v_reason, v_reason_code, v_reason_text,
          COALESCE(NULLIF(r->>'created_at', '')::timestamptz, now()),
          CASE WHEN v_status <> 'open' THEN COALESCE(v_closed, now()) ELSE now() END,
          COALESCE(CASE WHEN v_status <> 'open' THEN v_closed END, NULLIF(r->>'created_at', '')::timestamptz, now())
        ) RETURNING id INTO v_id;
        v_new := true;

        INSERT INTO public.crm_external_ids (organization_id, connection_id, object, sellton_id, remote_id, created_run_id,
                                             last_pulled_at)
        VALUES (p_organization_id, p_connection_id, 'deal', v_id, r->>'key', p_run_id, now())
        ON CONFLICT (connection_id, object, remote_id) DO UPDATE
          SET sellton_id = EXCLUDED.sellton_id, created_run_id = EXCLUDED.created_run_id, field_hash = NULL,
              remote_deleted_at = NULL, last_pulled_at = now(), updated_at = now();
      ELSE
        v_stage := COALESCE(v_stage,
                            CASE WHEN v_deal.stage IN ('WON', 'LOST') OR v_deal.pipeline_id IS DISTINCT FROM v_pipeline
                                 THEN 'LEAD' ELSE v_deal.stage END);
        v_changes := v_stage IS DISTINCT FROM v_deal.stage;
        -- "closed, no reason given" says nothing about a deal already closed: Sellton's own reason stays
        IF NOT v_changes AND v_reason_code = 'crm_reason' AND v_reason_text IS NULL THEN
          v_reason := NULL; v_reason_code := NULL;
        END IF;
        -- no code in the row: the code of a deal that stays closed the same way stays
        IF NOT v_changes AND NOT r ? 'close_reason_code' THEN
          v_reason := NULL; v_reason_code := NULL;
        END IF;

        -- closed_at is in the list although 349 sets it: 352 cancels the deal's tasks on UPDATE OF closed_at
        UPDATE public.deals d SET
          company_id = v_company,
          primary_contact_id = COALESCE(v_main, CASE WHEN d.company_id = v_company THEN d.primary_contact_id END),
          stage_contact_id = CASE WHEN d.company_id = v_company THEN d.stage_contact_id END,
          pipeline_id = v_pipeline,
          pipeline_stage_id = COALESCE(v_stage_id, CASE WHEN d.pipeline_id = v_pipeline THEN d.pipeline_stage_id END),
          stage = v_stage,
          closed_at = CASE WHEN v_status = 'open' THEN NULL ELSE COALESCE(d.closed_at, v_closed, now()) END,
          name = COALESCE(NULLIF(btrim(r->>'name'), ''), d.name),
          amount = CASE WHEN NOT r ? 'amount' OR EXISTS (SELECT 1 FROM public.deal_lines l WHERE l.deal_id = d.id)
                        THEN d.amount ELSE v_amount END,
          currency = COALESCE(v_currency, d.currency),
          expected_close_date = CASE WHEN r ? 'expected_close_date' THEN NULLIF(r->>'expected_close_date', '')::date
                                     ELSE d.expected_close_date END,
          owner_user_id = CASE WHEN r ? 'owner_user_id' AND COALESCE((r->>'write_owner')::boolean, false) THEN v_owner
                               ELSE d.owner_user_id END,
          closed_by = CASE WHEN v_status = 'open' THEN NULL WHEN v_changes THEN 'crm_sync' ELSE d.closed_by END,
          close_reason_id = CASE WHEN v_changes OR v_reason IS NOT NULL THEN v_reason ELSE d.close_reason_id END,
          close_reason_code = CASE WHEN v_changes OR v_reason IS NOT NULL THEN v_reason_code ELSE d.close_reason_code END,
          close_reason_text = CASE
            WHEN v_changes THEN v_reason_text
            WHEN NOT r ? 'close_reason_text' THEN d.close_reason_text
            WHEN NOT r ? 'close_reason_code' THEN COALESCE(v_reason_text, d.close_reason_text)
            WHEN v_reason IS NULL THEN d.close_reason_text
            WHEN d.close_reason_code = v_reason_code THEN COALESCE(v_reason_text, d.close_reason_text)
            ELSE v_reason_text END,
          close_competitor = CASE WHEN v_changes THEN NULL ELSE d.close_competitor END,
          close_contact_id = CASE WHEN v_changes THEN NULL ELSE d.close_contact_id END
        WHERE d.id = v_id;

        -- the remote's close time: after a close (349 wrote now()), or when it differs by more than an hour from a
        -- deal closed before (Sellton's own close, pushed, comes back a little later and is left alone)
        IF v_status <> 'open' AND v_closed IS NOT NULL THEN
          UPDATE public.deals d
             SET closed_at = v_closed,
                 stage_updated_at = CASE WHEN v_changes THEN v_closed ELSE d.stage_updated_at END
           WHERE d.id = v_id
             AND (v_changes OR abs(extract(epoch FROM d.closed_at - v_closed)) > 3600)
             AND d.closed_at IS DISTINCT FROM v_closed;
        END IF;
      END IF;

      INSERT INTO public.deal_people (deal_id, organization_id, contact_id, role, added_by)
      SELECT v_id, p_organization_id, ct.id, 'other', 'crm_sync'
      FROM (SELECT DISTINCT x.id::uuid AS id FROM jsonb_array_elements_text(v_people) AS x(id)) wanted
      JOIN public.contacts ct ON ct.id = wanted.id AND ct.organization_id = p_organization_id
      -- 460's main-person trigger has added the main person as 'system': the pull made that row too
      ON CONFLICT (deal_id, contact_id) DO UPDATE SET added_by = 'crm_sync'
        WHERE v_new AND deal_people.added_by = 'system';

      v_labels := CASE WHEN r->'label_ids' = 'null'::jsonb THEN '[]'::jsonb ELSE r->'label_ids' END;
      IF jsonb_typeof(v_labels) = 'array' THEN
        DELETE FROM public.deal_label_links k
         WHERE k.deal_id = v_id AND k.organization_id = p_organization_id AND NOT (v_labels ? k.label_id::text);
        INSERT INTO public.deal_label_links (deal_id, label_id, organization_id)
        SELECT v_id, l.id, p_organization_id
        FROM (SELECT DISTINCT x.id::uuid AS id FROM jsonb_array_elements_text(v_labels) AS x(id)) wanted
        JOIN public.deal_labels l ON l.id = wanted.id AND l.organization_id = p_organization_id
        ON CONFLICT DO NOTHING;
      END IF;

      v_touched := v_touched || v_id;
      IF v_status = 'won' THEN
        v_won := v_won || v_company;
      END IF;
      key := r->>'key'; deal_id := v_id; created := v_new; updated := NOT v_new; skip_reason := NULL;
      existing_deal_id := NULL;
      RETURN NEXT;
    EXCEPTION WHEN OTHERS THEN
      GET STACKED DIAGNOSTICS v_state = RETURNED_SQLSTATE, v_detail = PG_EXCEPTION_DETAIL;
      v_existing := NULL;
      IF v_state = '23505' THEN
        SELECT d.id INTO v_existing FROM public.deals d
         WHERE d.organization_id = p_organization_id AND d.company_id = v_company AND d.pipeline_id = v_pipeline
           AND d.closed_at IS NULL AND d.id IS DISTINCT FROM v_id LIMIT 1;
      END IF;
      key := r->>'key'; deal_id := NULL; created := false; updated := false; existing_deal_id := v_existing;
      skip_reason := CASE WHEN v_existing IS NOT NULL THEN 'open_deal_in_pipeline'
                          ELSE left('refused:' || v_state || ':' || COALESCE(v_detail, ''), 120) END;
      RETURN NEXT;
    END;
  END LOOP;

  -- The sweep's clock: this connection's links of what was written, and of companies a win made customers (465).
  UPDATE public.crm_external_ids x SET last_pulled_at = now(), updated_at = now()
   WHERE x.connection_id = p_connection_id AND x.organization_id = p_organization_id
     AND x.object = 'deal' AND x.sellton_id = ANY (v_touched);
  UPDATE public.crm_external_ids x SET last_pulled_at = now(), updated_at = now()
    FROM public.companies c
   WHERE x.connection_id = p_connection_id AND x.organization_id = p_organization_id
     AND x.object = 'company' AND x.sellton_id = ANY (v_won)
     AND c.id = x.sellton_id AND c.updated_at = now();

  PERFORM set_config('app.crm_suppress_notifications', COALESCE(v_old_suppress, ''), true);
END;
$$;

REVOKE ALL ON FUNCTION public.crm_sync_deals(text, uuid, uuid, jsonb) FROM PUBLIC, anon, authenticated;
GRANT EXECUTE ON FUNCTION public.crm_sync_deals(text, uuid, uuid, jsonb) TO service_role;
