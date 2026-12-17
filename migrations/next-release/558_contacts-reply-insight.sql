-- ============================================================
-- Migration: 558_contacts-reply-insight (stage: next-release/558; renumber at promotion if 558 is taken)
-- Date:      2026-12-17
-- Purpose:   Reply lane 2 (PLAN_REPLY_HANDLING_FIXES_2026_12_10.md, section 2b N3 and section 6 correction 4,
--            confirmed by Borce 2026-12-17). A "no" by email is no longer only a farewell: the reply asks why, once.
--            What the person says about why (timing, priority, reason, competitor, budget) is kept on the contact:
--            contacts.reply_insight = {kind, their_words, date, message_id, channel, asked_at, ...}.
--            asked_at says the discovery question was drafted, so a second "no" gets a plain close, never a second
--            question. Nullable, no default: every existing row reads as before.
-- Projects:  selltonai-database/supabase (owner); selltonai-modal (reply_writer writes it, guarded: a missing column
--            never fails the webhook) and selltonai (the contact page shows one line) read it.
-- Contract:  Additive. No existing column, function or row changes. Safe to run twice.
-- Rollback:  rollback/558_contacts-reply-insight.rollback.sql
-- ============================================================
ALTER TABLE public.contacts ADD COLUMN IF NOT EXISTS reply_insight jsonb;

COMMENT ON COLUMN public.contacts.reply_insight IS
    'Reply lane 2: what the person said about why they said no, by email. {kind: timing|priority|reason|competitor|budget, their_words, date, message_id, channel, asked_at}. Written by selltonai-modal reply_writer; shown on the contact page. NULL = nothing known.';
