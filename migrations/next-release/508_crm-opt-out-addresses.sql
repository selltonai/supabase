-- ============================================================
-- Migration: 508_crm-opt-out-addresses
-- Date:      2026-12-03
-- Purpose:   Who opted out stays opted out when the contact is made again (fifth check of the connector engine, 1), and G1 to G4
--            of the fifth check of 506 and 507.
--              1. crm_opt_out_addresses: the addresses that are opted out, as a hash salted with the workspace; no plain address.
--                 One rule: a contact that is made with such an address, or gets one, is set to Do Not Contact, and nothing else
--                 of it. The check is a BEFORE trigger on contacts (the app and the jobs write contacts in about twenty places,
--                 and a place that forgot it would be silent); it runs only when the email, the Do Not Contact or the
--                 unsubscribe of a row changes, and never fails a write.
--                 Fed by: what a connector reads (crm_take_opt_outs: linked or not, private, filtered, deleted, tombstoned), and
--                 by the same trigger by a Do Not Contact or an unsubscribe of a contact in Sellton. A contact that is
--                 deleted keeps its row here: that is what the table is for.
--                 Taken off in Sellton: the row is marked cleared (it opts out nobody), and contacts.opt_out_cleared_at
--                 says when. A read from before that, and one of a record that did not change there since, sets nothing.
--                 The tag of an address ("name+tag@...") says nothing: it is one address, for opt-outs only.
--              2. crm_carry_opt_outs (506) looks once a minute for two things: a contact that was being made while its
--                 address was being written here, and a note whose contacts were out of reach (a disconnected connection)
--                 and are in reach again (G1). The trigger on crm_connections that did the second is gone (G2).
--              3. crm_carry_opt_out_note (506): a contact that was deleted within the minute (G3), one that a person took
--                 the flag off since (G4), more than 500 in one person (listed). crm_note_opt_out keeps the unsubscribe's time.
--              4. crm_outbox_sweep (507): a deal whose push ended create_not_certain goes once more when its person or its
--                 company is linked since.
-- Retention: a row stays as long as its workspace (it goes with the organization); a cleared one a year. What an erasure of a
--            person has to remove: docs/CONTRACT_CRM.md 9.11.
-- Projects:  selltonai-database/supabase (owner); selltonai-modal sellton_api/services/crm_connect (resolver.py, store.py).
-- Contract:  Additive. Five bodies of 506 and 507 replaced, each only as said above; crm_reopen_opt_out_notes() goes.
-- Depends:   482, 501, 502, 506, 507.
-- Rollback:  rollback/508_crm-opt-out-addresses.rollback.sql
-- ============================================================

SET LOCAL lock_timeout = '10s';

-- 1. The addresses ----------------------------------------------------------------------------------------------------------
CREATE TABLE IF NOT EXISTS public.crm_opt_out_addresses (
  organization_id text NOT NULL REFERENCES public.organization(id) ON DELETE CASCADE,
  address_hash    bytea NOT NULL CHECK (octet_length(address_hash) = 32),
  source          text NOT NULL CHECK (source IN ('sellton', 'crm')),
  at              timestamptz NOT NULL DEFAULT clock_timestamp(),
  cleared_at      timestamptz,
  PRIMARY KEY (organization_id, address_hash)
);
CREATE INDEX IF NOT EXISTS idx_crm_opt_out_addresses_new ON public.crm_opt_out_addresses (at) WHERE source = 'crm' AND cleared_at IS NULL;
CREATE INDEX IF NOT EXISTS idx_crm_opt_out_addresses_cleared ON public.crm_opt_out_addresses (cleared_at) WHERE cleared_at IS NOT NULL;
ALTER TABLE public.crm_opt_out_addresses ENABLE ROW LEVEL SECURITY;
REVOKE ALL ON public.crm_opt_out_addresses FROM PUBLIC, anon, authenticated;
GRANT SELECT, INSERT, UPDATE, DELETE ON public.crm_opt_out_addresses TO service_role;
COMMENT ON TABLE public.crm_opt_out_addresses IS
  'The email addresses of a workspace that are opted out (crm_opt_out_hash; no plain address): a contact that is made with one, or gets one, is set to Do Not Contact. source: crm when a connector ever said so. cleared_at: a person took it off in Sellton; the row then only keeps an older read from setting it again, and goes after a year.';

