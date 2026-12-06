-- ============================================================
-- Migration: 508_crm-opt-out-addresses
-- Date:      2026-12-03
-- Purpose:   Who opted out in a connected CRM or a file stays opted out when a connector makes the contact again (fifth check of the
--            connector engine, 1; narrowed by the main session 2026-12-03 after the check of the first 508), and G1 to G4 of the
--            fifth check of 506 and 507. Nothing on contacts: no trigger, no index, no column, no lock.
--              1. crm_opt_out_addresses: the addresses that were read as opted out, as a hash with a random secret of the
--                 workspace (crm_opt_out_secrets, no grant to any role: the table of hashes alone cannot be tested; a database
--                 admin and a backup hold both).
--                 crm_opt_out_records: which record said so, the same way, and under which map. An opt-out is taken
--                 once: a person who takes it off a contact in Sellton is not overruled by the same opt-out read again,
--                 whatever else changed there; only by one that is new (the record was read without it in between, it is another
--                 record or another file, or another Do Not Contact map says it: the clear was of what the old one said). An address is remembered as long as one
--                 record that says it: read without it under the map it was taken with (or one of the two is not known), the
--                 record goes and its addresses with it; another map says nothing about it. No flag of a contact is ever taken off.
--                 crm_take_opt_outs is the only way in and the only check, one call a page: fed by what a connector or a CSV
--                 import reads from outside (private, filtered, deleted and tombstoned people too), never by Sellton's own
--                 flags; asked for the addresses a connector or a CSV import makes a contact with or gives one.
--                 The tag of an address ("name+tag@...") says nothing: it is one address, for opt-outs only.
--                 crm_opt_out_erase_address and crm_opt_out_erase_workspace.
--              2. crm_carry_opt_outs (506) looks once a minute (at most 200 notes and 0.1 seconds, before a contact is locked) for notes whose contacts were out of reach (a disconnected
--                 connection) and are in reach again (G1). The trigger on crm_connections that did it is gone (G2).
--              3. crm_carry_opt_out_note (506): a contact that was deleted within the minute (G3); one that had the flag and was
--                 cleared by hand while it was out of reach (G4); more than 500 in one person (listed).
--              4. crm_outbox_sweep (507): a deal whose push ended create_not_certain goes once more when its person or its
--                 company is linked since.
--              5. crm_connection_admin_keys (501): pull_private_records and mostly_private_ok.
-- Retention: as long as the workspace (the rows go with the organization), unless erased.
-- Projects:  selltonai-database/supabase (owner); selltonai-modal sellton_api/services/crm_connect (resolver.py, store.py).
-- Contract:  Additive. Six bodies of 501, 506 and 507 replaced, each only as said above; crm_reopen_opt_out_notes() goes.
--            docs/CONTRACT_CRM.md 9.11.
-- Depends:   482, 501, 502, 506, 507.
-- Rollback:  rollback/508_crm-opt-out-addresses.rollback.sql
-- ============================================================

SET LOCAL lock_timeout = '10s';

-- 1. What was read as opted out ---------------------------------------------------------------------------------------------
CREATE TABLE IF NOT EXISTS public.crm_opt_out_secrets (
  organization_id text PRIMARY KEY REFERENCES public.organization(id) ON DELETE CASCADE,
  secret          bytea NOT NULL CHECK (octet_length(secret) = 32)
);
CREATE TABLE IF NOT EXISTS public.crm_opt_out_records (
  organization_id text NOT NULL REFERENCES public.organization(id) ON DELETE CASCADE,
  record_hash     bytea NOT NULL CHECK (octet_length(record_hash) = 32),
  map             text NOT NULL,
  taken           boolean NOT NULL,
  at              timestamptz NOT NULL DEFAULT clock_timestamp(),
  PRIMARY KEY (organization_id, record_hash)
);
CREATE TABLE IF NOT EXISTS public.crm_opt_out_addresses (
  organization_id text NOT NULL,
  address_hash    bytea NOT NULL CHECK (octet_length(address_hash) = 32),
  record_hash     bytea NOT NULL,
  source          text NOT NULL,
  at              timestamptz NOT NULL DEFAULT clock_timestamp(),
  PRIMARY KEY (organization_id, address_hash, record_hash),
  FOREIGN KEY (organization_id, record_hash) REFERENCES public.crm_opt_out_records (organization_id, record_hash) ON DELETE CASCADE
);
CREATE INDEX IF NOT EXISTS idx_crm_opt_out_addresses_record ON public.crm_opt_out_addresses (organization_id, record_hash);
ALTER TABLE public.crm_opt_out_secrets ENABLE ROW LEVEL SECURITY;
ALTER TABLE public.crm_opt_out_addresses ENABLE ROW LEVEL SECURITY;
ALTER TABLE public.crm_opt_out_records ENABLE ROW LEVEL SECURITY;
REVOKE ALL ON public.crm_opt_out_secrets, public.crm_opt_out_addresses, public.crm_opt_out_records FROM PUBLIC, anon, authenticated, service_role;
GRANT SELECT ON public.crm_opt_out_addresses, public.crm_opt_out_records TO service_role;
COMMENT ON TABLE public.crm_opt_out_secrets IS
  'A random secret of each workspace, for the hashes of crm_opt_out_addresses and crm_opt_out_records. No role has a grant on it; the functions of 508 read it.';
COMMENT ON TABLE public.crm_opt_out_addresses IS
  'The email addresses a connector or a CSV import read as opted out (a keyed hash, no plain address): a contact a connector or a CSV import makes with one, or gives one, is set to Do Not Contact. A row a record that says it; source: its provider. Gone with its last record; kept as long as the workspace, unless erased.';
