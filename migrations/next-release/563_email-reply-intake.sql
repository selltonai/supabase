-- ============================================================
-- Migration: 563_email-reply-intake (stage: next-release/563; renumber at promotion if 563 is taken)
-- Date:      2026-12-17
-- Purpose:   Reply lane 5 (PLAN_REPLY_HANDLING_FIXES_2026_12_10.md, decisions 11 and 13, confirmed by Borce).
--            A durable intake for inbound email replies. Modal stores the reply (POST /webhook/incoming-emails)
--            before it reads it and answers 2xx only once the row is stored. A worker claims one row with a lease
--            and reads it; a sweeper every 2 minutes puts a row whose lease ran out back, up to 3 tries, then the
--            row is failed and the owner gets a "Reply not read" task.
--            Decision 13: a repeat is read once. The key is the workspace plus the RFC Message-ID (the header, never
--            the Gmail or IMAP id). A row that failed is read again when the same reply is delivered again.
--            One reply at a time per person (contact, else the sender address), oldest first.
-- Projects:  selltonai-database/supabase (owner); selltonai-modal (sellton_api/services/reply_intake.py) is the
--            only reader and writer. A missing table never loses a reply: Modal then reads the reply at once, as before.
-- Contract:  Additive. No existing table, column, function or row changes. Safe to run twice.
-- Rollback:  rollback/563_email-reply-intake.rollback.sql
-- ============================================================

CREATE TABLE IF NOT EXISTS public.email_reply_intake (
  id UUID PRIMARY KEY DEFAULT gen_random_uuid(),
  organization_id TEXT NOT NULL REFERENCES public.organization(id) ON DELETE CASCADE,
  -- 'mid:<Message-ID without angle brackets>', or 'one:<uuid>' when the reply carries no Message-ID (never a repeat).
  dedupe_key TEXT NOT NULL,
  internet_message_id TEXT,
  email_id TEXT,
  account_id TEXT,
  thread_id TEXT,
  -- The person the reply is from: the contact id, else the lower-case sender address. One read at a time per person.
  contact_key TEXT NOT NULL,
  email_timestamp TIMESTAMPTZ,
  payload JSONB NOT NULL,
  state TEXT NOT NULL DEFAULT 'received',
  attempts INTEGER NOT NULL DEFAULT 0,
  lease_until TIMESTAMPTZ,
  worker TEXT,
  last_error TEXT,
  result JSONB,
  repeats INTEGER NOT NULL DEFAULT 0,
  received_at TIMESTAMPTZ NOT NULL DEFAULT NOW(),
  started_at TIMESTAMPTZ,
  finished_at TIMESTAMPTZ,
  updated_at TIMESTAMPTZ NOT NULL DEFAULT NOW(),
  CONSTRAINT email_reply_intake_state_check CHECK (state IN ('received', 'reading', 'done', 'failed')),
  CONSTRAINT email_reply_intake_key_check CHECK (BTRIM(dedupe_key) <> '' AND LENGTH(dedupe_key) <= 1100),
  CONSTRAINT email_reply_intake_unique_key UNIQUE (organization_id, dedupe_key)
);

CREATE INDEX IF NOT EXISTS idx_email_reply_intake_open
  ON public.email_reply_intake (email_timestamp, received_at) WHERE state IN ('received', 'reading');
CREATE INDEX IF NOT EXISTS idx_email_reply_intake_person
  ON public.email_reply_intake (organization_id, contact_key) WHERE state IN ('received', 'reading');

COMMENT ON TABLE public.email_reply_intake IS
  '563 (reply lane 5): durable intake of inbound email replies. Stored before they are read; a worker reads one row under a lease; a sweeper puts expired rows back (3 tries, then failed). Key: workspace + RFC Message-ID, so a repeat is read once.';

ALTER TABLE public.email_reply_intake ENABLE ROW LEVEL SECURITY;
REVOKE ALL ON TABLE public.email_reply_intake FROM anon, authenticated;
GRANT ALL ON TABLE public.email_reply_intake TO service_role;