-- The one place that says which addresses are the same: case and the tag (what follows a plus) do not count. NULL: no address.
CREATE OR REPLACE FUNCTION public.crm_opt_out_hash(p_organization_id text, p_email text)
RETURNS bytea
LANGUAGE plpgsql
IMMUTABLE PARALLEL SAFE
AS $$
DECLARE
  v_email text := lower(btrim(p_email));
BEGIN
  IF v_email IS NULL OR strpos(v_email, '@') < 2 THEN
    RETURN NULL;
  END IF;
  IF strpos(v_email, '+') > 1 THEN
    v_email := regexp_replace(v_email, '^([^+@]+)\+[^@]*@', '\1@');
  END IF;
  RETURN sha256(convert_to(p_organization_id || ':' || v_email, 'UTF8'));
END;
$$;

-- The BEFORE trigger on contacts. It reads and writes the row of the table above that this contact's address is, and NEW; no other
-- contact. A tenth of a second for a lock and every fault caught: the write it belongs to stands, whatever becomes of this.
CREATE OR REPLACE FUNCTION public.crm_opt_out_address()
RETURNS trigger
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = public, pg_temp
SET lock_timeout = '100ms'
AS $$
DECLARE
  v_before bytea;
  v_hash bytea := public.crm_opt_out_hash(NEW.organization_id, NEW.email);
  v_is boolean := COALESCE(NEW.do_not_contact, false) OR NEW.unsubscribed_at IS NOT NULL;
  v_was boolean := false;
BEGIN
  IF TG_OP = 'UPDATE' THEN
    v_before := public.crm_opt_out_hash(OLD.organization_id, OLD.email);
    v_was := COALESCE(OLD.do_not_contact, false) OR OLD.unsubscribed_at IS NOT NULL;
    IF (COALESCE(OLD.do_not_contact, false) AND NOT COALESCE(NEW.do_not_contact, false))
       OR (OLD.unsubscribed_at IS NOT NULL AND NEW.unsubscribed_at IS NULL) THEN
      NEW.opt_out_cleared_at := clock_timestamp();
    END IF;
    IF v_was AND NOT v_is THEN   -- taken off
      UPDATE public.crm_opt_out_addresses a SET cleared_at = clock_timestamp()
       WHERE a.organization_id = OLD.organization_id AND a.address_hash = v_before AND a.cleared_at IS NULL;
    END IF;
  END IF;
  IF v_hash IS NULL OR (NOT v_is AND v_hash IS NOT DISTINCT FROM v_before) THEN
    RETURN NEW;
  END IF;
  IF EXISTS (SELECT 1 FROM public.crm_opt_out_addresses a
              WHERE a.organization_id = NEW.organization_id AND a.address_hash = v_hash AND a.cleared_at IS NULL) THEN
    IF NOT v_is THEN
      NEW.do_not_contact := true;
    END IF;
  ELSIF v_is THEN
    INSERT INTO public.crm_opt_out_addresses AS a (organization_id, address_hash, source)
    VALUES (NEW.organization_id, v_hash, 'sellton')
    ON CONFLICT (organization_id, address_hash) DO UPDATE SET source = 'sellton', at = clock_timestamp(), cleared_at = NULL
     WHERE a.cleared_at IS NOT NULL;
  END IF;
  RETURN NEW;
EXCEPTION WHEN query_canceled OR OTHERS THEN
  RAISE WARNING 'crm_opt_out_address: contact %: %', NEW.id, SQLSTATE;
  RETURN NEW;
END;
$$;

-- What a connector read: p_people [{contact_id (of its link, or null), emails [..], read_at, changed_at (there)}]. Their addresses
-- are remembered, and the linked contact and whoever has one of the addresses is set to Do Not Contact. What a person took off in
-- Sellton stays off for a read from before that, and, where the remote already said it, for a record that did not change there
-- since. Answers {set [contact ids], refused [{id, reason}], shared [{person (index), address (a mark)}]}: shared are the newly
-- remembered addresses that more than one contact or person has or that name a role. A lock or a deadlock ends the call.
CREATE OR REPLACE FUNCTION public.crm_take_opt_outs(p_organization_id text, p_people jsonb)
RETURNS jsonb
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = public, pg_temp
AS $$
DECLARE
  v_said jsonb;
  v_one record;
  v_set uuid[] := '{}'::uuid[];
  v_refused jsonb := '[]'::jsonb;
  v_shared jsonb;