COMMENT ON TABLE public.crm_opt_out_records IS
  'The records outside that say an opt-out (a keyed hash), and under which Do Not Contact map (a signature): taken under one it is not taken again under that one. taken false: a contact could not be written, and it was never taken before. Gone when the record is read without it under that map.';

CREATE OR REPLACE FUNCTION public.crm_opt_out_secret(p_organization_id text)
RETURNS bytea
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = public, pg_temp
AS $$
DECLARE
  v bytea;
BEGIN
  SELECT s.secret INTO v FROM public.crm_opt_out_secrets s WHERE s.organization_id = p_organization_id;
  IF v IS NULL THEN
    IF EXISTS (SELECT 1 FROM public.crm_opt_out_records r WHERE r.organization_id = p_organization_id) THEN
      -- a new one would make everything that is remembered unreadable, in silence
      RAISE EXCEPTION 'crm_opt_out_secret_missing: the secret of a workspace with remembered opt-outs is gone' USING ERRCODE = '55000';
    END IF;
    INSERT INTO public.crm_opt_out_secrets (organization_id, secret)
    VALUES (p_organization_id, sha256(uuid_send(gen_random_uuid()) || uuid_send(gen_random_uuid()) || uuid_send(gen_random_uuid())))
    ON CONFLICT (organization_id) DO NOTHING;
    SELECT s.secret INTO v FROM public.crm_opt_out_secrets s WHERE s.organization_id = p_organization_id;
  END IF;
  RETURN v;
END;
$$;

-- The one place that says which addresses are the same: case and the tag (what follows a plus) do not count. NULL: no address.
CREATE OR REPLACE FUNCTION public.crm_opt_out_address(p_email text)
RETURNS text
LANGUAGE sql
IMMUTABLE PARALLEL SAFE
AS $$
  SELECT CASE WHEN strpos(lower(btrim(p_email)), '@') >= 2
              THEN regexp_replace(lower(btrim(p_email)), '^([^+@]+)\+[^@]*@', '\1@') END;
$$;

CREATE OR REPLACE FUNCTION public.crm_opt_out_hash(p_secret bytea, p_kind text, p_text text)
RETURNS bytea
LANGUAGE sql
STABLE PARALLEL SAFE
AS $$
  SELECT sha256(p_secret || sha256(p_secret || convert_to(p_kind || ':' || p_text, 'UTF8')));
$$;

-- A page that was read from outside. p_people [{record, contact_id, first_met, emails}]: who says opted out; record: what names the record at
-- its source, contact_id: the Sellton contact it is linked to or meets (first_met), or null. p_withdrawn: the records that were read without it.
-- p_check: the addresses contacts are about to be made with, or given. Answers {set [contact ids], refused [{id, reason}], shared
-- [{person (index), address (a mark)}], listed [of p_check, the remembered ones]}. p_map: what is mapped as Do Not Contact,
-- as a signature ('': not known, a file or a row that was read before the map was taken away: it is none of its own): a record is only
-- withdrawn under the map it was said with; said under another map it is new, until every contact was written. A person without a record is refused ({person, no_record}) and costs the others nothing. Of an opt-out that is new, the contact and whoever
-- has one of the addresses is set to Do Not Contact; of one that was taken before, only the contact the record meets for the first time,
-- and whoever has an address that is remembered for the first time. One whose contact could not be written counts as new the next time. A lock or a deadlock ends the call.
CREATE OR REPLACE FUNCTION public.crm_take_opt_outs(
  p_organization_id text,
  p_connection_id   uuid,
  p_people          jsonb,
  p_withdrawn       text[] DEFAULT '{}',
  p_check           text[] DEFAULT '{}',
  p_map             text DEFAULT ''
) RETURNS jsonb
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = public, pg_temp
AS $$
DECLARE
  v_conn public.crm_connections := public.crm_connection_of(p_organization_id, p_connection_id);
  v_secret bytea := public.crm_opt_out_secret(p_organization_id);
  v_said jsonb;
  v_addresses text[];
  v_one record;
  v_set uuid[] := '{}'::uuid[];
  v_refused jsonb := '[]'::jsonb;
  v_refused_of integer[] := '{}'::integer[];
  v_shared jsonb := '[]'::jsonb;
  v_listed jsonb;
