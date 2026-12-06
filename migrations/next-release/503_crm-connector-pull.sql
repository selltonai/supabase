-- ============================================================
-- Migration: 503_crm-connector-pull
-- Date:      2026-12-02
-- Purpose:   PLAN_SELLTON_CRM_AND_CONNECTORS_A_TO_Z_2026_11_30 task I-8 (the pull); decisions D6, D8, D12, D13, D16, D17, D26, D32, U6; docs/CONTRACT_CRM.md section 9.6. Lane P1's S7 to S12 (its
--            Python callers are selltonai-modal#719) and its ask crm_sync_company_customers (PR C of three, on 502).
--              1. crm_sync_pipelines: a remote pipeline not linked yet becomes a Sellton pipeline.
--              2. crm_sync_pipeline_stages: its stages; a linked stage keeps the meaning and probability the customer
--                 may have edited.
--              3. crm_sync_offers, crm_sync_deal_labels: matched by name, else made.
--              4. crm_sync_deals: a page of deals created or updated, with people, labels and the link of a new deal.
--              5. crm_sync_deal_lines: a deal's lines replaced by the given set.
--              6. crm_sync_company_customers: companies marked customers by a mapped label (D8).
--            One call per staged page, each row in its own subtransaction, one answer row per key. Quiet: no bell per
--            record (353's switch). No function writes crm_sync_outbox (a pull that queued a push would echo), and the
--            links of the records they change get last_pulled_at, so crm_outbox_sweep (502) leaves them alone.
--            Key presence (contract 9.6): on a record that exists, a key the row does not carry leaves Sellton's value; a
--            key with null empties it where the column allows, else (a NOT NULL column) leaves it. A key a create needs
--            and does not get refuses the row; every other absent key takes its default.
-- Projects:  selltonai-database/supabase (owner); selltonai-modal crm_connect (resolver_sync.py, #719) is the caller.
--            Vendor neutral (Borce 2026-12-02: one normalization layer, connectors on top): no vendor name in any function;
--            words a customer reads take the display name of the connection's provider (crm_provider_display_name, from
--            505 on the crm_providers table).
-- Contract:  Additive: nine functions. No table, column, trigger or existing function changes. Service role only.
-- Depends:   349, 352, 353, 456, 459, 460, 462, 464, 465, 467, 473 (the lines bulk switch), 481, 482, 501, 502.
-- Rollback:  rollback/503_crm-connector-pull.rollback.sql
-- ============================================================

SET LOCAL lock_timeout = '10s';

-- ------------------------------------------------------------
-- Shared: the rows argument
-- ------------------------------------------------------------
CREATE OR REPLACE FUNCTION public.crm_sync_rows(p_organization_id text, p_rows jsonb)
RETURNS jsonb
LANGUAGE plpgsql
STABLE
SECURITY DEFINER
SET search_path = public, pg_temp
AS $$
BEGIN
  IF NOT EXISTS (SELECT 1 FROM public.organization o WHERE o.id = p_organization_id) THEN
    RAISE EXCEPTION 'crm sync: no such workspace' USING ERRCODE = 'P0002', DETAIL = 'workspace_not_found';
  END IF;
  IF p_rows IS NULL OR jsonb_typeof(p_rows) <> 'array' OR jsonb_array_length(p_rows) > 500 THEN
    RAISE EXCEPTION 'crm sync: the rows are an array of at most 500' USING ERRCODE = '22023', DETAIL = 'bad_rows',
      HINT = jsonb_build_object('max', 500)::text;
  END IF;
  RETURN p_rows;
END;
$$;

-- A provider's name for words a customer reads. 505 replaces the body by the crm_providers table.
CREATE OR REPLACE FUNCTION public.crm_provider_display_name(p_provider text)
RETURNS text
LANGUAGE sql
STABLE
SECURITY DEFINER
SET search_path = public, pg_temp
AS $$
  SELECT initcap(NULLIF(btrim(p_provider), ''));
$$;

-- ------------------------------------------------------------
-- 1. S7: pipelines. Python sends only remote pipelines without a link, so each row is a new Sellton pipeline
--    (D12, follow-ups off: D17). A name already taken gets " (<provider>)", then " (<provider> 2)", by the display name
--    of the connection's provider (without p_connection_id: of the workspace's one open connection that signs in; with
--    none or several: " (2)", " (3)").
--    A pull that stopped between this call and the writing of its links is run again: an empty pipeline of the sync
--    with that name and no link is taken instead of making another.
-- ------------------------------------------------------------
CREATE OR REPLACE FUNCTION public.crm_sync_pipelines(p_organization_id text, p_rows jsonb, p_connection_id uuid DEFAULT NULL)
RETURNS TABLE (key text, pipeline_id uuid, created boolean, name_used text, skip_reason text)
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = public, pg_temp
AS $$
#variable_conflict use_column
DECLARE
  v_rows  jsonb := public.crm_sync_rows(p_organization_id, p_rows);
  r       jsonb;
  v_base  text;
  v_name  text;
  v_n     integer;
  v_id    uuid;
  v_new   boolean;
  v_taken uuid[] := '{}'::uuid[];
  v_word  text;
  v_end   text;
  v_state text; v_detail text;
