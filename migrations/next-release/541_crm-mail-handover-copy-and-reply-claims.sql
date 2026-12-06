-- ============================================================
-- Migration: 541_crm-mail-handover-copy-and-reply-claims
-- Date:      2026-12-06
-- Purpose:   CRM mail (PLAN_CRM_MAIL_THREADS_ATTACHMENTS_2026_12_06.md rev 3, contract DB-3 and DB-5; C4, C5):
--              1. crm_mailbox_messages kind 'handover_copy' (direction 'in', no send status): the copy of the C52
--                 handover answer that reaches the holder's CRM mailbox by cc. Schema only now; used after Thursday.
--              2. crm_handover_copy_expected: the record the app writes when it sends that answer (deal, person, holder
--                 mailbox, the Message-ID, subject, time). crm_expect_handover_copy writes it; crm_match_handover_copy
--                 keeps a received copy only when it meets a waiting record of that mailbox with that Message-ID,
--                 sent within 7 days (a forged sender is ignored).
--              3. crm_reply_claims: one reply, one task (C4). The play entry (gmail-api) and the CRM entry (Unipile) of
--                 the same email claim it by its Message-ID; the first claims; a later CRM entry whose mailbox is the
--                 holder's takes it over from the play entry; anything else later loses. crm_claim_reply,
--                 crm_set_reply_claim_task.
-- Projects:  selltonai-database/supabase (owner); selltonai-modal (M-1, M-7); selltonai (W-3 after Thursday).
-- Contract:  CONTRACT_CRM_MAIL_2026_12_06.md section 1 (DB-3, DB-5). Additive.
-- Depends:   349 (deals), 484 (crm_mailboxes, crm_mailbox_messages), 540 (none; numbered after it).
-- Rollback:  rollback/541_crm-mail-handover-copy-and-reply-claims.rollback.sql
-- ============================================================

SET LOCAL lock_timeout = '10s';

-- A Message-ID as compared here: no spaces, no angle brackets -------------------------------------------------------------
CREATE OR REPLACE FUNCTION public.crm_mail_message_id_norm(p_value TEXT)
RETURNS TEXT
LANGUAGE sql
IMMUTABLE
SET search_path = public, pg_temp
AS $$
  SELECT NULLIF(LEFT(BTRIM(COALESCE(p_value, ''), E' \t\r\n<>'), 1000), '');
$$;

-- 1. crm_mailbox_messages kind handover_copy (DB-3) -------------------------------------------------------------------------
ALTER TABLE public.crm_mailbox_messages DROP CONSTRAINT IF EXISTS crm_mailbox_messages_kind_check;
ALTER TABLE public.crm_mailbox_messages ADD CONSTRAINT crm_mailbox_messages_kind_check CHECK (
  (direction = 'out' AND kind IN ('deal_email', 'own_email'))
  OR (direction = 'in' AND kind = 'reply')
  OR (direction = 'in' AND kind = 'handover_copy')
);
-- send_status stays NULL for it: crm_mailbox_messages_send_status_check (484) already says so for every kind but deal_email.

-- 2. crm_handover_copy_expected (DB-3, C5) ---------------------------------------------------------------------------------
CREATE TABLE IF NOT EXISTS public.crm_handover_copy_expected (
  id UUID PRIMARY KEY DEFAULT gen_random_uuid(),
  organization_id TEXT NOT NULL REFERENCES public.organization(id) ON DELETE CASCADE,
  deal_id UUID NOT NULL REFERENCES public.deals(id) ON DELETE CASCADE,
  contact_id UUID REFERENCES public.contacts(id) ON DELETE SET NULL,
  mailbox_id UUID NOT NULL REFERENCES public.crm_mailboxes(id) ON DELETE CASCADE,
  gmail_message_id TEXT NOT NULL,
  subject TEXT,
  sent_at TIMESTAMPTZ,
  matched_message_id UUID REFERENCES public.crm_mailbox_messages(id) ON DELETE SET NULL,
  created_at TIMESTAMPTZ NOT NULL DEFAULT NOW(),
  CONSTRAINT crm_handover_copy_expected_message_id_check CHECK (
    BTRIM(gmail_message_id) <> '' AND LENGTH(gmail_message_id) <= 1000
  ),
  CONSTRAINT crm_handover_copy_expected_subject_check CHECK (subject IS NULL OR LENGTH(subject) <= 1000)
);
CREATE UNIQUE INDEX IF NOT EXISTS idx_crm_handover_copy_expected_message
  ON public.crm_handover_copy_expected (mailbox_id, gmail_message_id);