BEGIN
  IF p_organization_id IS NULL OR p_people IS NULL OR jsonb_typeof(p_people) <> 'array' OR jsonb_array_length(p_people) > 1000 THEN
    RAISE EXCEPTION 'crm_take_opt_outs: workspace and an array of at most 1000 people are required' USING ERRCODE = '22023';
  END IF;
  -- the addresses they say; counts: not taken off here since
  SELECT COALESCE(jsonb_agg(jsonb_build_object('n', s.n, 'hash', encode(s.hash, 'hex'), 'role', s.role,
                                               'counts', COALESCE(
           a.cleared_at IS NULL OR s.changed_at > a.cleared_at
           OR (s.read_at > a.cleared_at AND (a.source <> 'crm' OR s.changed_at IS NULL)), false))), '[]'::jsonb) INTO v_said
    FROM (SELECT p.n - 1 AS n, public.crm_opt_out_hash(p_organization_id, e.email) AS hash,
                 COALESCE((p.v->>'read_at')::timestamptz, now()) AS read_at, (p.v->>'changed_at')::timestamptz AS changed_at,
                 split_part(lower(btrim(e.email)), '@', 1) = ANY (ARRAY[
                   'info', 'office', 'contact', 'kontakt', 'hello', 'hallo', 'mail', 'post', 'team', 'sales', 'marketing', 'support',
                   'help', 'service', 'admin', 'administration', 'billing', 'accounts', 'accounting', 'finance', 'hr', 'jobs',
                   'careers', 'press', 'legal', 'privacy', 'noreply', 'no-reply', 'reception', 'enquiries', 'inquiries']) AS role
            FROM jsonb_array_elements(p_people) WITH ORDINALITY AS p(v, n)
           CROSS JOIN LATERAL jsonb_array_elements_text(
             CASE WHEN jsonb_typeof(p.v->'emails') = 'array' THEN p.v->'emails' ELSE '[]'::jsonb END) AS e(email)) s
    LEFT JOIN public.crm_opt_out_addresses a ON a.organization_id = p_organization_id AND a.address_hash = s.hash
   WHERE s.hash IS NOT NULL;

  -- the contacts first, as the app's own writes lock them: a contact, then its address
  FOR v_one IN
    WITH people AS (
      SELECT (p.v->>'contact_id')::uuid AS contact_id, COALESCE((p.v->>'read_at')::timestamptz, now()) AS read_at,
             (p.v->>'changed_at')::timestamptz AS changed_at, p.n - 1 AS n
        FROM jsonb_array_elements(p_people) WITH ORDINALITY AS p(v, n)
    ), held AS (
      SELECT ct.id, ct.opt_out_cleared_at AS cleared, p.n, p.read_at, p.changed_at
        FROM people p JOIN public.contacts ct ON ct.id = p.contact_id AND ct.organization_id = p_organization_id
      UNION ALL
      SELECT ct.id, ct.opt_out_cleared_at, p.n, p.read_at, p.changed_at
        FROM jsonb_array_elements(v_said) AS s(v)
        JOIN people p ON p.n = (s.v->>'n')::integer
        JOIN public.contacts ct ON ct.organization_id = p_organization_id AND ct.email <> ''
                               AND public.crm_opt_out_hash(ct.organization_id, ct.email) = decode(s.v->>'hash', 'hex')
       WHERE (s.v->>'counts')::boolean
    )
    SELECT h.id, max(GREATEST(h.read_at, h.changed_at)) AS until FROM held h
     WHERE h.cleared IS NULL OR h.changed_at > h.cleared
        OR (h.read_at > h.cleared AND (h.changed_at IS NULL OR NOT EXISTS (   -- it said so before that, of this very state
              SELECT 1 FROM jsonb_array_elements(v_said) AS s(v)
                JOIN public.crm_opt_out_addresses a ON a.organization_id = p_organization_id AND a.address_hash = decode(s.v->>'hash', 'hex')
               WHERE (s.v->>'n')::integer = h.n AND a.source = 'crm' AND a.at < h.cleared)))
     GROUP BY h.id ORDER BY h.id
  LOOP
    BEGIN
      UPDATE public.contacts ct SET do_not_contact = true, updated_at = now()
       WHERE ct.id = v_one.id AND ct.organization_id = p_organization_id AND ct.do_not_contact IS DISTINCT FROM true
         AND (ct.opt_out_cleared_at IS NULL OR ct.opt_out_cleared_at < v_one.until);
      IF FOUND THEN
        v_set := v_set || v_one.id;
      END IF;
    EXCEPTION
      WHEN serialization_failure OR deadlock_detected OR lock_not_available OR query_canceled THEN
        RAISE;
      WHEN OTHERS THEN
        v_refused := v_refused || jsonb_build_object('id', v_one.id, 'reason', 'refused:' || SQLSTATE);
    END;
  END LOOP;

  WITH said AS (
    SELECT decode(s.v->>'hash', 'hex') AS hash, min((s.v->>'n')::integer) AS n, count(DISTINCT s.v->>'n') AS people,
           bool_or((s.v->>'role')::boolean) AS role
      FROM jsonb_array_elements(v_said) AS s(v) WHERE (s.v->>'counts')::boolean GROUP BY 1
  ), kept AS (
    INSERT INTO public.crm_opt_out_addresses AS a (organization_id, address_hash, source)
    SELECT p_organization_id, said.hash, 'crm' FROM said ORDER BY said.hash
    ON CONFLICT (organization_id, address_hash) DO UPDATE SET source = 'crm', at = clock_timestamp(), cleared_at = NULL
     WHERE a.source <> 'crm' OR a.cleared_at IS NOT NULL
    RETURNING a.address_hash
  )
  SELECT COALESCE(jsonb_agg(jsonb_build_object('person', said.n, 'address', left(encode(said.hash, 'hex'), 12)) ORDER BY said.n),
                  '[]'::jsonb) INTO v_shared
    FROM said JOIN kept ON kept.address_hash = said.hash
   WHERE said.role OR said.people > 1
      OR (SELECT count(*) FROM public.contacts ct WHERE ct.organization_id = p_organization_id AND ct.email <> ''
             AND public.crm_opt_out_hash(ct.organization_id, ct.email) = said.hash) > 1;
  RETURN jsonb_build_object('set', to_jsonb(v_set), 'refused', v_refused, 'shared', v_shared);