BEGIN
  IF p_connection_id IS NOT NULL THEN
    v_word := public.crm_provider_display_name((public.crm_connection_of(p_organization_id, p_connection_id)).provider);
  ELSE
    SELECT public.crm_provider_display_name(min(c.provider)) INTO v_word FROM public.crm_connections c
     WHERE c.organization_id = p_organization_id AND c.status <> 'disconnected' AND c.auth_type <> 'none'
    HAVING count(*) = 1;
  END IF;
  -- The workspace's own default pipeline first, so a pulled "Sales" never takes its name.
  PERFORM public.ensure_crm_default_pipeline(p_organization_id);
  -- Two pulls of one workspace name their pipelines one after the other.
  PERFORM pg_advisory_xact_lock(hashtext('crm_sync_pipelines:' || p_organization_id));

  FOR r IN SELECT value FROM jsonb_array_elements(v_rows) LOOP
    v_id := NULL; v_name := NULL; v_new := false;
    BEGIN
      v_base := NULLIF(btrim(r->>'name'), '');
      IF v_base IS NULL THEN
        key := r->>'key'; pipeline_id := NULL; created := false; name_used := NULL; skip_reason := 'no_name';
        RETURN NEXT; CONTINUE;
      END IF;
      v_n := 0;
      LOOP
        v_end := CASE WHEN v_n = 0 THEN ''
                      WHEN v_word IS NULL THEN ' (' || (v_n + 1) || ')'
                      WHEN v_n = 1 THEN ' (' || v_word || ')'
                      ELSE ' (' || v_word || ' ' || v_n || ')' END;
        v_name := btrim(left(v_base, 80 - length(v_end))) || v_end;
        SELECT p.id INTO v_id FROM public.pipelines p
         WHERE p.organization_id = p_organization_id AND lower(p.name) = lower(v_name);
        EXIT WHEN v_id IS NULL;
        -- left over by a pull that stopped before its links were written
        EXIT WHEN EXISTS (
          SELECT 1 FROM public.pipelines p
           WHERE p.id = v_id AND p.source = 'crm_sync' AND NOT p.is_default AND NOT (p.id = ANY (v_taken))
             AND NOT EXISTS (SELECT 1 FROM public.crm_external_ids x
                              WHERE x.organization_id = p_organization_id AND x.object = 'pipeline'
                                AND x.sellton_id = p.id)
             AND NOT EXISTS (SELECT 1 FROM public.deals d WHERE d.pipeline_id = p.id));
        v_id := NULL;
        v_n := v_n + 1;
      END LOOP;

      IF v_id IS NULL THEN
        INSERT INTO public.pipelines (organization_id, name, kind, state, is_default, followups_enabled, sort_order, source,
                                      closed_to_new_at)
        VALUES (p_organization_id, v_name, 'new_business',
                CASE WHEN COALESCE((r->>'active')::boolean, true) THEN 'active' ELSE 'closed_to_new' END,
                false, false, COALESCE(NULLIF(r->>'sort_order', '')::integer, 0), 'crm_sync',
                CASE WHEN COALESCE((r->>'active')::boolean, true) THEN NULL ELSE now() END)
        RETURNING id INTO v_id;
        v_new := true;
      END IF;
      v_taken := v_taken || v_id;
      key := r->>'key'; pipeline_id := v_id; created := v_new; name_used := v_name; skip_reason := NULL;
      RETURN NEXT;
    EXCEPTION WHEN OTHERS THEN
      GET STACKED DIAGNOSTICS v_state = RETURNED_SQLSTATE, v_detail = PG_EXCEPTION_DETAIL;
      key := r->>'key'; pipeline_id := NULL; created := false; name_used := NULL;
      skip_reason := left('refused:' || v_state || ':' || COALESCE(v_detail, ''), 120);
      RETURN NEXT;
    END;
  END LOOP;
