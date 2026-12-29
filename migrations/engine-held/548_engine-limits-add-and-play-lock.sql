-- ============================================================
-- Migration: 548_engine-limits-add-and-play-lock (stage: next-release/548; renumber at promotion if 548 is taken)
-- Renumbered: 533 to 548 on 2026-12-14 (stage took 533 to 547 for the CRM, LinkedIn and outreach work).
-- Date:      2026-12-04
-- Card:      D1-6, lane E's asks (board/inbox/D1: 2026-11-27 E-ASK engine-limits atomic add; 2026-11-26 E-INFO
--            play-lock function). Feeds E-M1 (the spend rows, GAP-1047 / B-1060; the play lock, R2).
-- Purpose:   1. engine_limits_add: one statement that adds a counts object to an engine_limits row (444) key by key,
--               making the row when there is none (INSERT ... ON CONFLICT DO UPDATE). Several engine processes adding
--               to one row never lose a count, so the engine's read-then-check-updated_at loop (state_rows.in_row)
--               and the counts it owes after 10 lost tries (E-M1e) can go. Answers the row's counts after the add.
--            2. engine_play_leases + engine_play_lock / engine_play_unlock: one holder per play across processes, so
--               the API can run more than one (today `api/plays.py`'s play_lock is a threading.Lock, one process).
-- Design of the play lock (why a lease row, not an advisory lock):
--            The engine reaches the database only through PostgREST (supabase-py; no direct Postgres connection).
--            Every RPC is its own transaction on a pooled connection. pg_try_advisory_xact_lock inside an RPC is
--            released when that RPC returns, before the engine runs the turn, so it would guard nothing. A
--            session-level pg_advisory_lock would stay on whichever pooled connection served the call: the release
--            would usually go to another connection and fail, and the lock would outlive the holder. So the lock is a
--            row: (workspace, play) -> holder and an end time. engine_play_lock takes a free play, or one whose lease
--            ran out, or renews the caller's own lease (same holder); engine_play_unlock releases only the caller's.
--            The end time is the database's clock, so the processes' clocks do not matter, and a holder that dies
--            frees the play when its lease runs out. A lease can still run out under a slow holder; the play's
--            revision check on save (S6d, PlayConflict) stays the guard against two writers, as the wave plan's step
--            says ("the row's revision plus a lock per play").
-- Projects:  sellton-new-engine (the only caller). selltonai, selltonai-modal, backoffice, mobile: none.
-- Contract:  Additive. One new, empty table and three functions. Nothing changes in engine_limits or its rows; the
--            engine's current writes (upsert and in_row) keep working beside engine_limits_add (it moves updated_at
--            through 444's trigger, so in_row sees its adds). Service role only: RLS on with no policies, anon and
--            authenticated get no privileges (as 444). SECURITY INVOKER: the functions run with the service role's
--            own rights on 444's tables.
-- Depends:   444 (engine_limits, engine_set_updated_at), public.organization.
-- Rollback:  rollback/548_engine-limits-add-and-play-lock.rollback.sql
-- Re-apply:  idempotent (IF NOT EXISTS, OR REPLACE, DROP TRIGGER IF EXISTS); a second run changes nothing.
-- Test:      tests/run-engine-limits-add-and-play-lock-contract.sh (disposable local Postgres only).
-- ============================================================

SET LOCAL lock_timeout = '10s';

-- ---- 1. engine_limits_add ----------------------------------------------------------------------------------
-- p_kind 'month' or 'day' (a 'limit' row holds no counts); p_period '2026-12' or '2026-12-04'; p_user_id '' or NULL
-- is the workspace's own row. p_counts an object of numbers: each key is added to the row's (a missing key counts 0),
-- the row's other keys stay. Refused (22023): another kind, an empty period, counts that are not an object of numbers.
-- An unknown workspace is refused by 444's key (23503).
CREATE OR REPLACE FUNCTION public.engine_limits_add(
  p_org_id text, p_user_id text, p_kind text, p_period text, p_counts jsonb
)
RETURNS jsonb
LANGUAGE plpgsql
SECURITY INVOKER
SET search_path = public, pg_temp
AS $$
DECLARE
  v_counts jsonb;
BEGIN
  IF p_kind IS NULL OR p_kind NOT IN ('month', 'day') THEN
    RAISE EXCEPTION 'engine_limits_add: kind must be month or day, not %', coalesce(p_kind, 'NULL') USING ERRCODE = '22023';
  END IF;
  IF coalesce(p_period, '') = '' THEN
    RAISE EXCEPTION 'engine_limits_add: a % row needs a period', p_kind USING ERRCODE = '22023';
  END IF;
  IF p_counts IS NULL OR jsonb_typeof(p_counts) <> 'object'
     OR EXISTS (SELECT 1 FROM jsonb_each(p_counts) e WHERE jsonb_typeof(e.value) <> 'number') THEN
    RAISE EXCEPTION 'engine_limits_add: counts must be an object of numbers' USING ERRCODE = '22023';
  END IF;

  INSERT INTO public.engine_limits AS l (organization_id, user_id, kind, period, counts)
  VALUES (p_org_id, coalesce(p_user_id, ''), p_kind, p_period, p_counts)
  ON CONFLICT (organization_id, user_id, kind, period) DO UPDATE
     SET counts = (
       SELECT coalesce(jsonb_object_agg(k.key,
                CASE WHEN EXCLUDED.counts ? k.key
                     THEN to_jsonb(coalesce((l.counts ->> k.key)::numeric, 0) + (EXCLUDED.counts ->> k.key)::numeric)
                     ELSE l.counts -> k.key END), '{}'::jsonb)
         FROM (SELECT jsonb_object_keys(l.counts) UNION SELECT jsonb_object_keys(EXCLUDED.counts)) AS k(key)
     )
  RETURNING l.counts INTO v_counts;
  RETURN v_counts;
END;
$$;

COMMENT ON FUNCTION public.engine_limits_add(text, text, text, text, jsonb) IS
  '548: adds p_counts to an engine_limits month or day row key by key in one statement (makes the row when none), and answers the row''s counts after the add. Service role only.';

-- ---- 2. engine_play_leases and the lock functions -------------------------------------------------------------
-- One row a play while it is held. holder: the caller's token for one hold (a new random id each time the engine
-- takes the play, never one per process: two requests in one process must not share a hold). expires_at: when the
-- hold ends by itself. No key on the play: plays are campaigns rows, and a lease on a deleted play only runs out.
CREATE TABLE IF NOT EXISTS public.engine_play_leases (
  organization_id text NOT NULL REFERENCES public.organization(id) ON DELETE CASCADE,
  play_id text NOT NULL CHECK (play_id <> ''),
  holder text NOT NULL CHECK (holder <> ''),
  expires_at timestamptz NOT NULL,
  created_at timestamptz NOT NULL DEFAULT now(),
  updated_at timestamptz NOT NULL DEFAULT now(),
  PRIMARY KEY (organization_id, play_id)
);

