-- ============================================================
-- Rollback: 541_crm-mail-handover-copy-and-reply-claims
-- Reverses 541: the reply claims and the expected handover copies are dropped with their functions; received
-- handover_copy emails are deleted and crm_mailbox_messages' kind check goes back to 484's. Modal M-1 and M-7 and the
-- app's C5 part of W-3 must be rolled back first.
-- ============================================================
SET LOCAL lock_timeout = '10s';

DROP FUNCTION IF EXISTS public.crm_set_reply_claim_task(TEXT, TEXT, TEXT, UUID);
DROP FUNCTION IF EXISTS public.crm_claim_reply(TEXT, TEXT, TEXT, UUID, UUID, BOOLEAN);
DROP FUNCTION IF EXISTS public.crm_match_handover_copy(TEXT, UUID, TEXT, UUID);
DROP FUNCTION IF EXISTS public.crm_expect_handover_copy(TEXT, UUID, UUID, UUID, TEXT, TEXT, TIMESTAMPTZ);
DROP TABLE IF EXISTS public.crm_reply_claims;
DROP TABLE IF EXISTS public.crm_handover_copy_expected;
DROP FUNCTION IF EXISTS public.crm_mail_message_id_norm(TEXT);

DELETE FROM public.crm_mailbox_messages WHERE kind = 'handover_copy';
ALTER TABLE public.crm_mailbox_messages DROP CONSTRAINT IF EXISTS crm_mailbox_messages_kind_check;
ALTER TABLE public.crm_mailbox_messages ADD CONSTRAINT crm_mailbox_messages_kind_check CHECK (
  (direction = 'out' AND kind IN ('deal_email', 'own_email')) OR (direction = 'in' AND kind = 'reply')
);