END;
$$;
COMMENT ON FUNCTION public.crm_sync_pipelines(text, jsonb, uuid) IS
  '503 (P1 S7): remote pipelines not linked yet become Sellton pipelines (source crm_sync, follow-ups off); a taken name gets the display name of the connection''s provider in brackets.';

-- ------------------------------------------------------------
-- 2. S8: stages. Linked (stage_id given): name and position from the row when it carries them (both NOT NULL: a null
--    keeps them), meaning and probability kept. New: all from the row (pipeline_id, name, position, meaning needed). Positions are unique per pipeline (459, deferred): when a stage not in the rows holds a given position,
--    the pipeline's stages are numbered again in order, the rows' stages first at equal positions.
-- ------------------------------------------------------------
CREATE OR REPLACE FUNCTION public.crm_sync_pipeline_stages(p_organization_id text, p_rows jsonb)
RETURNS TABLE (key text, stage_id uuid, created boolean, skip_reason text)
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = public, pg_temp
AS $$
#variable_conflict use_column
DECLARE
  v_rows  jsonb := public.crm_sync_rows(p_organization_id, p_rows);
  r       jsonb;
  v_pipe  uuid;
  v_id    uuid;
  v_new   boolean;
  v_taken uuid[] := '{}'::uuid[];
  v_pipes uuid[] := '{}'::uuid[];
  v_state text; v_detail text;
BEGIN
  -- One pull at a time numbers a workspace's stages.
  PERFORM pg_advisory_xact_lock(hashtext('crm_sync_pipelines:' || p_organization_id));

  FOR r IN SELECT value FROM jsonb_array_elements(v_rows) LOOP
    v_id := NULL; v_new := false;
    BEGIN
      v_pipe := NULLIF(r->>'pipeline_id', '')::uuid;
      IF v_pipe IS NULL OR NOT EXISTS (SELECT 1 FROM public.pipelines p
                                        WHERE p.id = v_pipe AND p.organization_id = p_organization_id) THEN
        key := r->>'key'; stage_id := NULL; created := false; skip_reason := 'pipeline_not_found';
        RETURN NEXT; CONTINUE;
      END IF;

      IF NULLIF(r->>'stage_id', '') IS NOT NULL THEN
        UPDATE public.pipeline_stages s
           SET name = COALESCE(NULLIF(btrim(left(btrim(r->>'name'), 60)), ''), s.name),
               position = COALESCE((r->>'position')::integer, s.position), updated_at = now()
         WHERE s.id = (r->>'stage_id')::uuid AND s.pipeline_id = v_pipe AND s.organization_id = p_organization_id
        RETURNING s.id INTO v_id;
        IF v_id IS NULL THEN
          key := r->>'key'; stage_id := NULL; created := false; skip_reason := 'stage_other_pipeline';
          RETURN NEXT; CONTINUE;
        END IF;
      ELSE
        -- left over by a pull that stopped before its links were written
        UPDATE public.pipeline_stages s
           SET position = COALESCE((r->>'position')::integer, s.position), updated_at = now()
         WHERE s.id = (
           SELECT c.id FROM public.pipeline_stages c
             JOIN public.pipelines p ON p.id = c.pipeline_id AND p.source = 'crm_sync'
            WHERE c.pipeline_id = v_pipe AND lower(c.name) = lower(btrim(left(btrim(r->>'name'), 60)))
              AND NOT (c.id = ANY (v_taken))
              AND NOT EXISTS (SELECT 1 FROM public.crm_external_ids x
                               WHERE x.organization_id = p_organization_id AND x.object = 'stage' AND x.sellton_id = c.id)
            ORDER BY c.position LIMIT 1)
        RETURNING s.id INTO v_id;
        IF v_id IS NULL THEN
          INSERT INTO public.pipeline_stages (organization_id, pipeline_id, name, meaning, position, probability)
          VALUES (p_organization_id, v_pipe, btrim(left(btrim(r->>'name'), 60)), r->>'meaning', (r->>'position')::integer,
                  COALESCE(NULLIF(r->>'probability', '')::integer, public.crm_meaning_probability(r->>'meaning')))
          RETURNING id INTO v_id;
          v_new := true;
        END IF;
      END IF;
      v_taken := v_taken || v_id;
      IF NOT (v_pipe = ANY (v_pipes)) THEN
        v_pipes := v_pipes || v_pipe;
      END IF;
      key := r->>'key'; stage_id := v_id; created := v_new; skip_reason := NULL;
      RETURN NEXT;
    EXCEPTION WHEN OTHERS THEN
      GET STACKED DIAGNOSTICS v_state = RETURNED_SQLSTATE, v_detail = PG_EXCEPTION_DETAIL;
      key := r->>'key'; stage_id := NULL; created := false;
      skip_reason := left('refused:' || v_state || ':' || COALESCE(v_detail, ''), 120);
      RETURN NEXT;
    END;
  END LOOP;

  UPDATE public.pipeline_stages s SET position = n.place
    FROM (SELECT x.id,
                 (row_number() OVER (PARTITION BY x.pipeline_id
                                     ORDER BY x.position, (x.id = ANY (v_taken)) DESC, x.created_at, x.id) - 1)::integer AS place
            FROM public.pipeline_stages x
           WHERE x.pipeline_id IN (SELECT d.pipeline_id FROM public.pipeline_stages d
                                    WHERE d.pipeline_id = ANY (v_pipes)
                                    GROUP BY d.pipeline_id, d.position HAVING count(*) > 1)) n
   WHERE s.id = n.id AND s.position <> n.place;