BEGIN
  IF p_people IS NULL OR jsonb_typeof(p_people) <> 'array' OR jsonb_array_length(p_people) > 1000 THEN
    RAISE EXCEPTION 'crm_take_opt_outs: an array of at most 1000 people is required' USING ERRCODE = '22023';
  END IF;
  DELETE FROM public.crm_opt_out_records r
   WHERE r.organization_id = p_organization_id AND cardinality(p_withdrawn) > 0
     AND (r.map = p_map OR '' IN (r.map, p_map))
     AND r.record_hash = ANY (ARRAY(SELECT public.crm_opt_out_hash(v_secret, 'record', p_connection_id || ':' || w) FROM unnest(p_withdrawn) w));

  IF jsonb_array_length(p_people) > 0 THEN
    -- one entry an address of a person, and one without an address: {n, contact_id, record, new, first_met, address, hash, role, first}
    SELECT COALESCE(jsonb_agg(to_jsonb(s)), '[]'::jsonb) INTO v_said FROM (
      SELECT p.n - 1 AS n, p.v->>'contact_id' AS contact_id, encode(h.record, 'hex') AS record,
             NOT EXISTS (SELECT 1 FROM public.crm_opt_out_records r
                          WHERE r.organization_id = p_organization_id AND r.record_hash = h.record AND r.taken
                             AND (r.map = p_map OR '' IN (r.map, p_map))) AS new,
             COALESCE((p.v->>'first_met')::boolean, false) AS first_met,
             e.address, encode(e.hash, 'hex') AS hash,
             split_part(e.address, '@', 1) = ANY (ARRAY[
               'info', 'office', 'contact', 'kontakt', 'hello', 'hallo', 'mail', 'post', 'team', 'sales', 'marketing', 'support', 'help',
               'service', 'admin', 'administration', 'billing', 'accounts', 'accounting', 'finance', 'hr', 'jobs', 'careers', 'press',
               'legal', 'privacy', 'noreply', 'no-reply', 'reception', 'enquiries', 'inquiries']) AS role,
             e.hash IS NOT NULL AND NOT EXISTS (SELECT 1 FROM public.crm_opt_out_addresses a
                                                 WHERE a.organization_id = p_organization_id AND a.address_hash = e.hash) AS first
        FROM jsonb_array_elements(p_people) WITH ORDINALITY AS p(v, n)
       CROSS JOIN LATERAL (SELECT public.crm_opt_out_hash(v_secret, 'record', p_connection_id || ':' || (p.v->>'record')) AS record) h
       CROSS JOIN LATERAL (
         SELECT NULL::text AS address, NULL::bytea AS hash
         UNION ALL
         SELECT x.address, public.crm_opt_out_hash(v_secret, 'address', x.address)
           FROM (SELECT DISTINCT public.crm_opt_out_address(t) AS address FROM jsonb_array_elements_text(
                   CASE WHEN jsonb_typeof(p.v->'emails') = 'array' THEN p.v->'emails' ELSE '[]'::jsonb END) t) x
          WHERE x.address IS NOT NULL) e
       WHERE p.v->>'record' IS NOT NULL) s;
    SELECT COALESCE(jsonb_agg(jsonb_build_object('person', p.n - 1, 'reason', 'no_record')), '[]'::jsonb) INTO v_refused
      FROM jsonb_array_elements(p_people) WITH ORDINALITY AS p(v, n) WHERE p.v->>'record' IS NULL;
    v_addresses := ARRAY(SELECT DISTINCT s.v->>'address' FROM jsonb_array_elements(v_said) s(v)
                          WHERE s.v->>'address' IS NOT NULL AND ((s.v->>'new')::boolean OR (s.v->>'first')::boolean));

    FOR v_one IN
      WITH holders AS (   -- by 273's index; those with a tag by the few of the workspace that have one
        SELECT ct.id, public.crm_opt_out_address(ct.email) AS address FROM public.contacts ct
         WHERE ct.organization_id = p_organization_id AND ct.email IS NOT NULL AND ct.email <> '' AND ct.canonical_contact_id IS NULL
           AND lower(ct.email) = ANY (v_addresses)
        UNION
        SELECT ct.id, public.crm_opt_out_address(ct.email) FROM public.contacts ct
         WHERE cardinality(v_addresses) > 0 AND ct.organization_id = p_organization_id AND ct.email LIKE '%+%@%'
           AND ct.canonical_contact_id IS NULL AND public.crm_opt_out_address(ct.email) = ANY (v_addresses)
      ), hit AS (
        SELECT h.id, (s.v->>'n')::integer AS n FROM jsonb_array_elements(v_said) s(v) JOIN holders h ON h.address = s.v->>'address'
        UNION
        SELECT ct.id, (s.v->>'n')::integer FROM jsonb_array_elements(v_said) s(v)
          JOIN public.contacts ct ON ct.id = (s.v->>'contact_id')::uuid AND ct.organization_id = p_organization_id
         WHERE (s.v->>'new')::boolean OR (s.v->>'first_met')::boolean
      )
      SELECT hit.id, array_agg(hit.n) AS people FROM hit GROUP BY hit.id ORDER BY hit.id
    LOOP
      BEGIN
        UPDATE public.contacts ct SET do_not_contact = true, updated_at = now()
         WHERE ct.id = v_one.id AND ct.organization_id = p_organization_id AND ct.do_not_contact IS DISTINCT FROM true;
        IF FOUND THEN
          v_set := v_set || v_one.id;
        END IF;
      EXCEPTION
        WHEN serialization_failure OR deadlock_detected OR lock_not_available OR query_canceled THEN
          RAISE;
        WHEN OTHERS THEN
          v_refused := v_refused || jsonb_build_object('id', v_one.id, 'reason', 'refused:' || SQLSTATE);
          v_refused_of := v_refused_of || v_one.people;
      END;
    END LOOP;

    INSERT INTO public.crm_opt_out_records AS r (organization_id, record_hash, map, taken)
    SELECT p_organization_id, decode(s.v->>'record', 'hex'), p_map, NOT bool_or((s.v->>'n')::integer = ANY (v_refused_of))
      FROM jsonb_array_elements(v_said) s(v) GROUP BY 2 ORDER BY 2
    ON CONFLICT (organization_id, record_hash) DO UPDATE
       SET map = COALESCE(NULLIF(EXCLUDED.map, ''), r.map), taken = EXCLUDED.taken, at = clock_timestamp()
     WHERE EXCLUDED.taken >= r.taken   -- taken stays taken; not all could be written under another map: that one is new the next time too
       AND (r.map <> COALESCE(NULLIF(EXCLUDED.map, ''), r.map) OR r.taken <> EXCLUDED.taken);
    INSERT INTO public.crm_opt_out_addresses (organization_id, address_hash, record_hash, source)
    SELECT DISTINCT p_organization_id, decode(s.v->>'hash', 'hex'), decode(s.v->>'record', 'hex'), v_conn.provider
      FROM jsonb_array_elements(v_said) s(v) WHERE s.v->>'hash' IS NOT NULL ORDER BY 2, 3
    ON CONFLICT DO NOTHING;
    SELECT COALESCE(jsonb_agg(jsonb_build_object('person', said.n, 'address', left(said.hash, 12)) ORDER BY said.n), '[]'::jsonb) INTO v_shared
      FROM (SELECT s.v->>'hash' AS hash, min((s.v->>'n')::integer) AS n
              FROM jsonb_array_elements(v_said) s(v) WHERE (s.v->>'first')::boolean
             GROUP BY 1 HAVING bool_or((s.v->>'role')::boolean) OR count(DISTINCT s.v->>'n') > 1) said;
  END IF;

  SELECT COALESCE(jsonb_agg(c.email), '[]'::jsonb) INTO v_listed
    FROM (SELECT DISTINCT email FROM unnest(p_check) email) c
   WHERE EXISTS (SELECT 1 FROM public.crm_opt_out_addresses a WHERE a.organization_id = p_organization_id
                    AND a.address_hash = public.crm_opt_out_hash(v_secret, 'address', public.crm_opt_out_address(c.email)));
  RETURN jsonb_build_object('set', to_jsonb(v_set), 'refused', v_refused, 'shared', v_shared, 'listed', v_listed);