-- Store one reply. Answers {id, state, stored, repeat, reopened}:
-- stored = a new row; repeat = the key was already there (nothing to read again);
-- reopened = the key was there in state failed: the row is put back to received with the new payload and read again.
CREATE OR REPLACE FUNCTION public.email_reply_intake_put(
  p_organization_id TEXT,
  p_dedupe_key TEXT,
  p_internet_message_id TEXT,
  p_email_id TEXT,
  p_account_id TEXT,
  p_thread_id TEXT,
  p_contact_key TEXT,
  p_email_timestamp TIMESTAMPTZ,
  p_payload JSONB
) RETURNS JSONB
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = public, pg_temp
AS $$
DECLARE
  v_id UUID;
  v_row public.email_reply_intake;
BEGIN
  IF p_organization_id IS NULL OR BTRIM(p_organization_id) = '' OR p_dedupe_key IS NULL OR BTRIM(p_dedupe_key) = ''
     OR p_payload IS NULL THEN
    RAISE EXCEPTION 'reply intake: workspace, key and payload are required' USING ERRCODE = '22023';
  END IF;

  INSERT INTO public.email_reply_intake (organization_id, dedupe_key, internet_message_id, email_id, account_id,
                                         thread_id, contact_key, email_timestamp, payload)
  VALUES (p_organization_id, p_dedupe_key, p_internet_message_id, p_email_id, p_account_id, p_thread_id,
          COALESCE(NULLIF(BTRIM(p_contact_key), ''), 'unknown'), p_email_timestamp, p_payload)
  ON CONFLICT (organization_id, dedupe_key) DO NOTHING
  RETURNING id INTO v_id;
  IF v_id IS NOT NULL THEN
    RETURN JSONB_BUILD_OBJECT('id', v_id, 'state', 'received', 'stored', TRUE, 'repeat', FALSE, 'reopened', FALSE);
  END IF;

  SELECT * INTO v_row FROM public.email_reply_intake r
   WHERE r.organization_id = p_organization_id AND r.dedupe_key = p_dedupe_key
   FOR UPDATE;

  IF v_row.state = 'failed' THEN
    UPDATE public.email_reply_intake r
       SET state = 'received', attempts = 0, lease_until = NULL, worker = NULL, payload = p_payload,
           email_id = COALESCE(p_email_id, r.email_id), account_id = COALESCE(p_account_id, r.account_id),
           repeats = r.repeats + 1, updated_at = NOW()
     WHERE r.id = v_row.id;
    RETURN JSONB_BUILD_OBJECT('id', v_row.id, 'state', 'received', 'stored', FALSE, 'repeat', TRUE, 'reopened', TRUE);
  END IF;

  UPDATE public.email_reply_intake r SET repeats = r.repeats + 1, updated_at = NOW() WHERE r.id = v_row.id;
  RETURN JSONB_BUILD_OBJECT('id', v_row.id, 'state', v_row.state, 'stored', FALSE, 'repeat', TRUE, 'reopened', FALSE);
END;
$$;

-- Claim the next reply to read: the oldest open row of a person with no other read going and no older open row.
-- A row in reading whose lease ran out counts as open while it has tries left. Answers the claimed row or nothing.
CREATE OR REPLACE FUNCTION public.email_reply_intake_claim(
  p_worker TEXT,
  p_lease_seconds INTEGER,
  p_max_attempts INTEGER
) RETURNS SETOF public.email_reply_intake
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = public, pg_temp
AS $$
DECLARE
  v_id UUID;
BEGIN
  SELECT r.id INTO v_id
    FROM public.email_reply_intake r
   WHERE (r.state = 'received'
          OR (r.state = 'reading' AND r.lease_until < NOW() AND r.attempts < p_max_attempts))
     AND NOT EXISTS (
       SELECT 1 FROM public.email_reply_intake o
        WHERE o.organization_id = r.organization_id AND o.contact_key = r.contact_key AND o.id <> r.id
          AND (
            (o.state = 'reading' AND o.lease_until >= NOW())
            OR ((o.state = 'received' OR (o.state = 'reading' AND o.attempts < p_max_attempts))
                AND (COALESCE(o.email_timestamp, o.received_at), o.received_at)
                    < (COALESCE(r.email_timestamp, r.received_at), r.received_at))
          )
     )
   ORDER BY COALESCE(r.email_timestamp, r.received_at), r.received_at
   LIMIT 1
   FOR UPDATE SKIP LOCKED;

  IF v_id IS NULL THEN
    RETURN;
  END IF;

  RETURN QUERY
  UPDATE public.email_reply_intake r
     SET state = 'reading', attempts = r.attempts + 1, worker = p_worker,
         lease_until = NOW() + MAKE_INTERVAL(secs => GREATEST(COALESCE(p_lease_seconds, 600), 30)),
         started_at = NOW(), updated_at = NOW()
   WHERE r.id = v_id
  RETURNING r.*;