END;
$$;
COMMENT ON FUNCTION public.crm_sync_pipeline_stages(text, jsonb) IS
  '503 (P1 S8): the stages of pulled pipelines. A linked stage takes name and position and keeps its meaning and probability (D12); skip reasons pipeline_not_found, stage_other_pipeline, refused:<sqlstate>:<detail>.';

-- ------------------------------------------------------------
-- 3. S9 and S10: offers and deal labels
-- ------------------------------------------------------------
CREATE OR REPLACE FUNCTION public.crm_sync_offers(p_organization_id text, p_rows jsonb)
RETURNS TABLE (key text, offer_id uuid, created boolean, skip_reason text)
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = public, pg_temp
AS $$
#variable_conflict use_column
DECLARE
  v_rows  jsonb := public.crm_sync_rows(p_organization_id, p_rows);
  r       jsonb;
  v_id    uuid;
  v_new   boolean;
  v_name  text;
  v_price numeric;
  v_currency text;
  v_sent  text;
  v_state text; v_detail text;
BEGIN
  FOR r IN SELECT value FROM jsonb_array_elements(v_rows) LOOP
    v_id := NULL; v_new := false;
    BEGIN
      v_name := btrim(left(btrim(r->>'name'), 200));
      v_price := NULLIF(r->>'price', '')::numeric;
      v_sent := upper(NULLIF(btrim(r->>'currency'), ''));
      v_currency := CASE WHEN v_price IS NULL THEN NULL ELSE v_sent END;
      IF NULLIF(r->>'offer_id', '') IS NOT NULL THEN
        UPDATE public.offers o
           SET price = CASE WHEN r ? 'price' THEN v_price ELSE o.price END,
               -- a price needs a currency (459): without the price in the row, a null leaves the currency of a price
               currency = CASE WHEN NOT r ? 'currency' THEN o.currency
                               WHEN r ? 'price' THEN v_currency
                               WHEN o.price IS NULL THEN v_sent
                               ELSE COALESCE(v_sent, o.currency) END,
               is_active = COALESCE((r->>'is_active')::boolean, o.is_active),
               updated_at = now()
         WHERE o.id = (r->>'offer_id')::uuid AND o.organization_id = p_organization_id
        RETURNING o.id INTO v_id;
        IF v_id IS NULL THEN
          key := r->>'key'; offer_id := NULL; created := false; skip_reason := 'offer_not_found';
          RETURN NEXT; CONTINUE;
        END IF;
      ELSE
        INSERT INTO public.offers (organization_id, name, price, currency, is_active, source)
        VALUES (p_organization_id, v_name, v_price, v_currency, COALESCE((r->>'is_active')::boolean, true), 'crm_sync')
        ON CONFLICT (organization_id, (lower(name))) DO NOTHING
        RETURNING id INTO v_id;
        v_new := v_id IS NOT NULL;
        IF v_id IS NULL THEN
          SELECT o.id INTO v_id FROM public.offers o
           WHERE o.organization_id = p_organization_id AND lower(o.name) = lower(v_name);
        END IF;
      END IF;
      key := r->>'key'; offer_id := v_id; created := v_new; skip_reason := NULL;
      RETURN NEXT;
    EXCEPTION WHEN OTHERS THEN
      GET STACKED DIAGNOSTICS v_state = RETURNED_SQLSTATE, v_detail = PG_EXCEPTION_DETAIL;
      key := r->>'key'; offer_id := NULL; created := false;
      skip_reason := left('refused:' || v_state || ':' || COALESCE(v_detail, ''), 120);
      RETURN NEXT;
    END;
  END LOOP;