END;
$$;

-- One address of a workspace is forgotten: true when it was there. A record outside that still says it is remembered again when
-- it is read the next time: it has to go there first.
CREATE OR REPLACE FUNCTION public.crm_opt_out_erase_address(p_organization_id text, p_email text)
RETURNS boolean
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = public, pg_temp
AS $$
BEGIN
  DELETE FROM public.crm_opt_out_addresses a USING public.crm_opt_out_secrets s
   WHERE s.organization_id = p_organization_id AND a.organization_id = p_organization_id
     AND a.address_hash = public.crm_opt_out_hash(s.secret, 'address', public.crm_opt_out_address(p_email));
  RETURN FOUND;
END;
$$;

-- All of a workspace, its secret too; how many addresses there were.
CREATE OR REPLACE FUNCTION public.crm_opt_out_erase_workspace(p_organization_id text)
RETURNS integer
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = public, pg_temp
AS $$
DECLARE
  n integer;
BEGIN
  SELECT count(DISTINCT a.address_hash) INTO n FROM public.crm_opt_out_addresses a WHERE a.organization_id = p_organization_id;
  DELETE FROM public.crm_opt_out_records r WHERE r.organization_id = p_organization_id;
  DELETE FROM public.crm_opt_out_secrets s WHERE s.organization_id = p_organization_id;
  RETURN n;
END;
$$;

-- 2. Once a minute ----------------------------------------------------------------------------------------------------------
-- G1: the notes that left contacts out because their connection was disconnected (missed) and reach some of them again. A note that
-- does not is looked at again in ten minutes. G4: a contact that was set since (by somebody, or by another note) and is not set now
-- was cleared by hand: it is left alone. Whether the opt-out still stands crm_carry_opt_out_note sees to. No contact is locked here;
-- what is not looked at by p_until (NULL: no end) is the next call's.
CREATE OR REPLACE FUNCTION public.crm_look_for_opt_outs(p_until timestamptz DEFAULT NULL)
RETURNS void
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = public, pg_temp
SET lock_timeout = '100ms'
AS $$
DECLARE
  v record;
  v_live uuid[];
BEGIN
  FOR v IN
    SELECT n.id, n.organization_id, n.contact_id, n.missed, n.at, n.flag FROM public.crm_opt_out_notes n
     WHERE n.missed IS NOT NULL AND n.done_at IS NOT NULL AND n.run_after <= now()
       AND EXISTS (SELECT 1 FROM public.crm_external_ids x
                     JOIN public.crm_connections c ON c.id = x.connection_id AND c.status <> 'disconnected'
                    WHERE x.organization_id = n.organization_id AND x.object = 'person' AND x.sellton_id = ANY (n.missed))
     ORDER BY n.run_after, n.id LIMIT 200 FOR UPDATE OF n SKIP LOCKED
  LOOP
    v_live := ARRAY(SELECT t FROM unnest(public.crm_opt_out_group(v.organization_id, v.contact_id, false)) t
                     WHERE t = ANY (v.missed));
    UPDATE public.crm_opt_out_notes n
       SET done_at = CASE WHEN cardinality(v_live) = 0 THEN n.done_at END,
           result = CASE WHEN cardinality(v_live) = 0 THEN n.result END,
           targets = CASE WHEN cardinality(v_live) = 0 THEN n.targets ELSE ARRAY(
             SELECT t FROM unnest(v_live) t WHERE NOT EXISTS (
               SELECT 1 FROM public.crm_opt_out_notes w
                WHERE w.organization_id = v.organization_id AND w.id <> v.id AND w.at > v.at
                  AND (w.flag = v.flag OR 'check' IN (w.flag, v.flag)) AND (w.contact_id = t OR t = ANY (w.reached)))) END,
           missed = NULLIF(ARRAY(SELECT t FROM unnest(n.missed) t WHERE NOT t = ANY (v_live)), '{}'::uuid[]),
           tries = 0, run_after = now() + CASE WHEN cardinality(v_live) = 0 THEN interval '10 minutes' ELSE interval '0' END
     WHERE n.id = v.id;
    EXIT WHEN clock_timestamp() >= p_until;
  END LOOP;
END;
$$;