END;
$$;

-- 2. Once a minute ----------------------------------------------------------------------------------------------------------
-- A contact that was being made while its address was being remembered (neither saw the other), and G1: the notes that left
-- contacts out because their connection was disconnected (missed) and reach some of them again. A note that does not is looked at
-- again in ten minutes. Whether the opt-out still stands, and what was taken off since, crm_carry_opt_out_note sees to.
CREATE OR REPLACE FUNCTION public.crm_look_for_opt_outs()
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
  BEGIN
    UPDATE public.contacts ct SET do_not_contact = true, updated_at = now()
      FROM public.crm_opt_out_addresses a
     WHERE a.source = 'crm' AND a.cleared_at IS NULL AND a.at > now() - interval '10 minutes'
       AND ct.organization_id = a.organization_id AND ct.email <> ''
       AND public.crm_opt_out_hash(ct.organization_id, ct.email) = a.address_hash
       AND ct.do_not_contact IS DISTINCT FROM true
       AND (ct.opt_out_cleared_at IS NULL OR ct.opt_out_cleared_at < a.at);
  EXCEPTION WHEN query_canceled OR OTHERS THEN   -- ten times
    RAISE WARNING 'crm_look_for_opt_outs: %', SQLSTATE;
  END;
  FOR v IN
    SELECT n.id, n.organization_id, n.contact_id, n.missed FROM public.crm_opt_out_notes n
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
           targets = CASE WHEN cardinality(v_live) = 0 THEN n.targets ELSE v_live END,
           missed = NULLIF(ARRAY(SELECT t FROM unnest(n.missed) t WHERE NOT t = ANY (v_live)), '{}'::uuid[]),
           tries = 0, run_after = now() + CASE WHEN cardinality(v_live) = 0 THEN interval '10 minutes' ELSE interval '0' END
     WHERE n.id = v.id;
  END LOOP;
END;
$$;

-- 3. 506's bodies -----------------------------------------------------------------------------------------------------------
-- G2: nothing is done in a write of a connection any more.
DROP TRIGGER IF EXISTS trg_crm_reopen_opt_out_notes ON public.crm_connections;
DROP FUNCTION IF EXISTS public.crm_reopen_opt_out_notes();
ALTER TABLE public.crm_opt_out_notes ADD COLUMN IF NOT EXISTS left_at timestamptz;
COMMENT ON COLUMN public.crm_opt_out_notes.left_at IS 'The unsubscribe the contact had when the note was written: carried when the contact is gone.';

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