END;
$$;
COMMENT ON FUNCTION public.crm_sync_offers(text, jsonb) IS
  '503 (P1 S9): remote products as offers. New: matched by name (the offer found is left as it is), else made with source crm_sync. Linked: price, currency and active when the row carries them; never renamed.';

CREATE OR REPLACE FUNCTION public.crm_sync_deal_labels(p_organization_id text, p_rows jsonb)
RETURNS TABLE (key text, label_id uuid, created boolean, skip_reason text)
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = public, pg_temp
AS $$
#variable_conflict use_column
DECLARE
  v_rows  jsonb := public.crm_sync_rows(p_organization_id, p_rows);
  r       jsonb;
  v_id    uuid;
  v_new   boolean;
  v_name  text;
  v_state text; v_detail text;
BEGIN
  FOR r IN SELECT value FROM jsonb_array_elements(v_rows) LOOP
    v_id := NULL; v_new := false;
    BEGIN
      v_name := btrim(left(btrim(r->>'name'), 40));
      INSERT INTO public.deal_labels (organization_id, name, color, source)
      VALUES (p_organization_id, v_name,
              CASE WHEN lower(r->>'color') ~ '^#[0-9a-f]{6}$' THEN lower(r->>'color') END, 'crm_sync')
      ON CONFLICT (organization_id, (lower(name))) DO NOTHING
      RETURNING id INTO v_id;
      v_new := v_id IS NOT NULL;
      IF v_id IS NULL THEN
        SELECT l.id INTO v_id FROM public.deal_labels l
         WHERE l.organization_id = p_organization_id AND lower(l.name) = lower(v_name);
      END IF;
      key := r->>'key'; label_id := v_id; created := v_new; skip_reason := NULL;
      RETURN NEXT;
    EXCEPTION WHEN OTHERS THEN
      GET STACKED DIAGNOSTICS v_state = RETURNED_SQLSTATE, v_detail = PG_EXCEPTION_DETAIL;
      key := r->>'key'; label_id := NULL; created := false;
      skip_reason := left('refused:' || v_state || ':' || COALESCE(v_detail, ''), 120);
      RETURN NEXT;
    END;
  END LOOP;
END;
$$;
COMMENT ON FUNCTION public.crm_sync_deal_labels(text, jsonb) IS
  '503 (P1 S10): remote deal labels matched by name, else made with source crm_sync.';

-- ------------------------------------------------------------
-- 4. S11: deals. The remote wins on what it sends (D6); these writes never pass project_contact_to_crm_deal, so the
--    D33 guard (474), which is for Sellton's automation, does not see them.
--    Create: source_kind crm_sync, follow-ups off (D17), closed_by crm_sync when won or lost, and the link (so a pull
--    that stops before its own link write updates the deal next time instead of making a second).
--    Update: company, pipeline, stage, status, name, currency, amount (only without lines), expected close date, people
--    added, labels replaced, each only when the row carries its key; the owner only when write_owner too (352's trigger
--    moves the open tasks, U6; an unpaired owner empties it, D26). 349 stamps closed_at on a stage change, so the
--    remote's close time is written right after. The close reason of a deal already closed is replaced only by a reason
--    the row has. An absent or null status keeps the deal's (a deal closed in Sellton is not reopened by a short row).
--    With a deal_id the deal must be this connection's: a tombstoned link, a key linked to another deal, or a deal
--    linked to other connections only is refused.
-- ------------------------------------------------------------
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
COMMENT ON FUNCTION public.crm_sync_deals(text, uuid, uuid, jsonb) IS
  '503 (P1 S11): a page of pulled deals created or updated (the remote wins on what it sends, D6: an absent key leaves Sellton''s value), with people, labels and the link of a new deal; quiet, follow-ups off, no outbox row. Skip reasons: company_not_found, pipeline_not_found, stage_not_in_pipeline, bad_status, bad_currency, bad_amount, deal_not_found, deal_not_linked, tombstoned, open_deal_in_pipeline, refused:<sqlstate>:<detail>.';

