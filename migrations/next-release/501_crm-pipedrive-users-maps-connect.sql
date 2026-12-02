-- ============================================================
-- Migration: 501_crm-pipedrive-users-maps-connect
-- Date:      2026-12-02
-- Purpose:   PLAN_SELLTON_CRM_AND_CONNECTORS_A_TO_Z_2026_11_30 sections 7.2 and 7.4, tasks I-7 and I-9;
--            PLAN_PIPEDRIVE_FULL_SYNC_2026_11_30 4.1 to 4.3 (U1 to U12, D8, D23, D25, D30 to D32, D34, D37, D38);
--            docs/CONTRACT_CRM.md section 9.4. Lane P2's gaps G1 to G9 and G20 and lane P1's S1 to S6, accepted by the
--            main session 2026-12-02 (PR A of three).
--              1. crm_user_pairs: one row per remote user of a connection, paired or not (S1). The admin's two writes:
--                 crm_set_user_pair and crm_confirm_proposed_pairs.
--              2. crm_external_ids: remote_owner_id, owner_frozen_at (S2, D32), tombstoned_at (D23), archived_remote_at.
--              3. Tombstones: deleting a company, contact or deal stamps tombstoned_at on its pipedrive or hubspot links
--                 (csv links are 485's undo's); a failure is a WARNING and never blocks the delete.
--              4. Owners through the resolver (S3, D31): crm_insert_companies takes assigned_to_user_id;
--                 crm_update_companies and crm_update_contacts fill an EMPTY owner only; a user who is not a member is
--                 ignored. crm_apply_owner_pair (S4, U10) and crm_clear_owner_pair (S5, U5).
--              5. crm_field_maps (D8, D34, the LinkedIn fields, lost reasons, labels) and crm_set_field_maps.
--              6. Connect, reconnect, pause, disconnect (D37, D38): crm_connect, crm_set_connection_secret,
--                 crm_set_connection_settings, crm_set_connection_paused, crm_disconnect, crm_clear_connection_secret;
--                 remote_metadata and metadata_read_at on crm_connections (G20) with crm_set_remote_metadata.
--              7. crm_sync_issues: eleven more kinds (S6 and G8) and resolved_at; crm_sync_issue_counts,
--                 crm_sync_issue_page.
--              8. crm_api_budget and crm_budget_spend (D25).
--              9. crm_jobs kind sync_metadata (users and metadata read at connect, before the first import).
-- Projects:  selltonai-database/supabase (owner); selltonai-modal sellton_api/services/crm_connect (lane P1: users.py,
--            store.py) and selltonai api/crm-connect/pipedrive/* (lane P2, I-9) call these with the service role.
-- Contract:  Additive. Three new tables; four columns on crm_external_ids, two on crm_connections, one on
--            crm_sync_issues; two check constraints widened; three resolver functions replaced (owner fill only;
--            482's behaviour otherwise unchanged); new functions. Service role only, RLS on, no policies.
-- Depends:   349 (deals), 480, 481, 482.
-- Rollback:  rollback/501_crm-pipedrive-users-maps-connect.rollback.sql
-- ============================================================

SET LOCAL lock_timeout = '10s';

-- ------------------------------------------------------------
-- 1. crm_user_pairs
-- ------------------------------------------------------------
CREATE TABLE IF NOT EXISTS public.crm_user_pairs (
  id              uuid PRIMARY KEY DEFAULT gen_random_uuid(),
  organization_id text NOT NULL REFERENCES public.organization(id) ON DELETE CASCADE,
  connection_id   uuid NOT NULL REFERENCES public.crm_connections(id) ON DELETE CASCADE,
  remote_user_id  text NOT NULL CHECK (length(remote_user_id) BETWEEN 1 AND 300),
  name            text,
  email           text,
  remote_active   boolean NOT NULL DEFAULT true,
  remote_is_admin boolean,
  sellton_user_id text REFERENCES public."user"(id) ON DELETE SET NULL,
  proposed_by     text CHECK (proposed_by IS NULL OR proposed_by IN ('email', 'hand')),
  confirmed_by    text,
  confirmed_at    timestamptz,
  use_for_push    boolean NOT NULL DEFAULT false,
  last_seen_at    timestamptz NOT NULL DEFAULT now(),
  created_at      timestamptz NOT NULL DEFAULT now(),
  updated_at      timestamptz NOT NULL DEFAULT now(),
  CONSTRAINT crm_user_pairs_connection_remote_key UNIQUE (connection_id, remote_user_id),
  CONSTRAINT crm_user_pairs_push_needs_pair CHECK (
    NOT use_for_push OR (sellton_user_id IS NOT NULL AND confirmed_at IS NOT NULL))
);

COMMENT ON TABLE public.crm_user_pairs IS
  'A remote CRM user and the Sellton member it is paired with (Pipedrive plan 4.1). States: no sellton_user_id and no confirmed_at = not decided; sellton_user_id without confirmed_at = proposed; both = paired; confirmed_at without sellton_user_id = the admin said "no Sellton member" (U1).';
COMMENT ON COLUMN public.crm_user_pairs.use_for_push IS
  'D30: the one remote user a member pushes as; several remote users may pair to one member.';

CREATE UNIQUE INDEX IF NOT EXISTS uq_crm_user_pairs_push_owner
  ON public.crm_user_pairs (connection_id, sellton_user_id) WHERE use_for_push;
CREATE INDEX IF NOT EXISTS idx_crm_user_pairs_org ON public.crm_user_pairs (organization_id);

-- ------------------------------------------------------------
-- 2. crm_external_ids: owners, frozen owner sync, tombstones, archived
-- ------------------------------------------------------------
ALTER TABLE public.crm_external_ids
  ADD COLUMN IF NOT EXISTS remote_owner_id    text,
  ADD COLUMN IF NOT EXISTS owner_frozen_at    timestamptz,
  ADD COLUMN IF NOT EXISTS tombstoned_at      timestamptz,
  ADD COLUMN IF NOT EXISTS archived_remote_at timestamptz;

COMMENT ON COLUMN public.crm_external_ids.remote_owner_id IS
  'The record''s owner as the remote says, kept when unpaired ("Owner in Pipedrive: Anna K.", U1); U10 reads it.';
COMMENT ON COLUMN public.crm_external_ids.owner_frozen_at IS
  'D32: owner sync frozen for this record (U2, U7); a pull then never moves the Sellton owner.';
COMMENT ON COLUMN public.crm_external_ids.tombstoned_at IS
  'D23: the Sellton record was deleted; no later pull recreates it and nothing is deleted in the remote.';

CREATE INDEX IF NOT EXISTS idx_crm_external_ids_connection_owner
  ON public.crm_external_ids (connection_id, remote_owner_id) WHERE remote_owner_id IS NOT NULL;

-- ------------------------------------------------------------
-- 3. Tombstones on a Sellton deletion
-- ------------------------------------------------------------
CREATE OR REPLACE FUNCTION public.crm_tombstone_links()
RETURNS trigger
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = public, pg_temp
AS $$
BEGIN
  BEGIN
    UPDATE public.crm_external_ids x
       SET tombstoned_at = now(), updated_at = now()
      FROM old_rows o, public.crm_connections c
     WHERE x.organization_id = o.organization_id
       AND x.object = TG_ARGV[0]
       AND x.sellton_id = o.id
       AND x.tombstoned_at IS NULL
       AND c.id = x.connection_id
       AND c.provider IN ('pipedrive', 'hubspot');
  EXCEPTION WHEN OTHERS THEN
    RAISE WARNING 'crm_tombstone_links(%): % %', TG_ARGV[0], SQLSTATE, SQLERRM;
  END;
  RETURN NULL;
END;
$$;
REVOKE ALL ON FUNCTION public.crm_tombstone_links() FROM PUBLIC, anon, authenticated;

DROP TRIGGER IF EXISTS trg_crm_tombstone_company_links ON public.companies;
CREATE TRIGGER trg_crm_tombstone_company_links
  AFTER DELETE ON public.companies REFERENCING OLD TABLE AS old_rows
  FOR EACH STATEMENT EXECUTE FUNCTION public.crm_tombstone_links('company');
DROP TRIGGER IF EXISTS trg_crm_tombstone_contact_links ON public.contacts;
CREATE TRIGGER trg_crm_tombstone_contact_links
  AFTER DELETE ON public.contacts REFERENCING OLD TABLE AS old_rows
  FOR EACH STATEMENT EXECUTE FUNCTION public.crm_tombstone_links('person');
DROP TRIGGER IF EXISTS trg_crm_tombstone_deal_links ON public.deals;
CREATE TRIGGER trg_crm_tombstone_deal_links
  AFTER DELETE ON public.deals REFERENCING OLD TABLE AS old_rows
  FOR EACH STATEMENT EXECUTE FUNCTION public.crm_tombstone_links('deal');

-- ------------------------------------------------------------
-- 4. Owners through the resolver (S3) and the owner pair writes (S4, S5)
-- ------------------------------------------------------------
-- A user id that is a member of the workspace, else NULL (S3: ignored, not refused).
CREATE OR REPLACE FUNCTION public.crm_member_or_null(p_organization_id text, p_user_id text)
RETURNS text
LANGUAGE sql
STABLE
SECURITY DEFINER
SET search_path = public, pg_temp
AS $$
  SELECT uo.user_id FROM public.user_organizations uo
   WHERE uo.organization_id = p_organization_id AND uo.user_id = NULLIF(btrim(p_user_id), '')
   LIMIT 1
$$;
REVOKE ALL ON FUNCTION public.crm_member_or_null(text, text) FROM PUBLIC, anon, authenticated;
GRANT EXECUTE ON FUNCTION public.crm_member_or_null(text, text) TO service_role;

CREATE OR REPLACE FUNCTION public.crm_insert_companies(
  p_organization_id text,
  p_rows            jsonb
) RETURNS TABLE (key text, id uuid, created boolean)
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = public, pg_temp
AS $$
DECLARE
  r       jsonb;
  v_id    uuid;
  v_name  text;
BEGIN
  IF p_organization_id IS NULL OR p_rows IS NULL OR jsonb_typeof(p_rows) <> 'array'
     OR jsonb_array_length(p_rows) > 1000 THEN
    RAISE EXCEPTION 'crm_insert_companies: workspace and an array of at most 1000 rows are required'
      USING ERRCODE = '22023';
  END IF;
  IF NOT EXISTS (SELECT 1 FROM public.organization o WHERE o.id = p_organization_id) THEN
    RAISE EXCEPTION 'crm_insert_companies: no such workspace' USING ERRCODE = 'P0002';
  END IF;

  FOR r IN SELECT value FROM jsonb_array_elements(p_rows) LOOP
    v_name := NULLIF(btrim(r->>'name'), '');
    IF v_name IS NULL THEN
      RAISE EXCEPTION 'crm_insert_companies: a company needs a name' USING ERRCODE = '22023';
    END IF;
    v_id := NULL;
    INSERT INTO public.companies (organization_id, name, website, linkedin_url, location, processing_status,
                                  blocked_by_icp, icp_score, assigned_to_user_id, updated_at)
    VALUES (p_organization_id, v_name, NULLIF(r->>'website', ''), NULLIF(r->>'linkedin_url', ''),
            NULLIF(r->>'location', ''), 'imported', false,
            jsonb_build_object('total_score', 100, 'tier', 'A', 'skipped', true, 'source', 'crm_import',
                               'calculated_at', now()),
            public.crm_member_or_null(p_organization_id, r->>'assigned_to_user_id'),
            now())
    ON CONFLICT (organization_id, name) DO NOTHING
    RETURNING companies.id INTO v_id;

    IF v_id IS NOT NULL THEN
      key := r->>'key'; id := v_id; created := true;
    ELSE
      key := r->>'key'; created := false;
      SELECT c.id INTO id FROM public.companies c WHERE c.organization_id = p_organization_id AND c.name = v_name;
    END IF;
    RETURN NEXT;
  END LOOP;
END;
$$;

CREATE OR REPLACE FUNCTION public.crm_update_companies(
  p_organization_id text,
  p_rows            jsonb
) RETURNS jsonb
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = public, pg_temp
AS $$
DECLARE
  v_count integer;
BEGIN
  IF p_rows IS NULL OR jsonb_typeof(p_rows) <> 'array' OR jsonb_array_length(p_rows) > 1000 THEN
    RAISE EXCEPTION 'crm_update_companies: rows must be an array of at most 1000' USING ERRCODE = '22023';
  END IF;

  UPDATE public.companies c
     SET website = CASE WHEN r.v ? 'website' THEN NULLIF(r.v->>'website', '') ELSE c.website END,
         linkedin_url = CASE WHEN r.v ? 'linkedin_url' THEN NULLIF(r.v->>'linkedin_url', '') ELSE c.linkedin_url END,
         location = CASE WHEN r.v ? 'location' THEN NULLIF(r.v->>'location', '') ELSE c.location END,
         -- D31: an owner only fills an empty one
         assigned_to_user_id = CASE WHEN c.assigned_to_user_id IS NULL
                                    THEN public.crm_member_or_null(p_organization_id, r.v->>'assigned_to_user_id')
                                    ELSE c.assigned_to_user_id END,
         updated_at = now()
    FROM jsonb_array_elements(p_rows) AS r(v)
   WHERE c.id = (r.v->>'id')::uuid
     AND c.organization_id = p_organization_id;
  GET DIAGNOSTICS v_count = ROW_COUNT;
  RETURN jsonb_build_object('updated', v_count);
END;
$$;

CREATE OR REPLACE FUNCTION public.crm_update_contacts(
  p_organization_id text,
  p_rows            jsonb
) RETURNS jsonb
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = public, pg_temp
AS $$
DECLARE
  v_count integer;
BEGIN
  IF p_rows IS NULL OR jsonb_typeof(p_rows) <> 'array' OR jsonb_array_length(p_rows) > 1000 THEN
    RAISE EXCEPTION 'crm_update_contacts: rows must be an array of at most 1000' USING ERRCODE = '22023';
  END IF;

  UPDATE public.contacts ct
     -- name is never written (a 'name' key is ignored); first and last name only fill an empty field
     SET firstname = CASE WHEN NULLIF(btrim(ct.firstname), '') IS NULL
                          THEN COALESCE(NULLIF(btrim(r.v->>'firstname'), ''), ct.firstname) ELSE ct.firstname END,
         lastname = CASE WHEN NULLIF(btrim(ct.lastname), '') IS NULL
                         THEN COALESCE(NULLIF(btrim(r.v->>'lastname'), ''), ct.lastname) ELSE ct.lastname END,
         email = CASE WHEN r.v ? 'email' AND NULLIF(btrim(r.v->>'email'), '') IS NOT NULL
                      THEN lower(btrim(r.v->>'email')) ELSE ct.email END,
         linkedin_url = CASE WHEN r.v ? 'linkedin_url' THEN NULLIF(r.v->>'linkedin_url', '') ELSE ct.linkedin_url END,
         phone = CASE WHEN r.v ? 'phone' THEN NULLIF(r.v->>'phone', '') ELSE ct.phone END,
         headline = CASE WHEN r.v ? 'headline' THEN NULLIF(r.v->>'headline', '') ELSE ct.headline END,
         do_not_contact = ct.do_not_contact OR COALESCE((r.v->>'do_not_contact')::boolean, false),
         -- D31: an owner only fills an empty one
         assigned_to_user_id = CASE WHEN ct.assigned_to_user_id IS NULL
                                    THEN public.crm_member_or_null(p_organization_id, r.v->>'assigned_to_user_id')
                                    ELSE ct.assigned_to_user_id END,
         updated_at = now()
    FROM jsonb_array_elements(p_rows) AS r(v)
   WHERE ct.id = (r.v->>'id')::uuid
     AND ct.organization_id = p_organization_id;
  GET DIAGNOSTICS v_count = ROW_COUNT;
  RETURN jsonb_build_object('updated', v_count);
END;
$$;

-- The connection of this workspace, else P0002 (every function below starts with it).
CREATE OR REPLACE FUNCTION public.crm_connection_of(p_organization_id text, p_connection_id uuid)
RETURNS public.crm_connections
LANGUAGE plpgsql
STABLE
SECURITY DEFINER
SET search_path = public, pg_temp
AS $$
DECLARE
  v public.crm_connections;
BEGIN
  SELECT * INTO v FROM public.crm_connections c
   WHERE c.id = p_connection_id AND c.organization_id = p_organization_id;
  IF v.id IS NULL THEN
    RAISE EXCEPTION 'crm: no such connection in this workspace' USING ERRCODE = 'P0002', DETAIL = 'connection_not_found';
  END IF;
  RETURN v;
END;
$$;
REVOKE ALL ON FUNCTION public.crm_connection_of(text, uuid) FROM PUBLIC, anon, authenticated;
GRANT EXECUTE ON FUNCTION public.crm_connection_of(text, uuid) TO service_role;

-- S4 (U10): records of this connection whose remote owner is this remote user, owner sync not frozen and the Sellton
-- owner empty, get the member. Deals open and closed. Quiet: no bell per record.
CREATE OR REPLACE FUNCTION public.crm_apply_owner_pair(
  p_organization_id text,
  p_connection_id   uuid,
  p_remote_user_id  text,
  p_sellton_user_id text
) RETURNS jsonb
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = public, pg_temp
AS $$
DECLARE
  v_companies integer; v_contacts integer; v_deals integer;
  v_old_suppress text := current_setting('app.crm_suppress_notifications', true);
BEGIN
  PERFORM public.crm_connection_of(p_organization_id, p_connection_id);
  IF public.crm_member_or_null(p_organization_id, p_sellton_user_id) IS NULL THEN
    RAISE EXCEPTION 'crm_apply_owner_pair: the user is not a member of this workspace'
      USING ERRCODE = '23514', DETAIL = 'member_not_in_workspace';
  END IF;
  PERFORM set_config('app.crm_suppress_notifications', 'true', true);

  WITH u AS (
    UPDATE public.companies c SET assigned_to_user_id = p_sellton_user_id, updated_at = now()
      FROM public.crm_external_ids x
     WHERE x.connection_id = p_connection_id AND x.organization_id = p_organization_id AND x.object = 'company'
       AND x.remote_owner_id = p_remote_user_id AND x.owner_frozen_at IS NULL AND x.tombstoned_at IS NULL
       AND c.id = x.sellton_id AND c.organization_id = p_organization_id AND c.assigned_to_user_id IS NULL
    RETURNING x.id AS link_id
  )
  UPDATE public.crm_external_ids l SET last_pulled_at = now(), updated_at = now() FROM u WHERE l.id = u.link_id;
  GET DIAGNOSTICS v_companies = ROW_COUNT;

  WITH u AS (
    UPDATE public.contacts ct SET assigned_to_user_id = p_sellton_user_id, updated_at = now()
      FROM public.crm_external_ids x
     WHERE x.connection_id = p_connection_id AND x.organization_id = p_organization_id AND x.object = 'person'
       AND x.remote_owner_id = p_remote_user_id AND x.owner_frozen_at IS NULL AND x.tombstoned_at IS NULL
       AND ct.id = x.sellton_id AND ct.organization_id = p_organization_id AND ct.assigned_to_user_id IS NULL
    RETURNING x.id AS link_id
  )
  UPDATE public.crm_external_ids l SET last_pulled_at = now(), updated_at = now() FROM u WHERE l.id = u.link_id;
  GET DIAGNOSTICS v_contacts = ROW_COUNT;

  WITH u AS (
    UPDATE public.deals d SET owner_user_id = p_sellton_user_id
      FROM public.crm_external_ids x
     WHERE x.connection_id = p_connection_id AND x.organization_id = p_organization_id AND x.object = 'deal'
       AND x.remote_owner_id = p_remote_user_id AND x.owner_frozen_at IS NULL AND x.tombstoned_at IS NULL
       AND d.id = x.sellton_id AND d.organization_id = p_organization_id AND d.owner_user_id IS NULL
    RETURNING x.id AS link_id
  )
  UPDATE public.crm_external_ids l SET last_pulled_at = now(), updated_at = now() FROM u WHERE l.id = u.link_id;
  GET DIAGNOSTICS v_deals = ROW_COUNT;

  PERFORM set_config('app.crm_suppress_notifications', COALESCE(v_old_suppress, ''), true);
  RETURN jsonb_build_object('companies', v_companies, 'contacts', v_contacts, 'deals', v_deals);
END;
$$;

-- S5 (U5): a member removed from the workspace: records linked to this connection whose owner is that user get an
-- empty owner. Nothing else.
CREATE OR REPLACE FUNCTION public.crm_clear_owner_pair(
  p_organization_id text,
  p_connection_id   uuid,
  p_sellton_user_id text
) RETURNS jsonb
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = public, pg_temp
AS $$
DECLARE
  v_companies integer; v_contacts integer; v_deals integer;
  v_old_suppress text := current_setting('app.crm_suppress_notifications', true);
BEGIN
  PERFORM public.crm_connection_of(p_organization_id, p_connection_id);
  IF NULLIF(btrim(p_sellton_user_id), '') IS NULL THEN
    RAISE EXCEPTION 'crm_clear_owner_pair: a user is required' USING ERRCODE = '22023';
  END IF;
  PERFORM set_config('app.crm_suppress_notifications', 'true', true);

  WITH u AS (
    UPDATE public.companies c SET assigned_to_user_id = NULL, updated_at = now()
      FROM public.crm_external_ids x
     WHERE x.connection_id = p_connection_id AND x.organization_id = p_organization_id AND x.object = 'company'
       AND c.id = x.sellton_id AND c.organization_id = p_organization_id AND c.assigned_to_user_id = p_sellton_user_id
    RETURNING x.id AS link_id
  )
  UPDATE public.crm_external_ids l SET last_pulled_at = now(), updated_at = now() FROM u WHERE l.id = u.link_id;
  GET DIAGNOSTICS v_companies = ROW_COUNT;

  WITH u AS (
    UPDATE public.contacts ct SET assigned_to_user_id = NULL, updated_at = now()
      FROM public.crm_external_ids x
     WHERE x.connection_id = p_connection_id AND x.organization_id = p_organization_id AND x.object = 'person'
       AND ct.id = x.sellton_id AND ct.organization_id = p_organization_id AND ct.assigned_to_user_id = p_sellton_user_id
    RETURNING x.id AS link_id
  )
  UPDATE public.crm_external_ids l SET last_pulled_at = now(), updated_at = now() FROM u WHERE l.id = u.link_id;
  GET DIAGNOSTICS v_contacts = ROW_COUNT;

  WITH u AS (
    UPDATE public.deals d SET owner_user_id = NULL
      FROM public.crm_external_ids x
     WHERE x.connection_id = p_connection_id AND x.organization_id = p_organization_id AND x.object = 'deal'
       AND d.id = x.sellton_id AND d.organization_id = p_organization_id AND d.owner_user_id = p_sellton_user_id
    RETURNING x.id AS link_id
  )
  UPDATE public.crm_external_ids l SET last_pulled_at = now(), updated_at = now() FROM u WHERE l.id = u.link_id;
  GET DIAGNOSTICS v_deals = ROW_COUNT;

  PERFORM set_config('app.crm_suppress_notifications', COALESCE(v_old_suppress, ''), true);
  RETURN jsonb_build_object('companies', v_companies, 'contacts', v_contacts, 'deals', v_deals);
END;
$$;

-- The admin pairs one remote user (U3): a member, or NULL for "no Sellton member" (U1). The member's first pair on
-- this connection becomes its push owner (D30). A new member pair is applied to records with an empty owner (U10).
CREATE OR REPLACE FUNCTION public.crm_set_user_pair(
  p_organization_id text,
  p_connection_id   uuid,
  p_remote_user_id  text,
  p_sellton_user_id text,
  p_actor_user_id   text
) RETURNS public.crm_user_pairs
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = public, pg_temp
AS $$
DECLARE
  v_user text := NULLIF(btrim(p_sellton_user_id), '');
  v_row  public.crm_user_pairs;
BEGIN
  PERFORM public.crm_connection_of(p_organization_id, p_connection_id);
  IF v_user IS NOT NULL AND public.crm_member_or_null(p_organization_id, v_user) IS NULL THEN
    RAISE EXCEPTION 'crm_set_user_pair: the user is not a member of this workspace'
      USING ERRCODE = '23514', DETAIL = 'member_not_in_workspace';
  END IF;
  -- one writer per connection at a time, so two admins cannot both make a member's push owner
  PERFORM pg_advisory_xact_lock(hashtext('crm_user_pairs:' || p_connection_id::text));

  UPDATE public.crm_user_pairs p
     SET sellton_user_id = v_user,
         proposed_by = 'hand',
         confirmed_by = NULLIF(btrim(p_actor_user_id), ''),
         confirmed_at = now(),
         use_for_push = v_user IS NOT NULL AND (
           (p.use_for_push AND p.sellton_user_id IS NOT DISTINCT FROM v_user)
           OR NOT EXISTS (SELECT 1 FROM public.crm_user_pairs o
                           WHERE o.connection_id = p_connection_id AND o.sellton_user_id = v_user
                             AND o.use_for_push AND o.id <> p.id)),
         updated_at = now()
   WHERE p.connection_id = p_connection_id AND p.organization_id = p_organization_id
     AND p.remote_user_id = p_remote_user_id
  RETURNING * INTO v_row;
  IF v_row.id IS NULL THEN
    RAISE EXCEPTION 'crm_set_user_pair: no such remote user' USING ERRCODE = 'P0002', DETAIL = 'remote_user_not_found';
  END IF;
  IF v_user IS NOT NULL THEN
    PERFORM public.crm_apply_owner_pair(p_organization_id, p_connection_id, p_remote_user_id, v_user);
  END IF;
  RETURN v_row;
END;
$$;

-- "Confirm all matches": every proposal of the connection whose member is still in the workspace.
CREATE OR REPLACE FUNCTION public.crm_confirm_proposed_pairs(
  p_organization_id text,
  p_connection_id   uuid,
  p_actor_user_id   text
) RETURNS integer
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = public, pg_temp
AS $$
DECLARE
  r record;
  n integer := 0;
BEGIN
  PERFORM public.crm_connection_of(p_organization_id, p_connection_id);
  FOR r IN
    SELECT p.remote_user_id, p.sellton_user_id FROM public.crm_user_pairs p
     WHERE p.connection_id = p_connection_id AND p.organization_id = p_organization_id
       AND p.sellton_user_id IS NOT NULL AND p.confirmed_at IS NULL
     ORDER BY p.created_at, p.remote_user_id
  LOOP
    IF public.crm_member_or_null(p_organization_id, r.sellton_user_id) IS NOT NULL THEN
      PERFORM public.crm_set_user_pair(p_organization_id, p_connection_id, r.remote_user_id, r.sellton_user_id,
                                       p_actor_user_id);
      n := n + 1;
    END IF;
  END LOOP;
  RETURN n;
END;
$$;

-- ------------------------------------------------------------
-- 5. crm_field_maps
-- ------------------------------------------------------------
CREATE TABLE IF NOT EXISTS public.crm_field_maps (
  id              bigint GENERATED ALWAYS AS IDENTITY PRIMARY KEY,
  organization_id text NOT NULL REFERENCES public.organization(id) ON DELETE CASCADE,
  connection_id   uuid NOT NULL REFERENCES public.crm_connections(id) ON DELETE CASCADE,
  object          text NOT NULL,
  map_kind        text NOT NULL,
  remote_key      text NOT NULL CHECK (length(remote_key) BETWEEN 1 AND 300),
  remote_value    text CHECK (remote_value IS NULL OR length(remote_value) <= 300),
  sellton_key     text CHECK (sellton_key IS NULL OR length(sellton_key) <= 300),
  direction       text NOT NULL DEFAULT 'pull',
  wins            text NOT NULL DEFAULT 'remote',
  created_by      text,
  created_at      timestamptz NOT NULL DEFAULT now(),
  updated_at      timestamptz NOT NULL DEFAULT now(),
  CONSTRAINT crm_field_maps_object_check CHECK (object IN (
    'user', 'company', 'person', 'pipeline', 'stage', 'offer', 'deal', 'deal_line', 'note', 'activity', 'label',
    'close_reason')),
  CONSTRAINT crm_field_maps_kind_check CHECK (map_kind IN (
    'field', 'customer_label', 'do_not_contact', 'linkedin_field', 'activity_kind', 'close_reason', 'label')),
  CONSTRAINT crm_field_maps_direction_check CHECK (direction IN ('pull', 'push', 'both')),
  CONSTRAINT crm_field_maps_wins_check CHECK (wins IN ('remote', 'sellton'))
);

COMMENT ON TABLE public.crm_field_maps IS
  'Per connection: field (Sellton field to remote key, direction, who wins; C63, D6), customer_label (D8: a remote label option that means customer), do_not_contact (D34: the remote field and value Sellton sets), linkedin_field, activity_kind (D19, later), close_reason (a remote lost reason to a Sellton close reason id; NULL = other), label (a remote deal label to a Sellton label id; NULL = create). Stages are links (D12), not maps.';

CREATE UNIQUE INDEX IF NOT EXISTS uq_crm_field_maps_key
  ON public.crm_field_maps (connection_id, object, map_kind, remote_key, COALESCE(remote_value, ''));

-- One map kind replaced whole: p_rows [{object, remote_key, remote_value, sellton_key, direction, wins}].
CREATE OR REPLACE FUNCTION public.crm_set_field_maps(
  p_organization_id text,
  p_connection_id   uuid,
  p_map_kind        text,
  p_rows            jsonb,
  p_actor_user_id   text
) RETURNS integer
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = public, pg_temp
AS $$
DECLARE
  n integer;
BEGIN
  PERFORM public.crm_connection_of(p_organization_id, p_connection_id);
  IF p_rows IS NULL OR jsonb_typeof(p_rows) <> 'array' OR jsonb_array_length(p_rows) > 1000 THEN
    RAISE EXCEPTION 'crm_set_field_maps: rows must be an array of at most 1000' USING ERRCODE = '22023';
  END IF;
  DELETE FROM public.crm_field_maps m
   WHERE m.connection_id = p_connection_id AND m.organization_id = p_organization_id AND m.map_kind = p_map_kind;
  INSERT INTO public.crm_field_maps (organization_id, connection_id, object, map_kind, remote_key, remote_value,
                                     sellton_key, direction, wins, created_by)
  SELECT p_organization_id, p_connection_id, r->>'object', p_map_kind, r->>'remote_key',
         NULLIF(r->>'remote_value', ''), NULLIF(r->>'sellton_key', ''), COALESCE(NULLIF(r->>'direction', ''), 'pull'),
         COALESCE(NULLIF(r->>'wins', ''), 'remote'), NULLIF(btrim(p_actor_user_id), '')
    FROM jsonb_array_elements(p_rows) r;
  GET DIAGNOSTICS n = ROW_COUNT;
  RETURN n;
END;
$$;

-- ------------------------------------------------------------
-- 6. Connect, reconnect, pause, disconnect; the remote's metadata (G20)
-- ------------------------------------------------------------
ALTER TABLE public.crm_connections
  ADD COLUMN IF NOT EXISTS remote_metadata  jsonb,
  ADD COLUMN IF NOT EXISTS metadata_read_at timestamptz;

COMMENT ON COLUMN public.crm_connections.remote_metadata IS
  'Written by the sync_metadata job (at connect and daily): {filters, fields {company, person, deal}, company_label_options, lost_reasons, deal_labels, activity_kinds}. The maps screen reads it. A column, not settings, so a refresh never races an admin''s save.';

-- The keys an admin's screen may write into settings (contract 9.4); others are the engine's.
CREATE OR REPLACE FUNCTION public.crm_connection_admin_keys()
RETURNS text[]
LANGUAGE sql
IMMUTABLE
AS $$ SELECT ARRAY['pull_filter_remote_id', 'pull_pipeline_remote_ids', 'push_pipeline_id', 'watch_signals']::text[] $$;

CREATE OR REPLACE FUNCTION public.crm_connect(
  p_organization_id   text,
  p_provider          text,
  p_remote_account_id text,
  p_auth_type         text,
  p_settings          jsonb,
  p_actor_user_id     text
) RETURNS public.crm_connections
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = public, pg_temp
AS $$
DECLARE
  v public.crm_connections;
  v_settings jsonb := COALESCE(p_settings, '{}'::jsonb);
BEGIN
  IF p_provider NOT IN ('pipedrive', 'hubspot') OR NULLIF(btrim(p_remote_account_id), '') IS NULL
     OR p_auth_type NOT IN ('api_token', 'oauth') OR jsonb_typeof(v_settings) <> 'object' THEN
    RAISE EXCEPTION 'crm_connect: provider, remote account and auth type are required' USING ERRCODE = '22023';
  END IF;
  IF NOT EXISTS (SELECT 1 FROM public.organization o WHERE o.id = p_organization_id) THEN
    RAISE EXCEPTION 'crm_connect: no such workspace' USING ERRCODE = 'P0002';
  END IF;
  PERFORM pg_advisory_xact_lock(hashtext('crm_connect:' || p_organization_id || ':' || p_provider));

  SELECT * INTO v FROM public.crm_connections c
   WHERE c.organization_id = p_organization_id AND c.provider = p_provider AND c.status <> 'disconnected';
  IF v.id IS NOT NULL AND v.remote_account_id IS DISTINCT FROM p_remote_account_id THEN
    RAISE EXCEPTION 'crm_connect: the workspace is connected to another account'
      USING ERRCODE = '55000', DETAIL = 'other_account_connected';
  END IF;
  IF v.id IS NULL THEN
    -- D37: the same remote account connected before: its row (and its links) come back
    SELECT * INTO v FROM public.crm_connections c
     WHERE c.organization_id = p_organization_id AND c.provider = p_provider AND c.status = 'disconnected'
       AND c.remote_account_id = p_remote_account_id
     ORDER BY c.disconnected_at DESC NULLS LAST, c.created_at DESC
     LIMIT 1;
  END IF;

  IF v.id IS NOT NULL THEN
    UPDATE public.crm_connections c
       SET status = 'active', disconnected_at = NULL, auth_type = p_auth_type, last_error = NULL,
           settings = c.settings || v_settings, updated_at = now()
     WHERE c.id = v.id
    RETURNING * INTO v;
  ELSE
    INSERT INTO public.crm_connections (organization_id, provider, status, auth_type, remote_account_id, settings,
                                        created_by)
    VALUES (p_organization_id, p_provider, 'active', p_auth_type, p_remote_account_id, v_settings,
            NULLIF(btrim(p_actor_user_id), ''))
    RETURNING * INTO v;
  END IF;
  RETURN v;
END;
$$;

-- The sealed token (481's format; associated data "<organization_id>:<connection id>:<provider>").
CREATE OR REPLACE FUNCTION public.crm_set_connection_secret(
  p_organization_id   text,
  p_connection_id     uuid,
  p_secret_ciphertext text,
  p_secret_expires_at timestamptz DEFAULT NULL
) RETURNS void
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = public, pg_temp
AS $$
DECLARE
  v public.crm_connections := public.crm_connection_of(p_organization_id, p_connection_id);
BEGIN
  IF v.status = 'disconnected' OR v.provider = 'csv' THEN
    RAISE EXCEPTION 'crm_set_connection_secret: not an open CRM connection'
      USING ERRCODE = '55000', DETAIL = 'connection_not_open';
  END IF;
  UPDATE public.crm_connections c
     SET secret_ciphertext = p_secret_ciphertext, secret_expires_at = p_secret_expires_at,
         status = 'active', last_error = NULL, updated_at = now()
   WHERE c.id = p_connection_id;
END;
$$;

-- Only the admin keys are merged; a NULL value removes the key.
CREATE OR REPLACE FUNCTION public.crm_set_connection_settings(
  p_organization_id text,
  p_connection_id   uuid,
  p_patch           jsonb
) RETURNS jsonb
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = public, pg_temp
AS $$
DECLARE
  v public.crm_connections := public.crm_connection_of(p_organization_id, p_connection_id);
  v_bad text;
  v_settings jsonb;
BEGIN
  IF p_patch IS NULL OR jsonb_typeof(p_patch) <> 'object' THEN
    RAISE EXCEPTION 'crm_set_connection_settings: an object is required' USING ERRCODE = '22023';
  END IF;
  SELECT k INTO v_bad FROM jsonb_object_keys(p_patch) k WHERE k <> ALL (public.crm_connection_admin_keys()) LIMIT 1;
  IF v_bad IS NOT NULL THEN
    RAISE EXCEPTION 'crm_set_connection_settings: key % is not an admin setting', v_bad
      USING ERRCODE = '22023', DETAIL = 'unknown_setting';
  END IF;
  v_settings := jsonb_strip_nulls(v.settings || p_patch);
  UPDATE public.crm_connections c SET settings = v_settings, updated_at = now() WHERE c.id = p_connection_id;
  RETURN v_settings;
END;
$$;

CREATE OR REPLACE FUNCTION public.crm_set_connection_paused(
  p_organization_id text,
  p_connection_id   uuid,
  p_paused          boolean
) RETURNS boolean
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = public, pg_temp
AS $$
BEGIN
  PERFORM public.crm_connection_of(p_organization_id, p_connection_id);
  UPDATE public.crm_connections c SET paused = COALESCE(p_paused, false), updated_at = now()
   WHERE c.id = p_connection_id AND c.status <> 'disconnected';
  RETURN COALESCE(p_paused, false);
END;
$$;

-- D37, D38: the row is kept (links stay on it), waiting jobs of the connection end as failed 'disconnected'. The
-- secret stays until crm_clear_connection_secret (the webhooks are deleted with it first, when there are any).
CREATE OR REPLACE FUNCTION public.crm_disconnect(
  p_organization_id text,
  p_connection_id   uuid,
  p_actor_user_id   text
) RETURNS public.crm_connections
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = public, pg_temp
AS $$
DECLARE
  v public.crm_connections := public.crm_connection_of(p_organization_id, p_connection_id);
BEGIN
  IF v.provider = 'csv' THEN
    RAISE EXCEPTION 'crm_disconnect: the csv connection is not disconnected' USING ERRCODE = '22023';
  END IF;
  UPDATE public.crm_connections c
     SET status = 'disconnected', disconnected_at = COALESCE(c.disconnected_at, now()), updated_at = now(),
         settings = c.settings || jsonb_build_object('disconnected_by', NULLIF(btrim(p_actor_user_id), ''))
   WHERE c.id = p_connection_id
  RETURNING * INTO v;
  UPDATE public.crm_jobs j
     SET status = 'failed', error_code = 'disconnected', finished_at = now(), updated_at = now()
   WHERE j.organization_id = p_organization_id AND j.status = 'waiting'
     AND j.payload->>'connection_id' = p_connection_id::text;
  RETURN v;
END;
$$;

CREATE OR REPLACE FUNCTION public.crm_clear_connection_secret(
  p_organization_id text,
  p_connection_id   uuid
) RETURNS void
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = public, pg_temp
AS $$
DECLARE
  v public.crm_connections := public.crm_connection_of(p_organization_id, p_connection_id);
BEGIN
  IF v.status <> 'disconnected' THEN
    RAISE EXCEPTION 'crm_clear_connection_secret: disconnect first' USING ERRCODE = '55000', DETAIL = 'connection_open';
  END IF;
  UPDATE public.crm_connections c
     SET secret_ciphertext = NULL, refresh_token_ciphertext = NULL, secret_expires_at = NULL, updated_at = now()
   WHERE c.id = p_connection_id;
END;
$$;

CREATE OR REPLACE FUNCTION public.crm_set_remote_metadata(
  p_organization_id text,
  p_connection_id   uuid,
  p_metadata        jsonb
) RETURNS void
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = public, pg_temp
AS $$
BEGIN
  PERFORM public.crm_connection_of(p_organization_id, p_connection_id);
  IF p_metadata IS NULL OR jsonb_typeof(p_metadata) <> 'object' THEN
    RAISE EXCEPTION 'crm_set_remote_metadata: an object is required' USING ERRCODE = '22023';
  END IF;
  UPDATE public.crm_connections c SET remote_metadata = p_metadata, metadata_read_at = now(), updated_at = now()
   WHERE c.id = p_connection_id;
END;
$$;

-- ------------------------------------------------------------
-- 7. crm_sync_issues: more kinds, resolved_at, the screen's reads
-- ------------------------------------------------------------
ALTER TABLE public.crm_sync_issues ADD COLUMN IF NOT EXISTS resolved_at timestamptz;
ALTER TABLE public.crm_sync_issues DROP CONSTRAINT IF EXISTS crm_sync_issues_kind_check;
ALTER TABLE public.crm_sync_issues ADD CONSTRAINT crm_sync_issues_kind_check CHECK (kind IN (
  'skipped', 'duplicate_in_source', 'name_collision', 'rename_not_applied', 'email_change_not_applied',
  'company_not_found', 'owner_not_paired', 'owner_differs', 'member_removed', 'push_failed', 'remote_deleted',
  'merged', 'reconcile_stopped', 'conflict', 'not_admin', 'value_unmapped', 'field_missing'));

CREATE INDEX IF NOT EXISTS idx_crm_sync_issues_open_kind
  ON public.crm_sync_issues (connection_id, kind, id DESC) WHERE resolved_at IS NULL;

CREATE OR REPLACE FUNCTION public.crm_sync_issue_counts(
  p_organization_id text,
  p_connection_id   uuid
) RETURNS TABLE (kind text, issues bigint)
LANGUAGE plpgsql
STABLE
SECURITY DEFINER
SET search_path = public, pg_temp
AS $$
BEGIN
  PERFORM public.crm_connection_of(p_organization_id, p_connection_id);
  RETURN QUERY
  SELECT i.kind, count(*) FROM public.crm_sync_issues i
   WHERE i.connection_id = p_connection_id AND i.organization_id = p_organization_id AND i.resolved_at IS NULL
   GROUP BY i.kind ORDER BY i.kind;
END;
$$;

CREATE OR REPLACE FUNCTION public.crm_sync_issue_page(
  p_organization_id text,
  p_connection_id   uuid,
  p_kind            text,
  p_before_id       bigint DEFAULT NULL,
  p_limit           integer DEFAULT 50
) RETURNS SETOF public.crm_sync_issues
LANGUAGE plpgsql
STABLE
SECURITY DEFINER
SET search_path = public, pg_temp
AS $$
BEGIN
  PERFORM public.crm_connection_of(p_organization_id, p_connection_id);
  RETURN QUERY
  SELECT * FROM public.crm_sync_issues i
   WHERE i.connection_id = p_connection_id AND i.organization_id = p_organization_id AND i.kind = p_kind
     AND i.resolved_at IS NULL AND (p_before_id IS NULL OR i.id < p_before_id)
   ORDER BY i.id DESC
   LIMIT LEAST(GREATEST(COALESCE(p_limit, 50), 1), 200);
END;
$$;

-- ------------------------------------------------------------
-- 8. crm_api_budget (D25)
-- ------------------------------------------------------------
CREATE TABLE IF NOT EXISTS public.crm_api_budget (
  organization_id      text NOT NULL REFERENCES public.organization(id) ON DELETE CASCADE,
  connection_id        uuid NOT NULL REFERENCES public.crm_connections(id) ON DELETE CASCADE,
  day                  date NOT NULL,
  units_spent          integer NOT NULL DEFAULT 0 CHECK (units_spent >= 0),
  remote_day_budget    integer CHECK (remote_day_budget IS NULL OR remote_day_budget > 0),
  remote_day_remaining integer,
  headers_seen         jsonb NOT NULL DEFAULT '{}'::jsonb,
  stopped_at           timestamptz,
  updated_at           timestamptz NOT NULL DEFAULT now(),
  PRIMARY KEY (connection_id, day)
);

COMMENT ON TABLE public.crm_api_budget IS
  'Per connection per remote day (contract 9.K-I.6): Sellton''s own units and what the remote says. D25: stop at half the day''s budget spent by Sellton or at 25% remaining, whichever first.';

-- Adds this call's units and answers whether to stop for the day. The budget is the remote's, else the connection's
-- settings.day_budget_override; with neither, Sellton never stops on its own count. A stopped day stays stopped.
CREATE OR REPLACE FUNCTION public.crm_budget_spend(
  p_organization_id  text,
  p_connection_id    uuid,
  p_day              date,
  p_units            integer,
  p_remote_budget    integer DEFAULT NULL,
  p_remote_remaining integer DEFAULT NULL,
  p_headers          jsonb DEFAULT NULL
) RETURNS TABLE (units_spent integer, day_budget integer, day_remaining integer, stop boolean)
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = public, pg_temp
AS $$
DECLARE
  v_conn public.crm_connections := public.crm_connection_of(p_organization_id, p_connection_id);
  v_row  public.crm_api_budget;
  v_budget integer;
  v_stop boolean;
BEGIN
  IF p_day IS NULL OR COALESCE(p_units, -1) < 0 THEN
    RAISE EXCEPTION 'crm_budget_spend: a day and units of 0 or more are required' USING ERRCODE = '22023';
  END IF;
  INSERT INTO public.crm_api_budget AS b (organization_id, connection_id, day, units_spent, remote_day_budget,
                                          remote_day_remaining, headers_seen)
  VALUES (p_organization_id, p_connection_id, p_day, p_units, p_remote_budget, p_remote_remaining,
          COALESCE(p_headers, '{}'::jsonb))
  ON CONFLICT (connection_id, day) DO UPDATE
     SET units_spent = b.units_spent + EXCLUDED.units_spent,
         remote_day_budget = COALESCE(EXCLUDED.remote_day_budget, b.remote_day_budget),
         remote_day_remaining = COALESCE(EXCLUDED.remote_day_remaining, b.remote_day_remaining),
         headers_seen = CASE WHEN p_headers IS NULL THEN b.headers_seen ELSE p_headers END,
         updated_at = now()
  RETURNING * INTO v_row;

  v_budget := COALESCE(v_row.remote_day_budget,
                       CASE WHEN jsonb_typeof(v_conn.settings->'day_budget_override') = 'number'
                            THEN (v_conn.settings->>'day_budget_override')::integer END);
  v_stop := v_row.stopped_at IS NOT NULL
            OR (v_budget IS NOT NULL AND v_row.units_spent * 2 >= v_budget)
            OR (v_budget IS NOT NULL AND v_row.remote_day_remaining IS NOT NULL
                AND v_row.remote_day_remaining * 4 < v_budget);
  IF v_stop AND v_row.stopped_at IS NULL THEN
    UPDATE public.crm_api_budget b SET stopped_at = now() WHERE b.connection_id = p_connection_id AND b.day = p_day;
  END IF;
  units_spent := v_row.units_spent; day_budget := v_budget; day_remaining := v_row.remote_day_remaining;
  stop := v_stop;
  RETURN NEXT;
END;
$$;

-- ------------------------------------------------------------
-- 9. crm_jobs kind sync_metadata
-- ------------------------------------------------------------
ALTER TABLE public.crm_jobs DROP CONSTRAINT IF EXISTS crm_jobs_kind_check;
ALTER TABLE public.crm_jobs ADD CONSTRAINT crm_jobs_kind_check CHECK (kind IN (
  'sync_run', 'sync_push', 'webhook_process', 'csv_import', 'csv_export', 'deal_file_read', 'mailbox_send', 'purge',
  'followup_pass', 'deal_record_summary', 'lessons', 'account_care', 'sync_metadata'));

-- ------------------------------------------------------------
-- Rights: service role only
-- ------------------------------------------------------------
REVOKE ALL ON TABLE public.crm_user_pairs, public.crm_field_maps, public.crm_api_budget FROM anon, authenticated;
GRANT ALL ON TABLE public.crm_user_pairs, public.crm_field_maps, public.crm_api_budget TO service_role;
ALTER TABLE public.crm_user_pairs ENABLE ROW LEVEL SECURITY;
ALTER TABLE public.crm_field_maps ENABLE ROW LEVEL SECURITY;
ALTER TABLE public.crm_api_budget ENABLE ROW LEVEL SECURITY;

DO $$
DECLARE
  f text;
BEGIN
  FOREACH f IN ARRAY ARRAY[
    'public.crm_insert_companies(text, jsonb)',
    'public.crm_update_companies(text, jsonb)',
    'public.crm_update_contacts(text, jsonb)',
    'public.crm_apply_owner_pair(text, uuid, text, text)',
    'public.crm_clear_owner_pair(text, uuid, text)',
    'public.crm_set_user_pair(text, uuid, text, text, text)',
    'public.crm_confirm_proposed_pairs(text, uuid, text)',
    'public.crm_set_field_maps(text, uuid, text, jsonb, text)',
    'public.crm_connection_admin_keys()',
    'public.crm_connect(text, text, text, text, jsonb, text)',
    'public.crm_set_connection_secret(text, uuid, text, timestamptz)',
    'public.crm_set_connection_settings(text, uuid, jsonb)',
    'public.crm_set_connection_paused(text, uuid, boolean)',
    'public.crm_disconnect(text, uuid, text)',
    'public.crm_clear_connection_secret(text, uuid)',
    'public.crm_set_remote_metadata(text, uuid, jsonb)',
    'public.crm_sync_issue_counts(text, uuid)',
    'public.crm_sync_issue_page(text, uuid, text, bigint, integer)',
    'public.crm_budget_spend(text, uuid, date, integer, integer, integer, jsonb)'
  ] LOOP
    EXECUTE format('REVOKE ALL ON FUNCTION %s FROM PUBLIC, anon, authenticated', f);
    EXECUTE format('GRANT EXECUTE ON FUNCTION %s TO service_role', f);
  END LOOP;
END;
$$;