CREATE INDEX IF NOT EXISTS idx_crm_handover_copy_expected_deal_id_fk ON public.crm_handover_copy_expected (deal_id);
CREATE INDEX IF NOT EXISTS idx_crm_handover_copy_expected_contact_id_fk
  ON public.crm_handover_copy_expected (contact_id) WHERE contact_id IS NOT NULL;
CREATE INDEX IF NOT EXISTS idx_crm_handover_copy_expected_matched_message_id_fk
  ON public.crm_handover_copy_expected (matched_message_id) WHERE matched_message_id IS NOT NULL;
CREATE INDEX IF NOT EXISTS idx_crm_handover_copy_expected_org ON public.crm_handover_copy_expected (organization_id);

COMMENT ON TABLE public.crm_handover_copy_expected IS
  '541 (CRM mail C5): the copy of a handover answer the holder''s CRM mailbox should receive by cc. A received handover_copy is kept only when it meets a waiting record of that mailbox with that Message-ID within 7 days.';

ALTER TABLE public.crm_handover_copy_expected ENABLE ROW LEVEL SECURITY;
REVOKE ALL ON TABLE public.crm_handover_copy_expected FROM anon, authenticated;
GRANT ALL ON TABLE public.crm_handover_copy_expected TO service_role;

CREATE OR REPLACE FUNCTION public.crm_expect_handover_copy(
  p_organization_id TEXT,
  p_deal_id UUID,
  p_contact_id UUID,
  p_mailbox_id UUID,
  p_gmail_message_id TEXT,
  p_subject TEXT,
  p_sent_at TIMESTAMPTZ
) RETURNS UUID
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = public, pg_temp
AS $$
DECLARE
  v_id UUID;
  v_message_id TEXT := public.crm_mail_message_id_norm(p_gmail_message_id);
BEGIN
  IF p_organization_id IS NULL OR BTRIM(p_organization_id) = '' OR p_deal_id IS NULL OR p_mailbox_id IS NULL
     OR v_message_id IS NULL THEN
    RAISE EXCEPTION 'handover copy: workspace, deal, mailbox and Message-ID are required' USING ERRCODE = '22023';
  END IF;
  IF NOT EXISTS (SELECT 1 FROM public.deals d WHERE d.id = p_deal_id AND d.organization_id = p_organization_id) THEN
    RAISE EXCEPTION 'handover copy: deal not found' USING ERRCODE = 'P0002', DETAIL = 'deal_not_found';
  END IF;
  IF NOT EXISTS (SELECT 1 FROM public.crm_mailboxes b WHERE b.id = p_mailbox_id AND b.organization_id = p_organization_id) THEN
    RAISE EXCEPTION 'handover copy: mailbox not found' USING ERRCODE = 'P0002', DETAIL = 'mailbox_not_found';
  END IF;
  IF p_contact_id IS NOT NULL AND NOT EXISTS (
    SELECT 1 FROM public.contacts c WHERE c.id = p_contact_id AND c.organization_id = p_organization_id
  ) THEN
    RAISE EXCEPTION 'handover copy: person not found' USING ERRCODE = 'P0002', DETAIL = 'contact_not_found';
  END IF;

  INSERT INTO public.crm_handover_copy_expected (
    organization_id, deal_id, contact_id, mailbox_id, gmail_message_id, subject, sent_at
  ) VALUES (
    p_organization_id, p_deal_id, p_contact_id, p_mailbox_id, v_message_id,
    LEFT(NULLIF(BTRIM(COALESCE(p_subject, '')), ''), 1000), COALESCE(p_sent_at, NOW())
  )
  ON CONFLICT (mailbox_id, gmail_message_id) DO NOTHING
  RETURNING id INTO v_id;
  IF v_id IS NULL THEN
    SELECT e.id INTO v_id FROM public.crm_handover_copy_expected e
     WHERE e.mailbox_id = p_mailbox_id AND e.gmail_message_id = v_message_id;
  END IF;
  RETURN v_id;