-- 3. 506's bodies -----------------------------------------------------------------------------------------------------------
ALTER TABLE public.crm_opt_out_notes ADD COLUMN IF NOT EXISTS left_at timestamptz, ADD COLUMN IF NOT EXISTS reached uuid[];
COMMENT ON COLUMN public.crm_opt_out_notes.left_at IS 'The unsubscribe the contact had when the note was written: carried when the contact is gone.';
COMMENT ON COLUMN public.crm_opt_out_notes.reached IS 'The contacts this note set.';

CREATE OR REPLACE FUNCTION public.crm_note_opt_out()
RETURNS trigger
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = public, pg_temp
AS $$
BEGIN
  IF current_setting('app.crm_opt_out_carry', true) = 'on' OR NOT EXISTS (
    SELECT 1 FROM public.crm_external_ids m
     WHERE m.organization_id = NEW.organization_id AND m.object = 'person' AND m.sellton_id = NEW.id
       AND (m.merged_into_remote_id IS NOT NULL OR EXISTS (
             SELECT 1 FROM public.crm_external_ids o
              WHERE o.connection_id = m.connection_id AND o.object = 'person' AND o.merged_into_remote_id = m.remote_id))) THEN
    RETURN NULL;
  END IF;
  INSERT INTO public.crm_opt_out_notes (organization_id, contact_id, flag, left_at)
  SELECT NEW.organization_id, NEW.id, f.flag, NEW.unsubscribed_at
    FROM (VALUES ('do_not_contact', COALESCE(NEW.do_not_contact, false) AND NOT COALESCE(OLD.do_not_contact, false)),
                 ('unsubscribed_at', NEW.unsubscribed_at IS NOT NULL AND OLD.unsubscribed_at IS NULL)) AS f(flag, was_set)
   WHERE f.was_set;
  RETURN NULL;
EXCEPTION WHEN query_canceled OR OTHERS THEN   -- the person's own write stands, whatever becomes of the note
  RAISE WARNING 'crm_note_opt_out: contact % not noted: %', NEW.id, SQLSTATE;
  RETURN NULL;
END;
$$;

CREATE OR REPLACE FUNCTION public.crm_carry_opt_out_note(
  p_id      bigint,
  p_until   timestamptz DEFAULT clock_timestamp() + interval '400 milliseconds',
  p_wait_ms integer DEFAULT 100
)
RETURNS text
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = public, pg_temp
SET lock_timeout = '100ms'
SET app.crm_opt_out_carry = 'on'
AS $$
DECLARE
  v public.crm_opt_out_notes;
  v_contact record;
  v_flags text[];
  v_all uuid[];
  v_want uuid[];
  v_live uuid[];
  v_missed uuid[];
  v_failed uuid[] := '{}'::uuid[];
  v_rest uuid[] := '{}'::uuid[];
  v_one uuid;
  v_wait integer := LEAST(GREATEST(COALESCE(p_wait_ms, 100), 5), 100);
  v_reached uuid[] := '{}'::uuid[];
  v_error text;
  v_result text;
