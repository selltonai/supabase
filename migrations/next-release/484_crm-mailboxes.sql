-- ============================================================
-- Migration: 484_crm-mailboxes
-- Date:      2026-12-02
-- Purpose:   CRM build I-10 and I-11 (A to Z plan section 5 and 10.4; C50 to C56, C75 to C81). A CRM mailbox per
--            owner, connected through Unipile (Google, Microsoft, IMAP):
--              1. crm_mailboxes: one row per Unipile mail account; at most one live mailbox (active or
--                 needs_reconnect) per user per workspace (C50). Status from the Unipile account webhook:
--                 CREDENTIALS = needs_reconnect, DELETED or STOPPED = disconnected.
--              2. crm_mailbox_messages: every email sent from or matched into a CRM mailbox (C75). No thread id
--                 column (Unipile has none): tracking_id and provider_id come from the send answer, unipile_email_id
--                 and internet_message_id from the mail_sent webhook, in_reply_to_message_id from a received email.
--                 A send is reserved here BEFORE the Unipile call (send_status 'sending'), one per task, so a retry
--                 never sends twice and the 50 a day cap (C56, C81) counts what is in flight.
--              3. crm_mailbox_outbox: an approved email outside the pipeline's sending hours, or refused with a
--                 Unipile 429, waits here for the next open hour; claimed by the app's outbox route.
--              4. crm_mailbox_events: the mail_received and mail_sent webhooks, one row per email id and event
--                 (C77); only for a known mailbox; the payload is cleared once the event is handled, and an
--                 event that matches no deal is deleted (C54: dropped unread, never stored).
--              5. crm_mailbox_owner_notices: the one bell and one email to an owner without a CRM mailbox (C53).
--              6. crm_mailbox_release: when this migration first ran; a workspace created before it keeps today's
--                 send path for 30 days for owners without a CRM mailbox (C53); crm_mailbox_grace_until.
--              7. Activity types crm_email_in, crm_email_out, owner_email (contract section 4).
-- Functions: crm_mailbox_reserve_send, crm_mailbox_record_sent, crm_mailbox_release_send, crm_mailbox_queue,
--            crm_mailbox_claim_outbox, crm_mailbox_finish_outbox, crm_mailbox_store_event, crm_mailbox_grace_until.
-- Projects:  selltonai-database/supabase (owner); selltonai (lib/crm-mailbox/, api/crm-mailbox/*,
--            api/webhooks/unipile/mail, the one branch in tasks/review-email/route.ts); selltonai-modal
--            (services/crm_mailbox/, I-11 matching).
-- Contract:  Additive: six new tables, eight new functions, three activity types. Differences from contract 7.2 are
--            named in the PR body.
-- Depends:   349 (deals, deal_activities), 473 (activity type list v9), tasks, contacts, organization, "user".
-- Rollback:  rollback/484_crm-mailboxes.rollback.sql
-- ============================================================

SET LOCAL lock_timeout = '10s';

-- 7. Activity types (478's list plus three; contract section 4): crm_email_out (sent from a CRM mailbox),
--    crm_email_in (a matched reply), owner_email (the owner's own email to a deal person, C55). 467 and 470 read them.
ALTER TABLE public.deal_activities
  DROP CONSTRAINT IF EXISTS deal_activities_type_check_v10_next;

ALTER TABLE public.deal_activities
  ADD CONSTRAINT deal_activities_type_check_v10_next CHECK (
    activity_type IN (
      'deal_created', 'stage_change', 'amount_change', 'owner_change',
      'nurture_change', 'snooze_change', 'note', 'email_in', 'email_out',
      'linkedin_in', 'linkedin_out', 'task_created', 'task_completed',
      'sequence_stopped', 'linkedin_connected', 'decision', 'signal',
      'aged_close', 'call_connected', 'reply_no', 'pipeline_move', 'file_added',
      'lines_change', 'people_change', 'labels_change', 'expected_close_change',
      'crm_email_in', 'crm_email_out', 'owner_email'
    )
  ) NOT VALID;

ALTER TABLE public.deal_activities
  VALIDATE CONSTRAINT deal_activities_type_check_v10_next;

ALTER TABLE public.deal_activities
  DROP CONSTRAINT IF EXISTS deal_activities_type_check;

ALTER TABLE public.deal_activities
  RENAME CONSTRAINT deal_activities_type_check_v10_next TO deal_activities_type_check;

-- 1. crm_mailboxes ------------------------------------------------------------------------------------------------
CREATE TABLE IF NOT EXISTS public.crm_mailboxes (
  id UUID PRIMARY KEY DEFAULT gen_random_uuid(),
  organization_id TEXT NOT NULL REFERENCES public.organization(id) ON DELETE CASCADE,
  user_id TEXT NOT NULL REFERENCES public."user"(id) ON DELETE CASCADE,
  provider TEXT NOT NULL,
  unipile_account_id TEXT NOT NULL,
  address TEXT,
  status TEXT NOT NULL DEFAULT 'active',
  connected_at TIMESTAMPTZ NOT NULL DEFAULT NOW(),
  disconnected_at TIMESTAMPTZ,
  status_reason TEXT,
  last_error TEXT,
  created_at TIMESTAMPTZ NOT NULL DEFAULT NOW(),
  updated_at TIMESTAMPTZ NOT NULL DEFAULT NOW(),
  CONSTRAINT crm_mailboxes_provider_check CHECK (provider IN ('GOOGLE', 'OUTLOOK', 'MAIL')),
  CONSTRAINT crm_mailboxes_status_check CHECK (status IN ('active', 'needs_reconnect', 'disconnected')),
  CONSTRAINT crm_mailboxes_account_check CHECK (BTRIM(unipile_account_id) <> '' AND LENGTH(unipile_account_id) <= 200),
  CONSTRAINT crm_mailboxes_address_check CHECK (address IS NULL OR LENGTH(address) <= 320),
  CONSTRAINT crm_mailboxes_reason_check CHECK (status_reason IS NULL OR LENGTH(status_reason) <= 100),
  CONSTRAINT crm_mailboxes_error_check CHECK (last_error IS NULL OR LENGTH(last_error) <= 500),
  CONSTRAINT crm_mailboxes_disconnected_check CHECK ((status = 'disconnected') = (disconnected_at IS NOT NULL))
);
CREATE UNIQUE INDEX IF NOT EXISTS idx_crm_mailboxes_account ON public.crm_mailboxes (unipile_account_id);
CREATE UNIQUE INDEX IF NOT EXISTS idx_crm_mailboxes_one_live_per_user
  ON public.crm_mailboxes (organization_id, user_id) WHERE status <> 'disconnected';
CREATE INDEX IF NOT EXISTS idx_crm_mailboxes_org ON public.crm_mailboxes (organization_id, status);

COMMENT ON TABLE public.crm_mailboxes IS
  '484 (CRM I-10, C50): a CRM mailbox per owner through Unipile hosted auth (GOOGLE, OUTLOOK, MAIL). One live row (active or needs_reconnect) per user per workspace.';

-- 2. crm_mailbox_messages -----------------------------------------------------------------------------------------
CREATE TABLE IF NOT EXISTS public.crm_mailbox_messages (
  id UUID PRIMARY KEY DEFAULT gen_random_uuid(),
  organization_id TEXT NOT NULL REFERENCES public.organization(id) ON DELETE CASCADE,
  mailbox_id UUID NOT NULL REFERENCES public.crm_mailboxes(id) ON DELETE CASCADE,
  deal_id UUID REFERENCES public.deals(id) ON DELETE SET NULL,
  contact_id UUID REFERENCES public.contacts(id) ON DELETE SET NULL,
  task_id UUID REFERENCES public.tasks(id) ON DELETE SET NULL,
  direction TEXT NOT NULL,
  kind TEXT NOT NULL,
  send_status TEXT,
  unipile_email_id TEXT,
  provider_id TEXT,
  tracking_id TEXT,
  internet_message_id TEXT,
  in_reply_to_message_id TEXT,
  reply_to_unipile_email_id TEXT,
  to_address TEXT,
  from_address TEXT,
  subject TEXT,
  occurred_at TIMESTAMPTZ,
  last_error TEXT,
  created_at TIMESTAMPTZ NOT NULL DEFAULT NOW(),
  updated_at TIMESTAMPTZ NOT NULL DEFAULT NOW(),
  CONSTRAINT crm_mailbox_messages_direction_check CHECK (direction IN ('out', 'in')),
  -- deal_email: sent by Sellton from a task; own_email: the owner wrote it in Gmail or Outlook (C55);
  -- reply: a matched email from a deal person (C54).
  CONSTRAINT crm_mailbox_messages_kind_check CHECK (
    (direction = 'out' AND kind IN ('deal_email', 'own_email')) OR (direction = 'in' AND kind = 'reply')
  ),
  CONSTRAINT crm_mailbox_messages_send_status_check CHECK (
    (kind = 'deal_email' AND send_status IN ('sending', 'sent', 'failed'))
    OR (kind <> 'deal_email' AND send_status IS NULL)
  ),
  CONSTRAINT crm_mailbox_messages_subject_check CHECK (subject IS NULL OR LENGTH(subject) <= 1000),
  CONSTRAINT crm_mailbox_messages_error_check CHECK (last_error IS NULL OR LENGTH(last_error) <= 500)
);
CREATE UNIQUE INDEX IF NOT EXISTS idx_crm_mailbox_messages_task
  ON public.crm_mailbox_messages (task_id) WHERE kind = 'deal_email' AND task_id IS NOT NULL;
CREATE UNIQUE INDEX IF NOT EXISTS idx_crm_mailbox_messages_tracking
  ON public.crm_mailbox_messages (mailbox_id, tracking_id) WHERE tracking_id IS NOT NULL;
CREATE UNIQUE INDEX IF NOT EXISTS idx_crm_mailbox_messages_email
  ON public.crm_mailbox_messages (mailbox_id, unipile_email_id) WHERE unipile_email_id IS NOT NULL;
CREATE INDEX IF NOT EXISTS idx_crm_mailbox_messages_message_id
  ON public.crm_mailbox_messages (organization_id, internet_message_id) WHERE internet_message_id IS NOT NULL;
CREATE INDEX IF NOT EXISTS idx_crm_mailbox_messages_provider
  ON public.crm_mailbox_messages (mailbox_id, provider_id) WHERE provider_id IS NOT NULL;
CREATE INDEX IF NOT EXISTS idx_crm_mailbox_messages_day
  ON public.crm_mailbox_messages (mailbox_id, created_at) WHERE kind = 'deal_email';
CREATE INDEX IF NOT EXISTS idx_crm_mailbox_messages_deal ON public.crm_mailbox_messages (deal_id, created_at DESC);

COMMENT ON TABLE public.crm_mailbox_messages IS
  '484 (CRM I-10, C75): emails sent from or matched into a CRM mailbox. No thread id (Unipile has none); a deal_email is reserved (sending) before the Unipile call, one per task.';

-- 3. crm_mailbox_outbox -------------------------------------------------------------------------------------------
CREATE TABLE IF NOT EXISTS public.crm_mailbox_outbox (
  id UUID PRIMARY KEY DEFAULT gen_random_uuid(),
  organization_id TEXT NOT NULL REFERENCES public.organization(id) ON DELETE CASCADE,
  mailbox_id UUID NOT NULL REFERENCES public.crm_mailboxes(id) ON DELETE CASCADE,
  task_id UUID NOT NULL REFERENCES public.tasks(id) ON DELETE CASCADE,
  deal_id UUID REFERENCES public.deals(id) ON DELETE SET NULL,
  status TEXT NOT NULL DEFAULT 'waiting',
  wait_reason TEXT NOT NULL,
  send_after TIMESTAMPTZ NOT NULL,
  attempts INTEGER NOT NULL DEFAULT 0,
  locked_until TIMESTAMPTZ,
  last_error TEXT,
  queued_by_user_id TEXT REFERENCES public."user"(id) ON DELETE SET NULL,
  sent_at TIMESTAMPTZ,
  created_at TIMESTAMPTZ NOT NULL DEFAULT NOW(),
  updated_at TIMESTAMPTZ NOT NULL DEFAULT NOW(),
  CONSTRAINT crm_mailbox_outbox_status_check CHECK (status IN ('waiting', 'sending', 'sent', 'cancelled', 'failed')),
  CONSTRAINT crm_mailbox_outbox_reason_check CHECK (wait_reason IN ('outside_hours', 'daily_cap', 'rate_limited')),
  CONSTRAINT crm_mailbox_outbox_attempts_check CHECK (attempts BETWEEN 0 AND 100),
  CONSTRAINT crm_mailbox_outbox_error_check CHECK (last_error IS NULL OR LENGTH(last_error) <= 500)
);
CREATE UNIQUE INDEX IF NOT EXISTS idx_crm_mailbox_outbox_one_open_per_task
  ON public.crm_mailbox_outbox (task_id) WHERE status IN ('waiting', 'sending');
CREATE INDEX IF NOT EXISTS idx_crm_mailbox_outbox_due
  ON public.crm_mailbox_outbox (send_after) WHERE status IN ('waiting', 'sending');
CREATE INDEX IF NOT EXISTS idx_crm_mailbox_outbox_org ON public.crm_mailbox_outbox (organization_id, status);

COMMENT ON TABLE public.crm_mailbox_outbox IS
  '484 (CRM I-11, C81): approved CRM mailbox emails waiting for the next open hour (outside hours, the 50 a day cap, a Unipile 429). The email text stays on its task.';

-- 4. crm_mailbox_events -------------------------------------------------------------------------------------------
CREATE TABLE IF NOT EXISTS public.crm_mailbox_events (
  id BIGINT GENERATED ALWAYS AS IDENTITY PRIMARY KEY,
  organization_id TEXT NOT NULL REFERENCES public.organization(id) ON DELETE CASCADE,
  mailbox_id UUID NOT NULL REFERENCES public.crm_mailboxes(id) ON DELETE CASCADE,
  email_id TEXT NOT NULL,
  event TEXT NOT NULL,
  payload JSONB,
  status TEXT NOT NULL DEFAULT 'waiting',
  result TEXT,
  attempts INTEGER NOT NULL DEFAULT 0,
  locked_until TIMESTAMPTZ,
  received_at TIMESTAMPTZ NOT NULL DEFAULT NOW(),
  processed_at TIMESTAMPTZ,
  CONSTRAINT crm_mailbox_events_event_check CHECK (event IN ('mail_received', 'mail_sent')),
  CONSTRAINT crm_mailbox_events_status_check CHECK (status IN ('waiting', 'running', 'done', 'failed')),
  CONSTRAINT crm_mailbox_events_email_check CHECK (BTRIM(email_id) <> '' AND LENGTH(email_id) <= 300),
  CONSTRAINT crm_mailbox_events_result_check CHECK (result IS NULL OR LENGTH(result) <= 100),
  CONSTRAINT crm_mailbox_events_payload_check CHECK (status IN ('done', 'failed') OR payload IS NOT NULL)
);
CREATE UNIQUE INDEX IF NOT EXISTS idx_crm_mailbox_events_dedupe ON public.crm_mailbox_events (email_id, event);
CREATE INDEX IF NOT EXISTS idx_crm_mailbox_events_waiting
  ON public.crm_mailbox_events (received_at) WHERE status IN ('waiting', 'running');

COMMENT ON TABLE public.crm_mailbox_events IS
  '484 (CRM I-11, C77): Unipile mail_received and mail_sent events of a known CRM mailbox, one per email id and event. The payload is cleared once handled; an unmatched email is deleted (C54).';

-- 5. crm_mailbox_owner_notices ------------------------------------------------------------------------------------
CREATE TABLE IF NOT EXISTS public.crm_mailbox_owner_notices (
  organization_id TEXT NOT NULL REFERENCES public.organization(id) ON DELETE CASCADE,
  user_id TEXT NOT NULL REFERENCES public."user"(id) ON DELETE CASCADE,
  notified_at TIMESTAMPTZ NOT NULL DEFAULT NOW(),
  PRIMARY KEY (organization_id, user_id)
);

COMMENT ON TABLE public.crm_mailbox_owner_notices IS
  '484 (CRM I-10, C53): the one bell and one email to an owner whose deal draft waits for a CRM mailbox. Sent once.';

-- 6. crm_mailbox_release ------------------------------------------------------------------------------------------
CREATE TABLE IF NOT EXISTS public.crm_mailbox_release (
  id BOOLEAN PRIMARY KEY DEFAULT TRUE,
  released_at TIMESTAMPTZ NOT NULL DEFAULT NOW(),
  CONSTRAINT crm_mailbox_release_one_row CHECK (id)
);
INSERT INTO public.crm_mailbox_release (id) VALUES (TRUE) ON CONFLICT (id) DO NOTHING;

COMMENT ON TABLE public.crm_mailbox_release IS
  '484 (CRM I-10, C53): when the CRM mailbox first reached this database (the first run of 484). Workspaces created before it get 30 days of grace.';

-- Security pattern (contract 1.4) on every new table
DO $$
DECLARE
  v_table TEXT;
BEGIN
  FOREACH v_table IN ARRAY ARRAY[
    'crm_mailboxes', 'crm_mailbox_messages', 'crm_mailbox_outbox', 'crm_mailbox_events',
    'crm_mailbox_owner_notices', 'crm_mailbox_release'
  ]
  LOOP
    EXECUTE FORMAT('ALTER TABLE public.%I ENABLE ROW LEVEL SECURITY', v_table);
    EXECUTE FORMAT('REVOKE ALL ON TABLE public.%I FROM anon, authenticated', v_table);
    EXECUTE FORMAT('GRANT ALL ON TABLE public.%I TO service_role', v_table);
  END LOOP;
END $$;

-- Grace (C53) -----------------------------------------------------------------------------------------------------
-- The end of the 30 days on today's send path, or NULL when the workspace has none (created on or after the release).
CREATE OR REPLACE FUNCTION public.crm_mailbox_grace_until(p_organization_id TEXT)
RETURNS TIMESTAMPTZ
LANGUAGE plpgsql
STABLE
SET search_path = public
AS $$
BEGIN
  RETURN (
    SELECT r.released_at + INTERVAL '30 days'
    FROM public.crm_mailbox_release r
    JOIN public.organization o ON o.id = p_organization_id
    WHERE o.created_at IS NOT NULL AND o.created_at < r.released_at
  );
END;
$$;

-- Send reservation (C56, C75, C81) --------------------------------------------------------------------------------
-- Reserves the send of one task's email from one mailbox. Answers one of:
--   reserved      a new or retried reservation (send_status 'sending'); the app sends with Idempotency-Key = task id
--   already_sent  this task's email has left (nothing to do)
--   cap_reached   the mailbox has p_cap emails sent or in flight since p_since (the start of its day)
--   mailbox_not_active  the mailbox is not active
CREATE OR REPLACE FUNCTION public.crm_mailbox_reserve_send(
  p_organization_id TEXT,
  p_mailbox_id UUID,
  p_task_id UUID,
  p_deal_id UUID,
  p_contact_id UUID,
  p_to_address TEXT,
  p_subject TEXT,
  p_since TIMESTAMPTZ,
  p_cap INTEGER DEFAULT 50
)
RETURNS TABLE (outcome TEXT, message_id UUID, sent_today INTEGER)
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = public
AS $$
DECLARE
  v_status TEXT;
  v_row public.crm_mailbox_messages%ROWTYPE;
  v_new_id UUID;
  v_count INTEGER;
BEGIN
  SELECT m.status INTO v_status
  FROM public.crm_mailboxes m
  WHERE m.id = p_mailbox_id AND m.organization_id = p_organization_id
  FOR UPDATE;
  IF v_status IS NULL OR v_status <> 'active' THEN
    RETURN QUERY SELECT 'mailbox_not_active'::TEXT, NULL::UUID, 0;
    RETURN;
  END IF;

  SELECT * INTO v_row FROM public.crm_mailbox_messages x
  WHERE x.task_id = p_task_id AND x.kind = 'deal_email';
  IF FOUND AND v_row.send_status = 'sent' THEN
    RETURN QUERY SELECT 'already_sent'::TEXT, v_row.id, 0;
    RETURN;
  END IF;

  SELECT COUNT(*)::INTEGER INTO v_count
  FROM public.crm_mailbox_messages x
  WHERE x.mailbox_id = p_mailbox_id
    AND x.kind = 'deal_email'
    AND x.send_status IN ('sending', 'sent')
    AND x.created_at >= p_since
    AND x.task_id IS DISTINCT FROM p_task_id;
  IF v_count >= p_cap THEN
    RETURN QUERY SELECT 'cap_reached'::TEXT, NULL::UUID, v_count;
    RETURN;
  END IF;

  IF v_row.id IS NOT NULL THEN
    -- A retry (failed, or a sending row left by a call that died): same row, same Idempotency-Key. It counts in
    -- today's cap from now on.
    UPDATE public.crm_mailbox_messages x
    SET send_status = 'sending', mailbox_id = p_mailbox_id, to_address = p_to_address, subject = LEFT(p_subject, 1000),
        last_error = NULL, created_at = CASE WHEN x.created_at < p_since THEN NOW() ELSE x.created_at END,
        updated_at = NOW()
    WHERE x.id = v_row.id;
    RETURN QUERY SELECT 'reserved'::TEXT, v_row.id, v_count;
    RETURN;
  END IF;

  INSERT INTO public.crm_mailbox_messages (
    organization_id, mailbox_id, deal_id, contact_id, task_id, direction, kind, send_status, to_address, subject
  ) VALUES (
    p_organization_id, p_mailbox_id, p_deal_id, p_contact_id, p_task_id, 'out', 'deal_email', 'sending',
    p_to_address, LEFT(p_subject, 1000)
  )
  RETURNING id INTO v_new_id;
  RETURN QUERY SELECT 'reserved'::TEXT, v_new_id, v_count;
END;
$$;

-- The Unipile send answered 201: keep its tracking_id and provider_id (C75). Returns FALSE when the row is not a
-- deal email of this workspace.
CREATE OR REPLACE FUNCTION public.crm_mailbox_record_sent(
  p_organization_id TEXT,
  p_message_id UUID,
  p_tracking_id TEXT,
  p_provider_id TEXT,
  p_reply_to_unipile_email_id TEXT DEFAULT NULL,
  p_sent_at TIMESTAMPTZ DEFAULT NOW()
)
RETURNS BOOLEAN
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = public
AS $$
BEGIN
  UPDATE public.crm_mailbox_messages x
  SET send_status = 'sent',
      tracking_id = COALESCE(NULLIF(BTRIM(p_tracking_id), ''), x.tracking_id),
      provider_id = COALESCE(NULLIF(BTRIM(p_provider_id), ''), x.provider_id),
      reply_to_unipile_email_id = COALESCE(p_reply_to_unipile_email_id, x.reply_to_unipile_email_id),
      occurred_at = COALESCE(p_sent_at, NOW()),
      last_error = NULL,
      updated_at = NOW()
  WHERE x.id = p_message_id AND x.organization_id = p_organization_id AND x.kind = 'deal_email';
  RETURN FOUND;
END;
$$;

-- The send failed or was refused: the reservation stops counting in the cap. A later retry reserves the same row.
CREATE OR REPLACE FUNCTION public.crm_mailbox_release_send(
  p_organization_id TEXT,
  p_message_id UUID,
  p_error TEXT
)
RETURNS BOOLEAN
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = public
AS $$
BEGIN
  UPDATE public.crm_mailbox_messages x
  SET send_status = 'failed', last_error = LEFT(COALESCE(p_error, 'failed'), 500), updated_at = NOW()
  WHERE x.id = p_message_id AND x.organization_id = p_organization_id
    AND x.kind = 'deal_email' AND x.send_status = 'sending';
  RETURN FOUND;
END;
$$;

-- Outbox (C81) ----------------------------------------------------------------------------------------------------
-- Puts an approved email in the outbox, or moves its open row to a new time. One open row per task.
CREATE OR REPLACE FUNCTION public.crm_mailbox_queue(
  p_organization_id TEXT,
  p_mailbox_id UUID,
  p_task_id UUID,
  p_deal_id UUID,
  p_wait_reason TEXT,
  p_send_after TIMESTAMPTZ,
  p_user_id TEXT DEFAULT NULL
)
RETURNS UUID
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = public
AS $$
DECLARE
  v_id UUID;
BEGIN
  UPDATE public.crm_mailbox_outbox o
  SET mailbox_id = p_mailbox_id, wait_reason = p_wait_reason, send_after = p_send_after, status = 'waiting',
      locked_until = NULL, updated_at = NOW()
  WHERE o.task_id = p_task_id AND o.organization_id = p_organization_id AND o.status IN ('waiting', 'sending')
  RETURNING o.id INTO v_id;
  IF v_id IS NOT NULL THEN
    RETURN v_id;
  END IF;
  INSERT INTO public.crm_mailbox_outbox (
    organization_id, mailbox_id, task_id, deal_id, wait_reason, send_after, queued_by_user_id
  ) VALUES (
    p_organization_id, p_mailbox_id, p_task_id, p_deal_id, p_wait_reason, p_send_after, p_user_id
  )
  RETURNING id INTO v_id;
  RETURN v_id;
END;
$$;

-- Due outbox rows, oldest first; a row left 'sending' past its lock is taken back. Each claim counts an attempt.
CREATE OR REPLACE FUNCTION public.crm_mailbox_claim_outbox(
  p_limit INTEGER DEFAULT 20,
  p_lock_seconds INTEGER DEFAULT 300
)
RETURNS SETOF public.crm_mailbox_outbox
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = public
AS $$
BEGIN
  RETURN QUERY
  WITH due AS (
    SELECT o.id
    FROM public.crm_mailbox_outbox o
    WHERE (o.status = 'waiting' AND o.send_after <= NOW())
       OR (o.status = 'sending' AND o.locked_until < NOW())
    ORDER BY o.send_after, o.created_at
    LIMIT GREATEST(1, LEAST(COALESCE(p_limit, 20), 200))
    FOR UPDATE SKIP LOCKED
  )
  UPDATE public.crm_mailbox_outbox o
  SET status = 'sending',
      attempts = o.attempts + 1,
      locked_until = DATE_TRUNC('milliseconds', NOW())
        + MAKE_INTERVAL(secs => GREATEST(30, LEAST(COALESCE(p_lock_seconds, 300), 3600))),
      updated_at = NOW()
  FROM due
  WHERE o.id = due.id
  RETURNING o.*;
END;
$$;

-- Ends a claimed row: sent, wait (back to waiting at p_send_after, with its reason), cancelled or failed. Only the
-- holder of the claim (p_locked_until) can end it; else FALSE.
CREATE OR REPLACE FUNCTION public.crm_mailbox_finish_outbox(
  p_id UUID,
  p_locked_until TIMESTAMPTZ,
  p_outcome TEXT,
  p_send_after TIMESTAMPTZ DEFAULT NULL,
  p_wait_reason TEXT DEFAULT NULL,
  p_error TEXT DEFAULT NULL
)
RETURNS BOOLEAN
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = public
AS $$
BEGIN
  IF p_outcome NOT IN ('sent', 'wait', 'cancelled', 'failed') THEN
    RAISE EXCEPTION 'crm_mailbox_finish_outbox: outcome must be sent, wait, cancelled or failed' USING ERRCODE = '22023';
  END IF;
  IF p_outcome = 'wait' AND p_send_after IS NULL THEN
    RAISE EXCEPTION 'crm_mailbox_finish_outbox: wait needs p_send_after' USING ERRCODE = '22023';
  END IF;
  UPDATE public.crm_mailbox_outbox o
  SET status = CASE p_outcome WHEN 'wait' THEN 'waiting' ELSE p_outcome END,
      send_after = COALESCE(p_send_after, o.send_after),
      wait_reason = COALESCE(p_wait_reason, o.wait_reason),
      last_error = CASE WHEN p_error IS NULL THEN o.last_error ELSE LEFT(p_error, 500) END,
      sent_at = CASE WHEN p_outcome = 'sent' THEN NOW() ELSE o.sent_at END,
      locked_until = NULL,
      updated_at = NOW()
  WHERE o.id = p_id AND o.status = 'sending' AND o.locked_until = p_locked_until;
  RETURN FOUND;
END;
$$;

-- Events (C77) ----------------------------------------------------------------------------------------------------
-- Stores one webhook event of a known CRM mailbox (active or needs_reconnect). Answers stored, duplicate,
-- unknown_mailbox (nothing stored: not a CRM mailbox) or ignored_event (not mail_received or mail_sent).
CREATE OR REPLACE FUNCTION public.crm_mailbox_store_event(
  p_unipile_account_id TEXT,
  p_email_id TEXT,
  p_event TEXT,
  p_payload JSONB
)
RETURNS TEXT
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = public
AS $$
DECLARE
  v_mailbox public.crm_mailboxes%ROWTYPE;
  v_id BIGINT;
BEGIN
  IF p_event NOT IN ('mail_received', 'mail_sent') THEN
    RETURN 'ignored_event';
  END IF;
  IF NULLIF(BTRIM(p_email_id), '') IS NULL OR p_payload IS NULL THEN
    RAISE EXCEPTION 'crm_mailbox_store_event: email id and payload are required' USING ERRCODE = '22023';
  END IF;
  SELECT * INTO v_mailbox FROM public.crm_mailboxes m
  WHERE m.unipile_account_id = p_unipile_account_id AND m.status <> 'disconnected';
  IF NOT FOUND THEN
    RETURN 'unknown_mailbox';
  END IF;
  INSERT INTO public.crm_mailbox_events (organization_id, mailbox_id, email_id, event, payload)
  VALUES (v_mailbox.organization_id, v_mailbox.id, p_email_id, p_event, p_payload)
  ON CONFLICT (email_id, event) DO NOTHING
  RETURNING id INTO v_id;
  RETURN CASE WHEN v_id IS NULL THEN 'duplicate' ELSE 'stored' END;
END;
$$;

DO $$
DECLARE
  v_fn TEXT;
BEGIN
  FOREACH v_fn IN ARRAY ARRAY[
    'public.crm_mailbox_grace_until(TEXT)',
    'public.crm_mailbox_reserve_send(TEXT, UUID, UUID, UUID, UUID, TEXT, TEXT, TIMESTAMPTZ, INTEGER)',
    'public.crm_mailbox_record_sent(TEXT, UUID, TEXT, TEXT, TEXT, TIMESTAMPTZ)',
    'public.crm_mailbox_release_send(TEXT, UUID, TEXT)',
    'public.crm_mailbox_queue(TEXT, UUID, UUID, UUID, TEXT, TIMESTAMPTZ, TEXT)',
    'public.crm_mailbox_claim_outbox(INTEGER, INTEGER)',
    'public.crm_mailbox_finish_outbox(UUID, TIMESTAMPTZ, TEXT, TIMESTAMPTZ, TEXT, TEXT)',
    'public.crm_mailbox_store_event(TEXT, TEXT, TEXT, JSONB)'
  ]
  LOOP
    EXECUTE FORMAT('REVOKE ALL ON FUNCTION %s FROM PUBLIC, anon, authenticated', v_fn);
    EXECUTE FORMAT('GRANT EXECUTE ON FUNCTION %s TO service_role', v_fn);
  END LOOP;
END $$;