END;
$$;

-- The sweeper: rows in reading whose lease ran out go back to received (tries left) or to failed (none left).
-- Answers {requeued, failed: [ids], waiting, older_than_hour}.
CREATE OR REPLACE FUNCTION public.email_reply_intake_sweep(p_max_attempts INTEGER)
RETURNS JSONB
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = public, pg_temp
AS $$
DECLARE
  v_requeued INTEGER;
  v_failed UUID[];
  v_waiting INTEGER;
  v_old INTEGER;
BEGIN
  WITH moved AS (
    UPDATE public.email_reply_intake r
       SET state = 'received', lease_until = NULL, worker = NULL, last_error = 'lease_expired', updated_at = NOW()
     WHERE r.state = 'reading' AND r.lease_until < NOW() AND r.attempts < p_max_attempts
    RETURNING 1
  )
  SELECT COUNT(*) INTO v_requeued FROM moved;

  WITH dead AS (
    UPDATE public.email_reply_intake r
       SET state = 'failed', lease_until = NULL, finished_at = NOW(),
           last_error = COALESCE(r.last_error, 'lease_expired') || ' | no_tries_left', updated_at = NOW()
     WHERE r.state = 'reading' AND r.lease_until < NOW() AND r.attempts >= p_max_attempts
    RETURNING r.id
  )
  SELECT COALESCE(ARRAY_AGG(id), ARRAY[]::UUID[]) INTO v_failed FROM dead;

  SELECT COUNT(*) INTO v_waiting FROM public.email_reply_intake r WHERE r.state = 'received';
  SELECT COUNT(*) INTO v_old FROM public.email_reply_intake r
   WHERE r.state IN ('received', 'reading') AND r.received_at < NOW() - INTERVAL '1 hour';

  RETURN JSONB_BUILD_OBJECT('requeued', v_requeued, 'failed', TO_JSONB(v_failed), 'waiting', v_waiting,
                            'older_than_hour', v_old);
END;
$$;

COMMENT ON FUNCTION public.email_reply_intake_put(TEXT, TEXT, TEXT, TEXT, TEXT, TEXT, TEXT, TIMESTAMPTZ, JSONB) IS
  '563 (reply lane 5): store one inbound reply; {id, state, stored, repeat, reopened}. A failed row is read again on a repeat.';
COMMENT ON FUNCTION public.email_reply_intake_claim(TEXT, INTEGER, INTEGER) IS
  '563 (reply lane 5): claim the oldest open reply of a person with no read going; sets reading, a lease and one more try.';
COMMENT ON FUNCTION public.email_reply_intake_sweep(INTEGER) IS
  '563 (reply lane 5): expired leases back to received, or failed when no tries are left; counts of waiting and old rows.';

REVOKE ALL ON FUNCTION public.email_reply_intake_put(TEXT, TEXT, TEXT, TEXT, TEXT, TEXT, TEXT, TIMESTAMPTZ, JSONB) FROM PUBLIC, anon, authenticated;
REVOKE ALL ON FUNCTION public.email_reply_intake_claim(TEXT, INTEGER, INTEGER) FROM PUBLIC, anon, authenticated;
REVOKE ALL ON FUNCTION public.email_reply_intake_sweep(INTEGER) FROM PUBLIC, anon, authenticated;

GRANT EXECUTE ON FUNCTION public.email_reply_intake_put(TEXT, TEXT, TEXT, TEXT, TEXT, TEXT, TEXT, TIMESTAMPTZ, JSONB) TO service_role;
GRANT EXECUTE ON FUNCTION public.email_reply_intake_claim(TEXT, INTEGER, INTEGER) TO service_role;
GRANT EXECUTE ON FUNCTION public.email_reply_intake_sweep(INTEGER) TO service_role;