BEGIN
  SELECT * INTO v FROM public.crm_opt_out_notes n WHERE n.id = p_id AND n.done_at IS NULL FOR UPDATE SKIP LOCKED;
  IF v.id IS NULL THEN
    RETURN 'not_open';
  END IF;
  SELECT COALESCE(ct.do_not_contact, false) AS stop, ct.unsubscribed_at AS left_at INTO v_contact
    FROM public.contacts ct WHERE ct.id = v.contact_id AND ct.organization_id = v.organization_id;
  IF NOT FOUND AND v.flag <> 'check' THEN   -- deleted within the minute: the note holds what was set (508)
    SELECT v.flag = 'do_not_contact' AS stop, CASE WHEN v.flag = 'unsubscribed_at' THEN v.left_at END AS left_at INTO v_contact;
  ELSIF NOT FOUND THEN
    v_result := 'contact_gone';
  END IF;
  IF v_result IS NULL THEN
    v_all := public.crm_opt_out_group(v.organization_id, v.contact_id, true);
    v_live := public.crm_opt_out_group(v.organization_id, v.contact_id, false);
    IF cardinality(v_all) >= 499 THEN   -- crm_opt_out_group ends there: whoever is beyond it is not reached (508)
      INSERT INTO public.crm_sync_issues (organization_id, connection_id, object, remote_id, kind, reason, sellton_id)
      SELECT v.organization_id, x.connection_id, 'person', x.remote_id, 'skipped',
             'opt_out_group_too_large: more than 500 contacts were merged there into one person; not all of them are opted out',
             v.contact_id
        FROM public.crm_external_ids x
       WHERE x.organization_id = v.organization_id AND x.object = 'person' AND x.sellton_id = v.contact_id
         AND NOT EXISTS (SELECT 1 FROM public.crm_sync_issues i
                          WHERE i.connection_id = x.connection_id AND i.kind = 'skipped' AND i.sellton_id = v.contact_id
                            AND i.reason LIKE 'opt_out_group_too_large:%' AND i.resolved_at IS NULL)
       ORDER BY x.id LIMIT 1;
    END IF;
    -- a look: what was not there at the merge and what no note of this person has brought since
    SELECT COALESCE(array_agg(f.flag), '{}'::text[]) INTO v_flags
      FROM (VALUES ('do_not_contact', v_contact.stop), ('unsubscribed_at', v_contact.left_at IS NOT NULL)) AS f(flag, holds)
     WHERE f.holds AND (f.flag = v.flag OR (v.flag = 'check' AND NOT f.flag = ANY (v.seen) AND NOT EXISTS (
             SELECT 1 FROM public.crm_opt_out_notes n
              WHERE n.contact_id = ANY (v.contact_id || COALESCE(v_all, '{}'::uuid[])) AND n.flag = f.flag AND n.id > v.id)));
    v_want := ARRAY(SELECT u.t FROM unnest(COALESCE(v.targets, v_all)) WITH ORDINALITY u(t, n) WHERE u.t = ANY (v_all)
                     ORDER BY CASE WHEN v.tries > 0 THEN u.n END, u.t);   -- tried before: those that failed are its last
    v_missed := ARRAY(SELECT t FROM unnest(v_want) t WHERE NOT COALESCE(t = ANY (v_live), false)
                        -- one that has the flags already is not waited for: cleared by hand later, it stays off (508)
                        AND NOT EXISTS (SELECT 1 FROM public.contacts ct WHERE ct.id = t
                              AND (ct.do_not_contact OR NOT 'do_not_contact' = ANY (v_flags))
                              AND (ct.unsubscribed_at IS NOT NULL OR NOT 'unsubscribed_at' = ANY (v_flags))));
    IF cardinality(v_flags) = 0 THEN
      v_result := CASE v.flag WHEN 'check' THEN 'nothing' ELSE 'superseded' END;
      v_missed := '{}'::uuid[];
    ELSIF cardinality(v_want) = 0 THEN
      v_result := 'not_merged';
    ELSE
      FOR i IN 1..cardinality(v_want) LOOP
        v_one := v_want[i];
        CONTINUE WHEN NOT COALESCE(v_one = ANY (v_live), false);
        BEGIN
          PERFORM set_config('lock_timeout', GREATEST(LEAST(v_wait, ceil(extract(epoch FROM p_until - clock_timestamp()) * 1000)), 5) || 'ms', true);
          UPDATE public.contacts ct
             SET do_not_contact = ct.do_not_contact OR 'do_not_contact' = ANY (v_flags),
                 unsubscribed_at = COALESCE(ct.unsubscribed_at, CASE WHEN 'unsubscribed_at' = ANY (v_flags) THEN v_contact.left_at END),
                 updated_at = now()
           WHERE ct.id = v_one AND ct.organization_id = v.organization_id
             AND (('do_not_contact' = ANY (v_flags) AND ct.do_not_contact IS DISTINCT FROM true)
                  OR ('unsubscribed_at' = ANY (v_flags) AND ct.unsubscribed_at IS NULL));
          IF FOUND THEN
            v_reached := v_reached || v_one;
          END IF;
        EXCEPTION WHEN query_canceled OR OTHERS THEN   -- the others are carried; the note waits for this one
          v_failed := v_failed || v_one;
          v_error := SQLSTATE;
          v_wait := CASE WHEN SQLSTATE = '55P03' THEN 5 ELSE v_wait END;
        END;
        IF clock_timestamp() >= p_until THEN
          v_rest := ARRAY(SELECT t FROM unnest(v_want[i + 1:]) t WHERE t = ANY (v_live));
          EXIT;
        END IF;
      END LOOP;
      v_result := CASE WHEN cardinality(v_failed || v_rest) > 0 THEN NULL
                       WHEN NOT v_want && COALESCE(v_live, '{}'::uuid[]) THEN 'disconnected' ELSE 'carried' END;
    END IF;
  END IF;
  UPDATE public.crm_opt_out_notes n
     SET done_at = CASE WHEN v_result IS NOT NULL THEN now() END, result = v_result,
         targets = CASE WHEN v_result IS NULL THEN v_rest || v_failed ELSE n.targets END,
         reached = NULLIF(COALESCE(n.reached, '{}'::uuid[]) || v_reached, '{}'::uuid[]),
         missed = NULLIF(ARRAY(SELECT DISTINCT t FROM unnest(COALESCE(n.missed, '{}'::uuid[]) || COALESCE(v_missed, '{}'::uuid[])) t),
                         '{}'::uuid[])
   WHERE n.id = v.id;
  IF cardinality(v_failed) > 0 THEN
    PERFORM public.crm_opt_out_note_failed(v.id, v_error);
  END IF;
  RETURN COALESCE(v_result, CASE WHEN cardinality(v_failed) > 0 THEN 'waits' ELSE 'goes_on' END);
END;
$$;

CREATE OR REPLACE FUNCTION public.crm_carry_opt_outs(p_limit integer DEFAULT 100, p_seconds numeric DEFAULT 0.4)
RETURNS integer
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = public, pg_temp
SET lock_timeout = '100ms'
AS $$
DECLARE
  v_until timestamptz;
  v_id bigint := 0;
  v_wait integer := 100;
  v_count integer := 0;