CREATE OR REPLACE FUNCTION public.crm_carry_opt_out_note(p_id bigint)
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
  v_one uuid;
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
    v_want := ARRAY(SELECT t FROM unnest(COALESCE(v.targets, v_all)) t WHERE t = ANY (v_all) ORDER BY t);
    v_missed := ARRAY(SELECT t FROM unnest(v_want) t WHERE NOT COALESCE(t = ANY (v_live), false));
    IF cardinality(v_flags) = 0 THEN
      v_result := CASE v.flag WHEN 'check' THEN 'nothing' ELSE 'superseded' END;
      v_missed := '{}'::uuid[];
    ELSIF cardinality(v_want) = 0 THEN
      v_result := 'not_merged';
    ELSE
      FOREACH v_one IN ARRAY v_want LOOP
        CONTINUE WHEN v_one = ANY (v_missed);
        BEGIN
          UPDATE public.contacts ct
             SET do_not_contact = ct.do_not_contact OR 'do_not_contact' = ANY (v_flags),
                 unsubscribed_at = COALESCE(ct.unsubscribed_at, CASE WHEN 'unsubscribed_at' = ANY (v_flags) THEN v_contact.left_at END),
                 updated_at = now()
           WHERE ct.id = v_one AND ct.organization_id = v.organization_id
             AND (ct.opt_out_cleared_at IS NULL OR ct.opt_out_cleared_at < v.at)   -- taken off by hand since: it stays off (508)
             AND (('do_not_contact' = ANY (v_flags) AND ct.do_not_contact IS DISTINCT FROM true)
                  OR ('unsubscribed_at' = ANY (v_flags) AND ct.unsubscribed_at IS NULL));
        EXCEPTION WHEN query_canceled OR OTHERS THEN   -- the others are carried; the note waits for this one
          v_failed := v_failed || v_one;
          v_error := SQLSTATE;
        END;
      END LOOP;
      v_result := CASE WHEN cardinality(v_failed) > 0 THEN NULL
                       WHEN cardinality(v_missed) = cardinality(v_want) THEN 'disconnected' ELSE 'carried' END;
    END IF;
  END IF;
  UPDATE public.crm_opt_out_notes n
     SET done_at = CASE WHEN v_result IS NOT NULL THEN now() END, result = v_result,
         targets = CASE WHEN v_result IS NULL THEN v_failed ELSE n.targets END,
         missed = NULLIF(ARRAY(SELECT DISTINCT t FROM unnest(COALESCE(n.missed, '{}'::uuid[]) || COALESCE(v_missed, '{}'::uuid[])) t),
                         '{}'::uuid[])
   WHERE n.id = v.id;
  IF v_result IS NULL THEN
    PERFORM public.crm_opt_out_note_failed(v.id, v_error);
  END IF;
  RETURN COALESCE(v_result, 'waits');
END;
$$;

CREATE OR REPLACE PROCEDURE public.crm_carry_opt_outs(p_limit integer DEFAULT 500, p_seconds numeric DEFAULT 20)
LANGUAGE plpgsql
AS $$
DECLARE
  v_until timestamptz := clock_timestamp() + make_interval(secs => LEAST(GREATEST(COALESCE(p_seconds, 20), 1), 50));
  v_id bigint := 0;
  v_lock bigint := hashtextextended('crm_carry_opt_outs', 0);
BEGIN
  IF NOT pg_try_advisory_lock(v_lock) THEN
    RETURN;
  END IF;
  BEGIN   -- 508
    PERFORM public.crm_look_for_opt_outs();
  EXCEPTION WHEN query_canceled OR OTHERS THEN   -- the next run looks again
    RAISE WARNING 'crm_carry_opt_outs: not looked: %', SQLSTATE;
  END;
  COMMIT;
  FOR i IN 1..LEAST(GREATEST(COALESCE(p_limit, 500), 1), 5000) LOOP
    SELECT n.id INTO v_id FROM public.crm_opt_out_notes n
     WHERE n.done_at IS NULL AND n.run_after <= clock_timestamp() AND n.id > v_id ORDER BY n.id LIMIT 1;
    EXIT WHEN v_id IS NULL;
    BEGIN
      PERFORM public.crm_carry_opt_out_note(v_id);
    EXCEPTION WHEN query_canceled OR OTHERS THEN
      RAISE WARNING 'crm_carry_opt_outs: note % not carried: %', v_id, SQLSTATE;
      BEGIN
        PERFORM public.crm_opt_out_note_failed(v_id, SQLSTATE);
      EXCEPTION WHEN query_canceled OR OTHERS THEN   -- it stays open and due
        RAISE WARNING 'crm_carry_opt_outs: note % not put back: %', v_id, SQLSTATE;
      END;
    END;
    COMMIT;
    EXIT WHEN clock_timestamp() >= v_until;
  END LOOP;
  DELETE FROM public.crm_opt_out_notes d WHERE d.id IN (
    SELECT n.id FROM public.crm_opt_out_notes n
     WHERE n.done_at < now() - interval '30 days' AND (n.missed IS NULL OR n.done_at < now() - interval '1 year') LIMIT 1000);
  DELETE FROM public.crm_opt_out_addresses a WHERE (a.organization_id, a.address_hash) IN (
    SELECT c.organization_id, c.address_hash FROM public.crm_opt_out_addresses c
     WHERE c.cleared_at < now() - interval '1 year' LIMIT 1000);
  COMMIT;
  PERFORM pg_advisory_unlock(v_lock);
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