END;
$$;

CREATE OR REPLACE FUNCTION public.crm_match_handover_copy(
  p_organization_id TEXT,
  p_mailbox_id UUID,
  p_internet_message_id TEXT,
  p_message_id UUID
) RETURNS JSONB
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = public, pg_temp
AS $$
DECLARE
  v_row public.crm_handover_copy_expected;
  v_message_id TEXT := public.crm_mail_message_id_norm(p_internet_message_id);
  v_no JSONB := JSONB_BUILD_OBJECT('matched', FALSE, 'deal_id', NULL, 'contact_id', NULL);
BEGIN
  IF p_organization_id IS NULL OR BTRIM(p_organization_id) = '' OR p_mailbox_id IS NULL THEN
    RAISE EXCEPTION 'handover copy: workspace and mailbox are required' USING ERRCODE = '22023';
  END IF;
  IF v_message_id IS NULL THEN
    RETURN v_no;
  END IF;
  IF p_message_id IS NOT NULL AND NOT EXISTS (
    SELECT 1 FROM public.crm_mailbox_messages m
     WHERE m.id = p_message_id AND m.organization_id = p_organization_id AND m.mailbox_id = p_mailbox_id
  ) THEN
    RAISE EXCEPTION 'handover copy: mailbox email not found in this mailbox' USING ERRCODE = 'P0002',
      DETAIL = 'mailbox_message_not_found';
  END IF;

  SELECT * INTO v_row FROM public.crm_handover_copy_expected e
   WHERE e.organization_id = p_organization_id
     AND e.mailbox_id = p_mailbox_id
     AND e.gmail_message_id = v_message_id
     AND COALESCE(e.sent_at, e.created_at) >= NOW() - INTERVAL '7 days'
     AND (e.matched_message_id IS NULL OR e.matched_message_id IS NOT DISTINCT FROM p_message_id)
   FOR UPDATE;
  IF v_row.id IS NULL THEN
    RETURN v_no;
  END IF;

  IF v_row.matched_message_id IS NULL AND p_message_id IS NOT NULL THEN
    UPDATE public.crm_handover_copy_expected e SET matched_message_id = p_message_id WHERE e.id = v_row.id;
  END IF;
  RETURN JSONB_BUILD_OBJECT('matched', TRUE, 'deal_id', v_row.deal_id, 'contact_id', v_row.contact_id);
END;
$$;

-- 3. crm_reply_claims (DB-5, C4) ------------------------------------------------------------------------------------------
CREATE TABLE IF NOT EXISTS public.crm_reply_claims (
  organization_id TEXT NOT NULL REFERENCES public.organization(id) ON DELETE CASCADE,
  internet_message_id TEXT NOT NULL,
  entry TEXT NOT NULL,
  contact_id UUID REFERENCES public.contacts(id) ON DELETE SET NULL,
  deal_id UUID REFERENCES public.deals(id) ON DELETE SET NULL,
  task_id UUID REFERENCES public.tasks(id) ON DELETE SET NULL,
  created_at TIMESTAMPTZ NOT NULL DEFAULT NOW(),
  updated_at TIMESTAMPTZ NOT NULL DEFAULT NOW(),
  PRIMARY KEY (organization_id, internet_message_id),
  CONSTRAINT crm_reply_claims_entry_check CHECK (entry IN ('crm', 'play')),
  CONSTRAINT crm_reply_claims_message_id_check CHECK (
    BTRIM(internet_message_id) <> '' AND LENGTH(internet_message_id) <= 1000
  )
);
CREATE INDEX IF NOT EXISTS idx_crm_reply_claims_contact_id_fk ON public.crm_reply_claims (contact_id) WHERE contact_id IS NOT NULL;
CREATE INDEX IF NOT EXISTS idx_crm_reply_claims_deal_id_fk ON public.crm_reply_claims (deal_id) WHERE deal_id IS NOT NULL;
CREATE INDEX IF NOT EXISTS idx_crm_reply_claims_task_id_fk ON public.crm_reply_claims (task_id) WHERE task_id IS NOT NULL;