BEGIN
  IF NOT pg_try_advisory_xact_lock(hashtextextended('crm_carry_opt_outs', 0)) THEN
    RETURN 0;
  END IF;
  BEGIN
    DELETE FROM public.crm_opt_out_notes d WHERE d.id IN (
      SELECT n.id FROM public.crm_opt_out_notes n
       WHERE n.done_at < now() - interval '30 days' AND (n.missed IS NULL OR n.done_at < now() - interval '1 year') LIMIT 1000);
  EXCEPTION WHEN query_canceled OR OTHERS THEN   -- the next call tries again
    RAISE WARNING 'crm_carry_opt_outs: the old notes stay: %', SQLSTATE;
  END;
  BEGIN   -- 508
    PERFORM public.crm_look_for_opt_outs(clock_timestamp() + interval '100 milliseconds');
  EXCEPTION WHEN query_canceled OR OTHERS THEN   -- the next call looks again
    RAISE WARNING 'crm_carry_opt_outs: not looked: %', SQLSTATE;
  END;
  v_until := clock_timestamp() + make_interval(secs => LEAST(GREATEST(COALESCE(p_seconds, 0.4), 0.01), 0.4));
  FOR i IN 1..LEAST(GREATEST(COALESCE(p_limit, 100), 1), 100) LOOP
    SELECT n.id INTO v_id FROM public.crm_opt_out_notes n
     WHERE n.done_at IS NULL AND n.run_after <= clock_timestamp() AND n.id > v_id ORDER BY n.id LIMIT 1;
    EXIT WHEN v_id IS NULL;
    v_count := v_count + 1;
    BEGIN
      IF public.crm_carry_opt_out_note(v_id, v_until, v_wait) = 'waits' THEN
        v_wait := 5;
      END IF;
    EXCEPTION WHEN query_canceled OR OTHERS THEN
      RAISE WARNING 'crm_carry_opt_outs: note % not carried: %', v_id, SQLSTATE;
      BEGIN
        PERFORM public.crm_opt_out_note_failed(v_id, SQLSTATE);
      EXCEPTION WHEN query_canceled OR OTHERS THEN   -- it stays open and due
        RAISE WARNING 'crm_carry_opt_outs: note % not put back: %', v_id, SQLSTATE;
      END;
    END;
    EXIT WHEN clock_timestamp() >= v_until;
  END LOOP;
  RETURN v_count;
END;
$$;

-- 4. 507's sweep ------------------------------------------------------------------------------------------------------------
CREATE OR REPLACE FUNCTION public.crm_outbox_sweep(
  p_organization_id text,
  p_connection_id   uuid,
  p_limit           integer DEFAULT 1000
) RETURNS jsonb
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = public, pg_temp
AS $$
DECLARE
  v_conn public.crm_connections := public.crm_connection_of(p_organization_id, p_connection_id);
  v_limit integer := LEAST(GREATEST(COALESCE(p_limit, 1000), 1), 1000);
  v_rows jsonb;
BEGIN
  IF v_conn.status <> 'active' OR NOT public.crm_provider_is_crm(v_conn.provider) THEN
    RETURN jsonb_build_object('added', 0, 'dropped', 0, 'job_queued', false);
  END IF;
  WITH opted AS (
    SELECT x.sellton_id, min(x.id) AS at
      FROM public.crm_external_ids x
      JOIN public.contacts ct ON ct.id = x.sellton_id AND ct.organization_id = p_organization_id
     WHERE x.connection_id = p_connection_id AND x.organization_id = p_organization_id AND x.object = 'person'
       AND x.tombstoned_at IS NULL AND x.remote_deleted_at IS NULL AND x.opt_out_pushed_at IS NULL
       AND (ct.do_not_contact OR ct.unsubscribed_at IS NOT NULL)
       -- D34: only when the admin named the remote's field
       AND EXISTS (SELECT 1 FROM public.crm_field_maps f
                    WHERE f.connection_id = p_connection_id AND f.object = 'person' AND f.map_kind = 'do_not_contact'
                      AND f.remote_key IS NOT NULL)
       AND NOT EXISTS (SELECT 1 FROM public.crm_sync_outbox o
                        WHERE o.connection_id = p_connection_id AND o.object = 'person' AND o.sellton_id = x.sellton_id
                          AND (o.status IN ('waiting', 'in_flight')
                               OR (o.status = 'failed' AND o.finished_at > now() - interval '1 day')
                               OR (o.status = 'done' AND o.finished_at > now() - interval '1 day'
                                   AND o.finished_at >= GREATEST(ct.updated_at, x.updated_at))))
     GROUP BY x.sellton_id
     ORDER BY min(x.id)
     LIMIT (v_limit + 1) / 2
  ), changed AS (
    SELECT x.object, x.sellton_id, min(r.updated_at) AS updated_at
      FROM public.crm_external_ids x
      JOIN LATERAL (
        SELECT d.updated_at FROM public.deals d
         WHERE x.object = 'deal' AND d.id = x.sellton_id AND d.organization_id = p_organization_id
        UNION ALL
        SELECT c.updated_at FROM public.companies c
         WHERE x.object = 'company' AND c.id = x.sellton_id AND c.organization_id = p_organization_id
        UNION ALL
        SELECT ct.updated_at FROM public.contacts ct
         WHERE x.object = 'person' AND ct.id = x.sellton_id AND ct.organization_id = p_organization_id
      ) r ON true
     WHERE x.connection_id = p_connection_id AND x.organization_id = p_organization_id
       AND x.object IN ('deal', 'company', 'person')
       AND x.tombstoned_at IS NULL AND x.remote_deleted_at IS NULL
       AND r.updated_at > GREATEST(x.created_at, COALESCE(x.last_pulled_at, x.created_at),
                                   COALESCE(x.last_pushed_at, x.created_at)) + interval '1 minute'
       AND NOT EXISTS (SELECT 1 FROM public.crm_sync_outbox o
                        WHERE o.connection_id = p_connection_id AND o.object = x.object
                          AND o.sellton_id = x.sellton_id
                          AND (o.status IN ('waiting', 'in_flight')
                               OR (o.status = 'failed' AND o.finished_at >= r.updated_at)))
     GROUP BY x.object, x.sellton_id
     ORDER BY min(r.updated_at)
     LIMIT v_limit
  ), unlinked AS (
    -- D21: a deal made in Sellton (by a person or by a reply) in the connection's push pipeline, not yet linked
    SELECT 'deal'::text AS object, d.id AS sellton_id, d.created_at
      FROM public.deals d
     WHERE d.organization_id = p_organization_id
       AND d.pipeline_id::text = v_conn.settings->>'push_pipeline_id'
       AND d.source_kind IS DISTINCT FROM 'crm_sync'
       AND d.created_at > v_conn.created_at
       AND NOT EXISTS (SELECT 1 FROM public.crm_external_ids x
                        WHERE x.organization_id = p_organization_id AND x.object = 'deal' AND x.sellton_id = d.id
                          AND x.connection_id = p_connection_id)
       AND NOT EXISTS (SELECT 1 FROM public.crm_sync_outbox o
                        WHERE o.connection_id = p_connection_id AND o.object = 'deal' AND o.sellton_id = d.id
                          AND (o.status IN ('waiting', 'in_flight')
                               -- 508: what it waited for is linked since: once more
                               OR (o.status = 'failed' AND NOT (o.error_code = 'create_not_certain' AND EXISTS (
                                     SELECT 1 FROM public.crm_external_ids x
                                      WHERE x.connection_id = p_connection_id AND x.organization_id = p_organization_id
                                        AND ((x.object = 'person' AND x.sellton_id = d.primary_contact_id)
                                             OR (x.object = 'company' AND x.sellton_id = d.company_id))
                                        AND x.tombstoned_at IS NULL AND x.remote_deleted_at IS NULL
                                        AND x.created_at > o.finished_at)))))
     ORDER BY d.created_at
     LIMIT v_limit
  ), queued AS (
    SELECT 0 AS part, row_number() OVER (ORDER BY op.at) AS n, 'person'::text AS object, op.sellton_id,
           'update'::text AS operation
      FROM opted op
    UNION ALL
    SELECT 1, row_number() OVER (ORDER BY ch.updated_at), ch.object, ch.sellton_id, 'update' FROM changed ch
     WHERE NOT (ch.object = 'person' AND ch.sellton_id IN (SELECT op.sellton_id FROM opted op))
    UNION ALL
    SELECT 1, row_number() OVER (ORDER BY u.created_at), u.object, u.sellton_id, 'create' FROM unlinked u
  )
  SELECT COALESCE(jsonb_agg(z.row), '[]'::jsonb) INTO v_rows FROM (
    SELECT jsonb_build_object('object', q.object, 'sellton_id', q.sellton_id, 'operation', q.operation) AS row
      FROM queued q ORDER BY q.part, q.n, q.operation LIMIT v_limit
  ) z;
  IF jsonb_array_length(v_rows) = 0 THEN
    RETURN jsonb_build_object('added', 0, 'dropped', 0, 'job_queued', false);
  END IF;
  RETURN public.crm_outbox_add(p_organization_id, p_connection_id, v_rows);
