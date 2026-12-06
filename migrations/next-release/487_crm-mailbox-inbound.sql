-- ============================================================
-- Migration: 487_crm-mailbox-inbound
-- Date:      2026-12-02
-- Purpose:   CRM build I-11 (A to Z plan 5.2 outbox, 5.4; C54, C55, C76, C77). The inbound side of the CRM mailbox
--            of 484. The app's mail webhook route stores each mail_received and mail_sent event with
--            crm_mailbox_store_event (484); a Modal job of kind webhook_process (payload source crm_mailbox) matches
--            them with the functions below:
--              1. crm_mailbox_events.not_before: an event put back for a short wait (a mail_sent that arrives before
--                 the send that made it has stored its tracking id).
--              2. crm_mailbox_claim_events / crm_mailbox_finish_event: claim one mailbox's due events with SKIP LOCKED;
--                 end a claimed event done, dropped (deleted: C54, dropped unread and never stored), retry or failed.
--                 Only the holder of the claim (p_locked_until) can end it. The payload is cleared on done and
--                 failed; at 5 attempts a retry becomes failed.
--              3. crm_mailbox_fill_sent: the mail_sent of a Sellton send fills unipile_email_id and
--                 internet_message_id of its deal_email row, found by tracking id, else provider id (C75).
--              4. crm_mailbox_find_deal_person: the open deal of the mailbox's user that a sender or recipient
--                 address belongs to (plan 4.3 routing order of 462, only deals the mailbox's user owns; C76 rule 2).
--              5. crm_mailbox_log_own_email: the owner's own email to a deal person (C55): one own_email row and one
--                 owner_email deal activity (subject and the first 500 characters). The activity bumps
--                 last_activity_at (476's trigger), which is the follow-up clock: the next follow-up pass of M-7 finds
--                 the deal not due and sets next_nurture_at from the new last activity.
--              6. crm_mailbox_record_reply: one reply row for a matched email (C76 rules 1 and 2); the deal touch is
--                 written by today's reply path, as for a play reply.
--              7. crm_mailbox_queue_event_jobs: one webhook_process job per mailbox with due events (dedupe
--                 webhook_process:mailbox:<id>); pg_cron runs it every minute.
--              8. pg_cron: sellton-crm-mailbox-events (every minute, the function above) and sellton-crm-mailbox-outbox
--                 (every 5 minutes, POST <public_app_url>/api/crm-mailbox/outbox/run with X-Internal-API-Key from
--                 sellton_internal.cron_config, read at firing time as 270 and 336). Skipped with a NOTICE where
--                 pg_cron is not installed (the disposable test database).
-- Projects:  selltonai-database/supabase (owner); selltonai-modal (services/crm_mailbox/, the matching job);
--            selltonai (api/webhooks/unipile/mail stores the events; api/crm-mailbox/outbox/run of #1060).
-- Contract:  Additive: one column, seven functions, two cron jobs. No change to 484's functions.
-- Depends:   484 (the mailbox tables), 480 (crm_enqueue_job), 462 (crm_open_deals_for_contact), 476 (the trigger),
--            270/336 (pg_cron, pg_net, cron_config keys public_app_url and internal_cron_api_key).
-- Rollback:  rollback/487_crm-mailbox-inbound.rollback.sql
-- ============================================================

SET LOCAL lock_timeout = '10s';

-- 1. A short wait for an event --------------------------------------------------------------------------------------
ALTER TABLE public.crm_mailbox_events ADD COLUMN IF NOT EXISTS not_before TIMESTAMPTZ;

COMMENT ON COLUMN public.crm_mailbox_events.not_before IS
  '487 (I-11): a waiting event is not claimed before this time (a retry with a wait). NULL = due now.';

-- 2. Claim and finish -----------------------------------------------------------------------------------------------
-- Claims up to p_limit due events of one mailbox: waiting (and past not_before) or running with an expired lock.
-- A taken-back event that already had 5 attempts is ended failed (payload cleared) instead.
CREATE OR REPLACE FUNCTION public.crm_mailbox_claim_events(
  p_mailbox_id UUID,
  p_limit INTEGER DEFAULT 20,
  p_lock_seconds INTEGER DEFAULT 300
)
RETURNS SETOF public.crm_mailbox_events
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = public, pg_temp
AS $$
BEGIN
  IF p_mailbox_id IS NULL THEN
    RAISE EXCEPTION 'crm_mailbox_claim_events: mailbox is required' USING ERRCODE = '22023';
  END IF;

  UPDATE public.crm_mailbox_events e
  SET status = 'failed', result = 'lock_expired_too_often', payload = NULL, locked_until = NULL, processed_at = NOW()
  WHERE e.mailbox_id = p_mailbox_id AND e.status = 'running' AND e.locked_until < NOW() AND e.attempts >= 5;

  RETURN QUERY
  WITH due AS (
    SELECT e.id
    FROM public.crm_mailbox_events e
    WHERE e.mailbox_id = p_mailbox_id
      AND ((e.status = 'waiting' AND (e.not_before IS NULL OR e.not_before <= NOW()))
           OR (e.status = 'running' AND e.locked_until < NOW()))
    ORDER BY e.received_at, e.id
    LIMIT GREATEST(1, LEAST(COALESCE(p_limit, 20), 200))
    FOR UPDATE SKIP LOCKED
  )
  UPDATE public.crm_mailbox_events e
  SET status = 'running',
      attempts = e.attempts + 1,
      not_before = NULL,
      locked_until = DATE_TRUNC('milliseconds', NOW())
        + MAKE_INTERVAL(secs => GREATEST(30, LEAST(COALESCE(p_lock_seconds, 300), 3600)))
  FROM due
  WHERE e.id = due.id
  RETURNING e.*;
END;
$$;

-- Ends a claimed event. done: handled (payload cleared, result kept); dropped: deleted (C54); retry: waiting again,
-- not before p_retry_after (now when NULL), failed at 5 attempts; failed: given up (payload cleared).
-- Only the holder of the claim (p_locked_until) can end it; else FALSE.
CREATE OR REPLACE FUNCTION public.crm_mailbox_finish_event(
  p_id BIGINT,
  p_locked_until TIMESTAMPTZ,
  p_outcome TEXT,
  p_result TEXT DEFAULT NULL,
  p_retry_after TIMESTAMPTZ DEFAULT NULL
)
RETURNS BOOLEAN
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = public, pg_temp
AS $$
DECLARE
  v_event public.crm_mailbox_events%ROWTYPE;
BEGIN
  IF p_outcome IS NULL OR p_outcome NOT IN ('done', 'dropped', 'retry', 'failed') THEN
    RAISE EXCEPTION 'crm_mailbox_finish_event: outcome must be done, dropped, retry or failed' USING ERRCODE = '22023';
  END IF;
  SELECT * INTO v_event FROM public.crm_mailbox_events e
  WHERE e.id = p_id AND e.status = 'running' AND e.locked_until = p_locked_until
  FOR UPDATE;
  IF NOT FOUND THEN
    RETURN FALSE;
  END IF;

  IF p_outcome = 'dropped' THEN
    DELETE FROM public.crm_mailbox_events WHERE id = p_id;
  ELSIF p_outcome = 'retry' AND v_event.attempts < 5 THEN
    UPDATE public.crm_mailbox_events
    SET status = 'waiting', locked_until = NULL, not_before = p_retry_after, result = LEFT(p_result, 100)
    WHERE id = p_id;
  ELSE
    UPDATE public.crm_mailbox_events
    SET status = CASE WHEN p_outcome = 'done' THEN 'done' ELSE 'failed' END,
        result = LEFT(COALESCE(p_result, CASE WHEN p_outcome = 'retry' THEN 'retries_exhausted' END), 100),
        payload = NULL,
        locked_until = NULL,
        not_before = NULL,
        processed_at = NOW()
    WHERE id = p_id;
  END IF;
  RETURN TRUE;
END;
$$;

-- 3. The mail_sent of a Sellton send (C75) ---------------------------------------------------------------------------
-- Fills the Unipile email id and the internet message id of the mailbox's deal_email row with this tracking id, else
-- this provider id. Returns the row id, or NULL when no row matches (the caller then checks for an own email). A value
-- already set is kept.
CREATE OR REPLACE FUNCTION public.crm_mailbox_fill_sent(
  p_mailbox_id UUID,
  p_tracking_id TEXT,
  p_provider_id TEXT,
  p_unipile_email_id TEXT,
  p_internet_message_id TEXT
)
RETURNS UUID
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = public, pg_temp
AS $$
DECLARE
  v_id UUID;
BEGIN
  IF NULLIF(BTRIM(p_tracking_id), '') IS NOT NULL THEN
    SELECT m.id INTO v_id FROM public.crm_mailbox_messages m
    WHERE m.mailbox_id = p_mailbox_id AND m.tracking_id = BTRIM(p_tracking_id) AND m.kind = 'deal_email'
    FOR UPDATE;
  END IF;
  IF v_id IS NULL AND NULLIF(BTRIM(p_provider_id), '') IS NOT NULL THEN
    SELECT m.id INTO v_id FROM public.crm_mailbox_messages m
    WHERE m.mailbox_id = p_mailbox_id AND m.provider_id = BTRIM(p_provider_id) AND m.kind = 'deal_email'
    ORDER BY m.created_at DESC
    LIMIT 1
    FOR UPDATE;
  END IF;
  IF v_id IS NULL THEN
    RETURN NULL;
  END IF;
  UPDATE public.crm_mailbox_messages m
  SET unipile_email_id = COALESCE(m.unipile_email_id, NULLIF(BTRIM(p_unipile_email_id), '')),
      internet_message_id = COALESCE(m.internet_message_id, NULLIF(BTRIM(p_internet_message_id), '')),
      updated_at = NOW()
  WHERE m.id = v_id;
  RETURN v_id;
END;
$$;

-- 4. Which open deal of the mailbox's user an address belongs to (C76 rule 2, C55) -----------------------------------
-- The workspace's people with this address (as given or in lower case), each routed as 462 routes a person (a deal
-- that names the person first, then a deal of the person's company), keeping only open deals the mailbox's user owns.
-- At most one row: the best person match first, then the latest activity.
CREATE OR REPLACE FUNCTION public.crm_mailbox_find_deal_person(p_mailbox_id UUID, p_address TEXT)
RETURNS TABLE (deal_id UUID, contact_id UUID, via TEXT)
LANGUAGE plpgsql
STABLE
SECURITY DEFINER
SET search_path = public, pg_temp
AS $$
DECLARE
  v_mailbox public.crm_mailboxes%ROWTYPE;
  v_address TEXT := NULLIF(BTRIM(p_address), '');
BEGIN
  IF v_address IS NULL THEN
    RETURN;
  END IF;
  SELECT * INTO v_mailbox FROM public.crm_mailboxes m WHERE m.id = p_mailbox_id;
  IF NOT FOUND OR (v_mailbox.address IS NOT NULL AND LOWER(v_mailbox.address) = LOWER(v_address)) THEN
    RETURN;
  END IF;
  RETURN QUERY
  SELECT o.deal_id, c.id, o.via
  FROM public.contacts c
  CROSS JOIN LATERAL public.crm_open_deals_for_contact(v_mailbox.organization_id, c.id, NULL) o
  WHERE c.organization_id = v_mailbox.organization_id
    AND c.email IN (v_address, LOWER(v_address))
    AND o.owner_user_id = v_mailbox.user_id
  ORDER BY (o.via = 'person') DESC, o.last_activity_at DESC NULLS LAST, o.deal_id, c.id
  LIMIT 1;
END;
$$;

-- 5. The owner's own email (C55) ------------------------------------------------------------------------------------
-- One own_email row and one owner_email activity on the deal. Refuses (NULL, nothing written) unless the mailbox is
-- live, the deal is open, in the mailbox's workspace and owned by the mailbox's user, and the person is in that
-- workspace. A repeat of the same Unipile email returns the first row and writes nothing.
CREATE OR REPLACE FUNCTION public.crm_mailbox_log_own_email(
  p_mailbox_id UUID,
  p_deal_id UUID,
  p_contact_id UUID,
  p_unipile_email_id TEXT,
  p_provider_id TEXT,
  p_internet_message_id TEXT,
  p_in_reply_to_message_id TEXT,
  p_to_address TEXT,
  p_subject TEXT,
  p_preview TEXT,
  p_occurred_at TIMESTAMPTZ DEFAULT NULL
)
RETURNS UUID
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = public, pg_temp
AS $$
DECLARE
  v_mailbox public.crm_mailboxes%ROWTYPE;
  v_email TEXT := NULLIF(BTRIM(p_unipile_email_id), '');
  v_at TIMESTAMPTZ := LEAST(COALESCE(p_occurred_at, NOW()), NOW());
  v_subject TEXT := NULLIF(BTRIM(LEFT(p_subject, 1000)), '');
  v_id UUID;
BEGIN
  IF v_email IS NULL THEN
    RAISE EXCEPTION 'crm_mailbox_log_own_email: the Unipile email id is required' USING ERRCODE = '22023';
  END IF;
  SELECT * INTO v_mailbox FROM public.crm_mailboxes m WHERE m.id = p_mailbox_id AND m.status <> 'disconnected';
  IF NOT FOUND THEN
    RETURN NULL;
  END IF;
  SELECT m.id INTO v_id FROM public.crm_mailbox_messages m
  WHERE m.mailbox_id = p_mailbox_id AND m.unipile_email_id = v_email;
  IF v_id IS NOT NULL THEN
    RETURN v_id;
  END IF;
  IF NOT EXISTS (
    SELECT 1 FROM public.deals d
    WHERE d.id = p_deal_id AND d.organization_id = v_mailbox.organization_id AND d.closed_at IS NULL
      AND d.owner_user_id = v_mailbox.user_id
  ) OR NOT EXISTS (
    SELECT 1 FROM public.contacts c WHERE c.id = p_contact_id AND c.organization_id = v_mailbox.organization_id
  ) THEN
    RETURN NULL;
  END IF;

  INSERT INTO public.crm_mailbox_messages (
    organization_id, mailbox_id, deal_id, contact_id, direction, kind, unipile_email_id, provider_id,
    internet_message_id, in_reply_to_message_id, to_address, from_address, subject, occurred_at
  ) VALUES (
    v_mailbox.organization_id, p_mailbox_id, p_deal_id, p_contact_id, 'out', 'own_email', v_email,
    NULLIF(BTRIM(p_provider_id), ''), NULLIF(BTRIM(p_internet_message_id), ''),
    NULLIF(BTRIM(p_in_reply_to_message_id), ''), LEFT(NULLIF(BTRIM(p_to_address), ''), 320), v_mailbox.address,
    v_subject, v_at
  )
  ON CONFLICT (mailbox_id, unipile_email_id) WHERE unipile_email_id IS NOT NULL DO NOTHING
  RETURNING id INTO v_id;
  IF v_id IS NULL THEN
    SELECT m.id INTO v_id FROM public.crm_mailbox_messages m
    WHERE m.mailbox_id = p_mailbox_id AND m.unipile_email_id = v_email;
    RETURN v_id;
  END IF;

  INSERT INTO public.deal_activities (
    deal_id, organization_id, activity_type, actor, actor_user_id, contact_id, title, metadata,
    bumps_last_activity, source_event_key, created_at
  ) VALUES (
    p_deal_id, v_mailbox.organization_id, 'owner_email', 'user', v_mailbox.user_id, p_contact_id,
    COALESCE(LEFT(v_subject, 200), 'Email from your mailbox'),
    JSONB_STRIP_NULLS(JSONB_BUILD_OBJECT(
      'subject', v_subject,
      'preview', NULLIF(LEFT(BTRIM(COALESCE(p_preview, '')), 500), ''),
      'mailbox_id', p_mailbox_id,
      'crm_mailbox_message_id', v_id,
      'to', LEFT(NULLIF(BTRIM(p_to_address), ''), 320)
    )),
    TRUE, 'crm_mailbox:own:' || v_id::TEXT, v_at
  )
  ON CONFLICT (organization_id, source_event_key) WHERE source_event_key IS NOT NULL DO NOTHING;
  RETURN v_id;
END;
$$;

-- 6. A matched reply (C76) ------------------------------------------------------------------------------------------
-- One reply row on the deal and person. A repeat of the same Unipile email returns the first row. NULL (nothing
-- written) unless the mailbox is live and the deal and person are in its workspace.
CREATE OR REPLACE FUNCTION public.crm_mailbox_record_reply(
  p_mailbox_id UUID,
  p_deal_id UUID,
  p_contact_id UUID,
  p_unipile_email_id TEXT,
  p_provider_id TEXT,
  p_internet_message_id TEXT,
  p_in_reply_to_message_id TEXT,
  p_from_address TEXT,
  p_subject TEXT,
  p_occurred_at TIMESTAMPTZ DEFAULT NULL
)
RETURNS UUID
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = public, pg_temp
AS $$
DECLARE
  v_mailbox public.crm_mailboxes%ROWTYPE;
  v_email TEXT := NULLIF(BTRIM(p_unipile_email_id), '');
  v_id UUID;
BEGIN
  IF v_email IS NULL THEN
    RAISE EXCEPTION 'crm_mailbox_record_reply: the Unipile email id is required' USING ERRCODE = '22023';
  END IF;
  SELECT * INTO v_mailbox FROM public.crm_mailboxes m WHERE m.id = p_mailbox_id AND m.status <> 'disconnected';
  IF NOT FOUND
     OR NOT EXISTS (SELECT 1 FROM public.deals d WHERE d.id = p_deal_id AND d.organization_id = v_mailbox.organization_id)
     OR NOT EXISTS (SELECT 1 FROM public.contacts c
                    WHERE c.id = p_contact_id AND c.organization_id = v_mailbox.organization_id) THEN
    RETURN NULL;
  END IF;
  INSERT INTO public.crm_mailbox_messages (
    organization_id, mailbox_id, deal_id, contact_id, direction, kind, unipile_email_id, provider_id,
    internet_message_id, in_reply_to_message_id, to_address, from_address, subject, occurred_at
  ) VALUES (
    v_mailbox.organization_id, p_mailbox_id, p_deal_id, p_contact_id, 'in', 'reply', v_email,
    NULLIF(BTRIM(p_provider_id), ''), NULLIF(BTRIM(p_internet_message_id), ''),
    NULLIF(BTRIM(p_in_reply_to_message_id), ''), v_mailbox.address, LEFT(NULLIF(BTRIM(p_from_address), ''), 320),
    NULLIF(BTRIM(LEFT(p_subject, 1000)), ''), LEAST(COALESCE(p_occurred_at, NOW()), NOW())
  )
  ON CONFLICT (mailbox_id, unipile_email_id) WHERE unipile_email_id IS NOT NULL DO NOTHING
  RETURNING id INTO v_id;
  IF v_id IS NULL THEN
    SELECT m.id INTO v_id FROM public.crm_mailbox_messages m
    WHERE m.mailbox_id = p_mailbox_id AND m.unipile_email_id = v_email;
  END IF;
  RETURN v_id;
END;
$$;

-- 7. One matching job per mailbox with due events -------------------------------------------------------------------
CREATE OR REPLACE FUNCTION public.crm_mailbox_queue_event_jobs()
RETURNS INTEGER
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = public, pg_temp
AS $$
DECLARE
  v_row RECORD;
  v_count INTEGER := 0;
BEGIN
  FOR v_row IN
    SELECT DISTINCT e.organization_id, e.mailbox_id
    FROM public.crm_mailbox_events e
    WHERE (e.status = 'waiting' AND (e.not_before IS NULL OR e.not_before <= NOW()))
       OR (e.status = 'running' AND e.locked_until < NOW())
  LOOP
    BEGIN
      PERFORM public.crm_enqueue_job(
        v_row.organization_id, 'webhook_process',
        JSONB_BUILD_OBJECT('source', 'crm_mailbox', 'workspace_id', v_row.organization_id,
                           'mailbox_id', v_row.mailbox_id),
        'webhook_process:mailbox:' || v_row.mailbox_id::TEXT, NULL);
      v_count := v_count + 1;
    EXCEPTION WHEN OTHERS THEN
      RAISE WARNING 'crm_mailbox_queue_event_jobs: mailbox % not queued: % %', v_row.mailbox_id, SQLSTATE, SQLERRM;
    END;
  END LOOP;
  RETURN v_count;
END;
$$;

COMMENT ON FUNCTION public.crm_mailbox_claim_events(UUID, INTEGER, INTEGER) IS
  '487 (I-11): claims up to p_limit due events of one mailbox (waiting past not_before, or an expired lock) with SKIP LOCKED.';
COMMENT ON FUNCTION public.crm_mailbox_finish_event(BIGINT, TIMESTAMPTZ, TEXT, TEXT, TIMESTAMPTZ) IS
  '487 (I-11): ends a claimed event done, dropped (deleted, C54), retry or failed; only the claim holder; payload cleared at the end.';
COMMENT ON FUNCTION public.crm_mailbox_fill_sent(UUID, TEXT, TEXT, TEXT, TEXT) IS
  '487 (I-11, C75): the mail_sent of a Sellton send fills its deal_email row (tracking id, else provider id).';
COMMENT ON FUNCTION public.crm_mailbox_find_deal_person(UUID, TEXT) IS
  '487 (I-11, C76 rule 2, C55): the open deal of the mailbox''s user an address belongs to, in 462''s routing order.';
COMMENT ON FUNCTION public.crm_mailbox_log_own_email(UUID, UUID, UUID, TEXT, TEXT, TEXT, TEXT, TEXT, TEXT, TEXT, TIMESTAMPTZ) IS
  '487 (I-11, C55): the owner''s own email to a deal person: own_email row and owner_email activity (bumps last_activity_at).';
COMMENT ON FUNCTION public.crm_mailbox_record_reply(UUID, UUID, UUID, TEXT, TEXT, TEXT, TEXT, TEXT, TEXT, TIMESTAMPTZ) IS
  '487 (I-11, C76): one reply row for a matched email; the deal touch is written by the reply path.';
COMMENT ON FUNCTION public.crm_mailbox_queue_event_jobs() IS
  '487 (I-11): one webhook_process job (source crm_mailbox) per mailbox with due events; pg_cron every minute.';

DO $$
DECLARE
  v_fn TEXT;
BEGIN
  FOREACH v_fn IN ARRAY ARRAY[
    'public.crm_mailbox_claim_events(UUID, INTEGER, INTEGER)',
    'public.crm_mailbox_finish_event(BIGINT, TIMESTAMPTZ, TEXT, TEXT, TIMESTAMPTZ)',
    'public.crm_mailbox_fill_sent(UUID, TEXT, TEXT, TEXT, TEXT)',
    'public.crm_mailbox_find_deal_person(UUID, TEXT)',
    'public.crm_mailbox_log_own_email(UUID, UUID, UUID, TEXT, TEXT, TEXT, TEXT, TEXT, TEXT, TEXT, TIMESTAMPTZ)',
    'public.crm_mailbox_record_reply(UUID, UUID, UUID, TEXT, TEXT, TEXT, TEXT, TEXT, TEXT, TIMESTAMPTZ)',
    'public.crm_mailbox_queue_event_jobs()'
  ]
  LOOP
    EXECUTE FORMAT('REVOKE ALL ON FUNCTION %s FROM PUBLIC, anon, authenticated', v_fn);
    EXECUTE FORMAT('GRANT EXECUTE ON FUNCTION %s TO service_role', v_fn);
  END LOOP;
END $$;

-- 8. The two schedules (idempotent: unscheduled first). The outbox route and its key: app #1060
--    (src/app/api/crm-mailbox/outbox/run/route.ts, X-Internal-API-Key = INTERNAL_CRON_API_KEY).
DO $$
BEGIN
  IF TO_REGNAMESPACE('cron') IS NULL THEN
    RAISE NOTICE '487: pg_cron is not installed here; the two CRM mailbox schedules are not created';
    RETURN;
  END IF;
  IF EXISTS (SELECT 1 FROM cron.job WHERE jobname = 'sellton-crm-mailbox-events') THEN
    PERFORM cron.unschedule('sellton-crm-mailbox-events');
  END IF;
  IF EXISTS (SELECT 1 FROM cron.job WHERE jobname = 'sellton-crm-mailbox-outbox') THEN
    PERFORM cron.unschedule('sellton-crm-mailbox-outbox');
  END IF;
  PERFORM cron.schedule(
    'sellton-crm-mailbox-events',
    '* * * * *',  -- every minute: queue a matching job for each mailbox with due events
    $cron$SELECT public.crm_mailbox_queue_event_jobs();$cron$
  );
  PERFORM cron.schedule(
    'sellton-crm-mailbox-outbox',
    '*/5 * * * *',  -- every 5 minutes: send the CRM mailbox emails that are due (C81)
    $cron$
    SELECT net.http_post(
      url := (SELECT value FROM sellton_internal.cron_config WHERE key = 'public_app_url')
             || '/api/crm-mailbox/outbox/run',
      headers := jsonb_build_object(
        'Content-Type', 'application/json',
        'X-Internal-API-Key', (SELECT value FROM sellton_internal.cron_config WHERE key = 'internal_cron_api_key')
      ),
      body := jsonb_build_object('source', 'pg_cron'),
      timeout_milliseconds := 60000
    );
    $cron$
  );
END $$;

NOTIFY pgrst, 'reload schema';