-- Rights: service role only -------------------------------------------------------------------------------------------------
DO $$
DECLARE
  f text;
BEGIN
  FOREACH f IN ARRAY ARRAY[
    'FUNCTION public.crm_opt_out_address()',
    'FUNCTION public.crm_take_opt_outs(text, jsonb)',
    'FUNCTION public.crm_look_for_opt_outs()',
    'FUNCTION public.crm_note_opt_out()',
    'FUNCTION public.crm_carry_opt_out_note(bigint)',
    'PROCEDURE public.crm_carry_opt_outs(integer, numeric)',
    'FUNCTION public.crm_outbox_sweep(text, uuid, integer)'
  ] LOOP
    EXECUTE format('REVOKE ALL ON %s FROM PUBLIC, anon, authenticated', f);
    EXECUTE format('GRANT EXECUTE ON %s TO service_role', f);
  END LOOP;
END;
$$;
-- an index holds it, so whoever writes contacts runs it: it reads nothing and tells only what it was given
REVOKE ALL ON FUNCTION public.crm_opt_out_hash(text, text) FROM PUBLIC;
GRANT EXECUTE ON FUNCTION public.crm_opt_out_hash(text, text) TO anon, authenticated, service_role;

-- Last: what takes a lock on contacts, others write it.
ALTER TABLE public.contacts ADD COLUMN IF NOT EXISTS opt_out_cleared_at timestamptz;
COMMENT ON COLUMN public.contacts.opt_out_cleared_at IS
  'When a person took the Do Not Contact or the unsubscribe off this contact (508, written by trg_crm_opt_out_address only).';
CREATE INDEX IF NOT EXISTS idx_contacts_opt_out_hash
  ON public.contacts (public.crm_opt_out_hash(organization_id, email)) WHERE email <> '';

DROP TRIGGER IF EXISTS trg_crm_opt_out_address_made ON public.contacts;
CREATE TRIGGER trg_crm_opt_out_address_made
  BEFORE INSERT ON public.contacts
  FOR EACH ROW WHEN (NEW.email <> '')
  EXECUTE FUNCTION public.crm_opt_out_address();
DROP TRIGGER IF EXISTS trg_crm_opt_out_address ON public.contacts;
CREATE TRIGGER trg_crm_opt_out_address
  BEFORE UPDATE OF email, do_not_contact, unsubscribed_at ON public.contacts
  FOR EACH ROW
  WHEN (OLD.email IS DISTINCT FROM NEW.email OR OLD.do_not_contact IS DISTINCT FROM NEW.do_not_contact
        OR OLD.unsubscribed_at IS DISTINCT FROM NEW.unsubscribed_at)
  EXECUTE FUNCTION public.crm_opt_out_address();

-- who is opted out today
INSERT INTO public.crm_opt_out_addresses (organization_id, address_hash, source, at)
SELECT DISTINCT ON (1, 2) ct.organization_id, public.crm_opt_out_hash(ct.organization_id, ct.email), 'sellton',
       COALESCE(ct.unsubscribed_at, ct.updated_at, now())
  FROM public.contacts ct
  JOIN public.organization o ON o.id = ct.organization_id
 WHERE (ct.do_not_contact OR ct.unsubscribed_at IS NOT NULL) AND public.crm_opt_out_hash(ct.organization_id, ct.email) IS NOT NULL
 ORDER BY 1, 2, 4
ON CONFLICT DO NOTHING;

NOTIFY pgrst, 'reload schema';