DROP TRIGGER IF EXISTS engine_play_leases_updated_at ON public.engine_play_leases;
CREATE TRIGGER engine_play_leases_updated_at BEFORE UPDATE ON public.engine_play_leases
  FOR EACH ROW EXECUTE FUNCTION public.engine_set_updated_at();
REVOKE ALL ON TABLE public.engine_play_leases FROM PUBLIC, anon, authenticated;
GRANT ALL ON TABLE public.engine_play_leases TO service_role;
ALTER TABLE public.engine_play_leases ENABLE ROW LEVEL SECURITY;  -- no policies, on purpose (as 444)

COMMENT ON TABLE public.engine_play_leases IS
  '548: who holds a play (one engine request at a time, across processes) and until when. Written only by engine_play_lock and engine_play_unlock. Service role only.';

-- true: the caller holds the play until now() + p_seconds (taken, or renewed when p_holder already held it).
-- false: another holder's lease has not run out; try again later. It never waits for a holder, only for another
-- call on the same play still in its own (one statement) transaction. Refused (22023): an empty play or holder,
-- p_seconds outside 1..900.
CREATE OR REPLACE FUNCTION public.engine_play_lock(
  p_org_id text, p_play_id text, p_holder text, p_seconds integer DEFAULT 60
)
RETURNS boolean
LANGUAGE plpgsql
SECURITY INVOKER
SET search_path = public, pg_temp
AS $$
DECLARE
  v_taken boolean;