COMMENT ON TABLE public.crm_reply_claims IS
  '541 (CRM mail C4): one reply, one task. The play entry (gmail-api) and the CRM entry (Unipile) claim a reply by its Message-ID; the first claims, a CRM entry of the holder''s mailbox takes it over from the play entry, anything else later loses.';

ALTER TABLE public.crm_reply_claims ENABLE ROW LEVEL SECURITY;
REVOKE ALL ON TABLE public.crm_reply_claims FROM anon, authenticated;
GRANT ALL ON TABLE public.crm_reply_claims TO service_role;

CREATE OR REPLACE FUNCTION public.crm_claim_reply(
  p_organization_id TEXT,
  p_internet_message_id TEXT,
  p_entry TEXT,
  p_contact_id UUID,
  p_deal_id UUID,
  p_crm_is_holder BOOLEAN
) RETURNS JSONB
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = public, pg_temp
AS $$
DECLARE
  v_message_id TEXT := public.crm_mail_message_id_norm(p_internet_message_id);
  v_row public.crm_reply_claims;
  v_done BOOLEAN;
BEGIN
  IF p_organization_id IS NULL OR BTRIM(p_organization_id) = '' OR v_message_id IS NULL THEN
    RAISE EXCEPTION 'reply claim: workspace and Message-ID are required' USING ERRCODE = '22023';
  END IF;
  IF p_entry IS NULL OR p_entry NOT IN ('crm', 'play') THEN
    RAISE EXCEPTION 'reply claim: entry is crm or play' USING ERRCODE = '22023', DETAIL = 'bad_entry';
  END IF;
  IF p_contact_id IS NOT NULL AND NOT EXISTS (
    SELECT 1 FROM public.contacts c WHERE c.id = p_contact_id AND c.organization_id = p_organization_id
  ) THEN
    RAISE EXCEPTION 'reply claim: person not found' USING ERRCODE = 'P0002', DETAIL = 'contact_not_found';
  END IF;
  IF p_deal_id IS NOT NULL AND NOT EXISTS (
    SELECT 1 FROM public.deals d WHERE d.id = p_deal_id AND d.organization_id = p_organization_id
  ) THEN
    RAISE EXCEPTION 'reply claim: deal not found' USING ERRCODE = 'P0002', DETAIL = 'deal_not_found';
  END IF;

  INSERT INTO public.crm_reply_claims (organization_id, internet_message_id, entry, contact_id, deal_id)
  VALUES (p_organization_id, v_message_id, p_entry, p_contact_id, p_deal_id)
  ON CONFLICT (organization_id, internet_message_id) DO NOTHING
  RETURNING TRUE INTO v_done;
  IF v_done THEN
    RETURN JSONB_BUILD_OBJECT('won', TRUE, 'first', TRUE, 'existing_entry', NULL, 'existing_task_id', NULL);
  END IF;

  SELECT * INTO v_row FROM public.crm_reply_claims r
   WHERE r.organization_id = p_organization_id AND r.internet_message_id = v_message_id
   FOR UPDATE;

  IF v_row.entry = 'play' AND p_entry = 'crm' AND COALESCE(p_crm_is_holder, FALSE) THEN
    UPDATE public.crm_reply_claims r
       SET entry = 'crm', contact_id = COALESCE(p_contact_id, r.contact_id), deal_id = COALESCE(p_deal_id, r.deal_id),
           task_id = NULL, updated_at = NOW()
     WHERE r.organization_id = p_organization_id AND r.internet_message_id = v_message_id;
    RETURN JSONB_BUILD_OBJECT('won', TRUE, 'first', FALSE, 'existing_entry', 'play', 'existing_task_id', v_row.task_id);
  END IF;

  RETURN JSONB_BUILD_OBJECT('won', FALSE, 'first', FALSE, 'existing_entry', v_row.entry, 'existing_task_id', v_row.task_id);
END;
$$;

CREATE OR REPLACE FUNCTION public.crm_set_reply_claim_task(
  p_organization_id TEXT,
  p_internet_message_id TEXT,
  p_entry TEXT,
  p_task_id UUID
) RETURNS BOOLEAN
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = public, pg_temp
AS $$
DECLARE
  v_message_id TEXT := public.crm_mail_message_id_norm(p_internet_message_id);
  v_n INTEGER;