-- ------------------------------------------------------------
-- 5. S12: lines. The deal's lines become the given set (an unchanged set is left alone; a row without the key lines
--    leaves them, null or [] empties them; inside the set an absent key takes a new line's default); the amount is their sum, once
--    (473's bulk switch); a won deal of a customer gets the owned offers its lines name, once per deal and offer, and
--    a closed deal's record (467) gets the lines. No lines_change row (a pull, not an owner's edit).
-- ------------------------------------------------------------
CREATE OR REPLACE FUNCTION public.crm_sync_deal_lines(p_organization_id text, p_rows jsonb)
RETURNS TABLE (deal_id uuid, lines integer, skip_reason text)
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = public, pg_temp
AS $$
#variable_conflict use_column
DECLARE
  v_rows    jsonb := public.crm_sync_rows(p_organization_id, p_rows);
  r         jsonb;
  v_lines   jsonb;
  v_old     jsonb;
  v_new     jsonb;
  v_deal    public.deals;
  v_count   integer;
  v_sum     numeric;
  v_id      uuid;
  v_touched uuid[] := '{}'::uuid[];
  v_state text; v_detail text;
  v_old_suppress text := current_setting('app.crm_suppress_notifications', true);
BEGIN
  PERFORM set_config('app.crm_suppress_notifications', 'true', true);
  PERFORM set_config('app.crm_actor', 'system', true);
  PERFORM set_config('app.crm_actor_user_id', '', true);
  PERFORM set_config('app.crm_contact_id', '', true);

  FOR r IN SELECT value FROM jsonb_array_elements(v_rows) LOOP
    v_id := NULL; v_deal := NULL;
    BEGIN
      v_id := NULLIF(r->>'deal_id', '')::uuid;
      SELECT * INTO v_deal FROM public.deals d WHERE d.id = v_id AND d.organization_id = p_organization_id FOR UPDATE;
      IF v_deal.id IS NULL THEN
        deal_id := v_id; lines := 0; skip_reason := 'deal_not_found';
        RETURN NEXT; CONTINUE;
      END IF;
      IF NOT r ? 'lines' THEN
        deal_id := v_id; skip_reason := NULL;
        SELECT count(*) INTO lines FROM public.deal_lines l WHERE l.deal_id = v_id;
        RETURN NEXT; CONTINUE;
      END IF;
      v_lines := COALESCE(NULLIF(r->'lines', 'null'::jsonb), '[]'::jsonb);
      IF jsonb_typeof(v_lines) <> 'array' THEN
        deal_id := v_id; lines := 0; skip_reason := 'bad_lines';
        RETURN NEXT; CONTINUE;
      END IF;
      IF jsonb_array_length(v_lines) > 500 THEN
        deal_id := v_id; lines := 0; skip_reason := 'bad_lines';
        RETURN NEXT; CONTINUE;
      END IF;

      -- an offer that is not in this workspace (or deleted since) leaves the line with its name only
      SELECT COALESCE(jsonb_agg(jsonb_build_array(
               o.id, btrim(left(COALESCE(NULLIF(btrim(i.value->>'name'), ''), o.name), 200)),
               COALESCE(NULLIF(i.value->>'quantity', '')::numeric, 1)::numeric(14, 3),
               COALESCE(NULLIF(i.value->>'unit_price', '')::numeric, 0)::numeric(14, 2),
               COALESCE(NULLIF(i.value->>'discount_percent', '')::numeric, 0)::numeric(5, 2),
               i.n - 1) ORDER BY i.n), '[]'::jsonb)
        INTO v_new
      FROM (SELECT e.value, row_number() OVER (ORDER BY COALESCE(NULLIF(e.value->>'position', '')::integer, 0), e.ordinality) AS n
              FROM jsonb_array_elements(v_lines) WITH ORDINALITY AS e(value, ordinality)) i
      LEFT JOIN public.offers o ON o.id = NULLIF(i.value->>'offer_id', '')::uuid AND o.organization_id = p_organization_id;

      SELECT COALESCE(jsonb_agg(jsonb_build_array(l.offer_id, l.name, l.quantity, l.unit_price, l.discount_percent, l.n - 1)
                                ORDER BY l.n), '[]'::jsonb)
        INTO v_old
      FROM (SELECT x.*, row_number() OVER (ORDER BY x.position, x.id) AS n FROM public.deal_lines x WHERE x.deal_id = v_id) l;

      IF v_old IS DISTINCT FROM v_new THEN
        PERFORM set_config('app.crm_lines_bulk', 'on', true);
        DELETE FROM public.deal_lines l WHERE l.deal_id = v_id;
        INSERT INTO public.deal_lines (organization_id, deal_id, offer_id, name, quantity, unit_price, discount_percent, position)
        SELECT p_organization_id, v_id, (n.value->>0)::uuid, n.value->>1, (n.value->>2)::numeric, (n.value->>3)::numeric,
               (n.value->>4)::numeric, (n.value->>5)::integer
        FROM jsonb_array_elements(v_new) AS n(value);
        PERFORM set_config('app.crm_lines_bulk', '', true);

        -- 460's rule, once: with lines the amount is their sum; with none it stays as it was.
        SELECT count(*), round(COALESCE(sum(l.quantity * l.unit_price * (1 - l.discount_percent / 100)), 0), 2)
          INTO v_count, v_sum FROM public.deal_lines l WHERE l.deal_id = v_id;
        IF v_count > 0 THEN
          UPDATE public.deals d SET amount = v_sum WHERE d.id = v_id AND d.amount IS DISTINCT FROM v_sum;
        END IF;

        -- 465 marks owned offers when the deal is won; a pulled deal is won before its lines arrive.
        IF v_deal.stage = 'WON' THEN
          INSERT INTO public.company_offers (organization_id, company_id, offer_id, deal_id, since, renewal_date, source)
          SELECT DISTINCT ON (l.offer_id) p_organization_id, v_deal.company_id, l.offer_id, v_id,
                 COALESCE(v_deal.closed_at, now())::date,
                 CASE WHEN o.billing = 'recurring' AND o.renewal_months IS NOT NULL
                      THEN (COALESCE(v_deal.closed_at, now())::date + make_interval(months => o.renewal_months))::date END,
                 CASE v_deal.source_kind WHEN 'import' THEN 'import' WHEN 'crm_sync' THEN 'crm_sync' ELSE 'won_deal' END
            FROM public.deal_lines l
            JOIN public.offers o ON o.id = l.offer_id AND o.organization_id = p_organization_id
            JOIN public.companies c ON c.id = v_deal.company_id AND c.is_customer
           WHERE l.deal_id = v_id
             AND NOT EXISTS (SELECT 1 FROM public.company_offers co WHERE co.deal_id = v_id AND co.offer_id = l.offer_id)
           ORDER BY l.offer_id, l.position, l.id
          ON CONFLICT (company_id, offer_id) WHERE ended_at IS NULL DO NOTHING;
        END IF;

        -- 467 wrote the closed deal's record before its lines arrived (and its trigger enqueues the summary as here).
        IF v_deal.closed_at IS NOT NULL THEN
          PERFORM public.write_crm_deal_record(p_organization_id, v_id);
          IF COALESCE(v_deal.source_kind, '') NOT IN ('import', 'crm_sync') THEN
            PERFORM public.crm_enqueue_job(p_organization_id, 'deal_record_summary',
                                           jsonb_build_object('deal_id', v_id), 'deal_record_summary:' || v_id::text, NULL);
          END IF;
        END IF;
        v_touched := v_touched || v_id;
      END IF;

      deal_id := v_id; lines := jsonb_array_length(v_new); skip_reason := NULL;
      RETURN NEXT;
    EXCEPTION WHEN OTHERS THEN
      GET STACKED DIAGNOSTICS v_state = RETURNED_SQLSTATE, v_detail = PG_EXCEPTION_DETAIL;
      deal_id := v_id; lines := 0;
      skip_reason := left('refused:' || v_state || ':' || COALESCE(v_detail, ''), 120);
      RETURN NEXT;
    END;
  END LOOP;

  -- The sweep's clock: the link this deal was last pulled through (no connection in this call).
  UPDATE public.crm_external_ids x SET last_pulled_at = now(), updated_at = now()
   WHERE x.id IN (SELECT DISTINCT ON (y.sellton_id) y.id FROM public.crm_external_ids y
                   WHERE y.organization_id = p_organization_id AND y.object = 'deal' AND y.sellton_id = ANY (v_touched)
                   ORDER BY y.sellton_id, y.last_pulled_at DESC NULLS LAST, y.id);

  PERFORM set_config('app.crm_suppress_notifications', COALESCE(v_old_suppress, ''), true);