END;
$$;

-- 5. 501's admin settings ---------------------------------------------------------------------------------------------------
CREATE OR REPLACE FUNCTION public.crm_connection_admin_keys()
RETURNS text[]
LANGUAGE sql
IMMUTABLE
AS $$ SELECT ARRAY['mostly_private_ok', 'pull_filter_remote_id', 'pull_pipeline_remote_ids', 'pull_private_records', 'push_pipeline_id', 'watch_signals']::text[] $$;

-- Rights: service role only; what makes a hash is the functions' own --------------------------------------------------------
DO $$
DECLARE
  f text;
BEGIN
  FOREACH f IN ARRAY ARRAY[
    'FUNCTION public.crm_take_opt_outs(text, uuid, jsonb, text[], text[], text)',
    'FUNCTION public.crm_opt_out_erase_address(text, text)',
    'FUNCTION public.crm_opt_out_erase_workspace(text)',
    'FUNCTION public.crm_look_for_opt_outs(timestamptz)',
    'FUNCTION public.crm_note_opt_out()',
    'FUNCTION public.crm_carry_opt_out_note(bigint, timestamptz, integer)',
    'FUNCTION public.crm_carry_opt_outs(integer, numeric)',
    'FUNCTION public.crm_outbox_sweep(text, uuid, integer)',
    'FUNCTION public.crm_connection_admin_keys()'
  ] LOOP
    EXECUTE format('REVOKE ALL ON %s FROM PUBLIC, anon, authenticated', f);
    EXECUTE format('GRANT EXECUTE ON %s TO service_role', f);
  END LOOP;
  REVOKE ALL ON FUNCTION public.crm_opt_out_secret(text) FROM PUBLIC, anon, authenticated, service_role;
  REVOKE ALL ON FUNCTION public.crm_opt_out_hash(bytea, text, text) FROM PUBLIC, anon, authenticated, service_role;
  REVOKE ALL ON FUNCTION public.crm_opt_out_address(text) FROM PUBLIC, anon, authenticated, service_role;
END;
$$;

-- What is listed of a connection itself (that it cannot be told there who may see a record).
ALTER TABLE public.crm_sync_issues DROP CONSTRAINT IF EXISTS crm_sync_issues_object_check;
ALTER TABLE public.crm_sync_issues ADD CONSTRAINT crm_sync_issues_object_check CHECK (object IN (
  'user', 'company', 'person', 'pipeline', 'stage', 'offer', 'deal', 'deal_line', 'note', 'activity', 'label', 'close_reason', 'connection'));

-- Last, the lock on crm_connections. G2: nothing is done in a write of a connection any more.
DROP TRIGGER IF EXISTS trg_crm_reopen_opt_out_notes ON public.crm_connections;
DROP FUNCTION IF EXISTS public.crm_reopen_opt_out_notes();

NOTIFY pgrst, 'reload schema';