BEGIN
  IF coalesce(p_play_id, '') = '' OR coalesce(p_holder, '') = '' THEN
    RAISE EXCEPTION 'engine_play_lock: play and holder are needed' USING ERRCODE = '22023';
  END IF;
  IF p_seconds IS NULL OR p_seconds NOT BETWEEN 1 AND 900 THEN
    RAISE EXCEPTION 'engine_play_lock: seconds must be 1 to 900, not %', coalesce(p_seconds::text, 'NULL')
      USING ERRCODE = '22023';
  END IF;

  INSERT INTO public.engine_play_leases AS l (organization_id, play_id, holder, expires_at)
  VALUES (p_org_id, p_play_id, p_holder, now() + make_interval(secs => p_seconds))
  ON CONFLICT (organization_id, play_id) DO UPDATE
     SET holder = EXCLUDED.holder, expires_at = EXCLUDED.expires_at
   WHERE l.holder = EXCLUDED.holder OR l.expires_at <= now()
  RETURNING true INTO v_taken;
  RETURN coalesce(v_taken, false);
END;
$$;

-- true: the caller's hold is released. false: it held nothing (already released, or its lease ran out and another
-- took the play).
CREATE OR REPLACE FUNCTION public.engine_play_unlock(p_org_id text, p_play_id text, p_holder text)
RETURNS boolean
LANGUAGE sql
SECURITY INVOKER
SET search_path = public, pg_temp
AS $$
  WITH gone AS (
    DELETE FROM public.engine_play_leases
     WHERE organization_id = p_org_id AND play_id = p_play_id AND holder = p_holder
    RETURNING 1
  )
  SELECT count(*) > 0 FROM gone;
$$;

COMMENT ON FUNCTION public.engine_play_lock(text, text, text, integer) IS
  '548: takes or renews the hold on a play for p_seconds (1..900, default 60); false while another holder''s lease runs. Service role only.';
COMMENT ON FUNCTION public.engine_play_unlock(text, text, text) IS
  '548: releases the caller''s hold on a play; false when it held none. Service role only.';

-- Access: the service role only (as 444).
REVOKE ALL ON FUNCTION public.engine_limits_add(text, text, text, text, jsonb) FROM PUBLIC, anon, authenticated;
REVOKE ALL ON FUNCTION public.engine_play_lock(text, text, text, integer) FROM PUBLIC, anon, authenticated;
REVOKE ALL ON FUNCTION public.engine_play_unlock(text, text, text) FROM PUBLIC, anon, authenticated;
GRANT EXECUTE ON FUNCTION public.engine_limits_add(text, text, text, text, jsonb) TO service_role;
GRANT EXECUTE ON FUNCTION public.engine_play_lock(text, text, text, integer) TO service_role;
GRANT EXECUTE ON FUNCTION public.engine_play_unlock(text, text, text) TO service_role;

NOTIFY pgrst, 'reload schema';

-- Verify (read-only): the table with RLS on, and the three functions.
SELECT 'engine_play_leases' AS item, relrowsecurity::text AS state FROM pg_class WHERE oid = 'public.engine_play_leases'::regclass
UNION ALL
SELECT p.oid::regprocedure::text, 'function' FROM pg_proc p
 WHERE p.pronamespace = 'public'::regnamespace AND p.proname IN ('engine_limits_add', 'engine_play_lock', 'engine_play_unlock');