BEGIN
  IF p_organization_id IS NULL OR BTRIM(p_organization_id) = '' OR v_message_id IS NULL OR p_task_id IS NULL THEN
    RAISE EXCEPTION 'reply claim: workspace, Message-ID and task are required' USING ERRCODE = '22023';
  END IF;
  IF NOT EXISTS (SELECT 1 FROM public.tasks t WHERE t.id = p_task_id AND t.organization_id = p_organization_id) THEN
    RAISE EXCEPTION 'reply claim: task not found' USING ERRCODE = 'P0002', DETAIL = 'task_not_found';
  END IF;
  -- only the entry that holds the claim sets its task; FALSE tells a caller that lost the claim in between
  UPDATE public.crm_reply_claims r
     SET task_id = p_task_id, updated_at = NOW()
   WHERE r.organization_id = p_organization_id AND r.internet_message_id = v_message_id AND r.entry = p_entry;
  GET DIAGNOSTICS v_n = ROW_COUNT;
  RETURN v_n > 0;
END;
$$;

-- Rights: service role only ------------------------------------------------------------------------------------------------
COMMENT ON FUNCTION public.crm_expect_handover_copy(TEXT, UUID, UUID, UUID, TEXT, TEXT, TIMESTAMPTZ) IS
  '541 (CRM mail C5): the app records the copy it expects in the holder''s CRM mailbox when it sends the handover answer. Idempotent on (mailbox, Message-ID).';
COMMENT ON FUNCTION public.crm_match_handover_copy(TEXT, UUID, TEXT, UUID) IS
  '541 (CRM mail C5): {matched, deal_id, contact_id}; only a waiting record of that mailbox with that Message-ID, sent within 7 days, matches.';
COMMENT ON FUNCTION public.crm_claim_reply(TEXT, TEXT, TEXT, UUID, UUID, BOOLEAN) IS
  '541 (CRM mail C4): {won, first, existing_entry, existing_task_id}. The first entry claims; a later crm entry of the holder''s mailbox takes over from play (existing_task_id = the play task to cancel); anything else later loses.';
COMMENT ON FUNCTION public.crm_set_reply_claim_task(TEXT, TEXT, TEXT, UUID) IS
  '541 (CRM mail C4): the task of a claim, set by the entry that holds it; FALSE when that entry no longer holds it.';

REVOKE ALL ON FUNCTION public.crm_mail_message_id_norm(TEXT) FROM PUBLIC, anon, authenticated;
REVOKE ALL ON FUNCTION public.crm_expect_handover_copy(TEXT, UUID, UUID, UUID, TEXT, TEXT, TIMESTAMPTZ) FROM PUBLIC, anon, authenticated;
REVOKE ALL ON FUNCTION public.crm_match_handover_copy(TEXT, UUID, TEXT, UUID) FROM PUBLIC, anon, authenticated;
REVOKE ALL ON FUNCTION public.crm_claim_reply(TEXT, TEXT, TEXT, UUID, UUID, BOOLEAN) FROM PUBLIC, anon, authenticated;
REVOKE ALL ON FUNCTION public.crm_set_reply_claim_task(TEXT, TEXT, TEXT, UUID) FROM PUBLIC, anon, authenticated;

GRANT EXECUTE ON FUNCTION public.crm_mail_message_id_norm(TEXT) TO service_role;
GRANT EXECUTE ON FUNCTION public.crm_expect_handover_copy(TEXT, UUID, UUID, UUID, TEXT, TEXT, TIMESTAMPTZ) TO service_role;
GRANT EXECUTE ON FUNCTION public.crm_match_handover_copy(TEXT, UUID, TEXT, UUID) TO service_role;
GRANT EXECUTE ON FUNCTION public.crm_claim_reply(TEXT, TEXT, TEXT, UUID, UUID, BOOLEAN) TO service_role;
GRANT EXECUTE ON FUNCTION public.crm_set_reply_claim_task(TEXT, TEXT, TEXT, UUID) TO service_role;