END;
$$;
COMMENT ON FUNCTION public.crm_sync_deal_lines(text, jsonb) IS
  '503 (P1 S12): each deal''s lines become the given set (no key lines: left as they are); the amount is their sum, owned offers of a won deal and a closed deal''s record follow. Skip reasons: deal_not_found, bad_lines, refused:<sqlstate>:<detail>.';

-- ------------------------------------------------------------
-- 6. Customers by a mapped label (D8 as the A to Z plan 7.4 changed it: Sellton's status is the truth, the label one
--    more source). A customer stays as it is; a company a person took out of the customers (customer_ended_at) is not
--    put back by a label.
-- ------------------------------------------------------------
CREATE OR REPLACE FUNCTION public.crm_sync_company_customers(p_organization_id text, p_company_ids uuid[])
RETURNS integer
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = public, pg_temp
AS $$
DECLARE
  v_ids uuid[];
BEGIN
  IF COALESCE(cardinality(p_company_ids), 0) > 1000 THEN
    RAISE EXCEPTION 'crm_sync_company_customers: at most 1000 companies' USING ERRCODE = '22023', DETAIL = 'bad_rows',
      HINT = jsonb_build_object('max', 1000)::text;
  END IF;
  WITH u AS (
    UPDATE public.companies c
       SET is_customer = true, customer_since = current_date, customer_source = 'crm_sync'
     WHERE c.id = ANY (p_company_ids) AND c.organization_id = p_organization_id
       AND NOT c.is_customer AND c.customer_ended_at IS NULL
    RETURNING c.id
  )
  SELECT COALESCE(array_agg(u.id), '{}'::uuid[]) INTO v_ids FROM u;

  -- the sweep's clock, as in crm_sync_deal_lines
  UPDATE public.crm_external_ids x SET last_pulled_at = now(), updated_at = now()
   WHERE x.id IN (SELECT DISTINCT ON (y.sellton_id) y.id FROM public.crm_external_ids y
                   WHERE y.organization_id = p_organization_id AND y.object = 'company' AND y.sellton_id = ANY (v_ids)
                   ORDER BY y.sellton_id, y.last_pulled_at DESC NULLS LAST, y.id);
  RETURN cardinality(v_ids);
END;
$$;
COMMENT ON FUNCTION public.crm_sync_company_customers(text, uuid[]) IS
  '503 (D8): companies with a label mapped as customer become customers (source crm_sync); customers, and companies whose customer status a person ended, stay as they are. Returns how many changed.';

-- ------------------------------------------------------------
-- 7. Service role only
-- ------------------------------------------------------------
DO $$
DECLARE
  v_fn text;
BEGIN
  FOREACH v_fn IN ARRAY ARRAY[
    'crm_sync_rows(text, jsonb)', 'crm_provider_display_name(text)', 'crm_sync_pipelines(text, jsonb, uuid)', 'crm_sync_pipeline_stages(text, jsonb)',
    'crm_sync_offers(text, jsonb)', 'crm_sync_deal_labels(text, jsonb)', 'crm_sync_deals(text, uuid, uuid, jsonb)',
    'crm_sync_deal_lines(text, jsonb)', 'crm_sync_company_customers(text, uuid[])']
  LOOP
    EXECUTE format('REVOKE ALL ON FUNCTION public.%s FROM PUBLIC, anon, authenticated', v_fn);
    EXECUTE format('GRANT EXECUTE ON FUNCTION public.%s TO service_role', v_fn);
  END LOOP;
END $$;
