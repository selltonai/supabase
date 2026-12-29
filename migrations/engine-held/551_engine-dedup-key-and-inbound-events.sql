-- ============================================================
-- Migration: 551_engine-dedup-key-and-inbound-events (stage: next-release/551)
-- Renumbered: 536 to 551 on 2026-12-14 (stage took 533 to 547 for the CRM, LinkedIn and outreach work).
-- Date:      2026-12-04
-- Status:    Lane D (card D1-10) for Zoran's review. Not applied anywhere.
-- Purpose:   1. engine_actions.dedup_key unique: made sure of (442 already declares it UNIQUE; this adds the constraint
--               only where it is missing) and documented as the universal key {kind}:{play}:{person}:{step}:{version}
--               (spec 9.7). Unblocks E-R4: every handler idempotent by the key.
--            2. inbound_events (NEW, EMPTY): one row per event a receiver gets, written before parsing (the Unipile
--               mail, connected and account hooks today, the gmail-api's forward and the reconciliation poll later).
--               Events that are not ours stay as `dropped` rows with the reason, 30 days. Unblocks E-R1.
-- Left out:  `prompt_version` columns (the card's third item). None of its tables exist yet: `touches` and
--            `person_events` (D1-9) and `tool_log` (D1-17) are still to be made and get the column when they are born;
--            the engine's drafts are JSON in the play's state (campaigns.metadata.engine), not rows, so the version is a
--            key there; `reply_drafts` is the old reply handler's (Modal) and the engine never writes it.
-- Naming:    spec 9.5 also names `inbound_events` for stage 4's inbound leads (door, fields, UTM, consent, fit, owner,
--            response clock). This is the same table: a form's or a door's lead is one more inbound event. Stage 4 adds
--            its columns to it, nullable.
-- Projects:  sellton-new-engine (the only writer and reader). selltonai, selltonai-modal, backoffice, selltonai-mobile:
--            none (nothing of theirs is touched; engine_actions is the engine's own).
-- Contract:  Additive. One new, empty table; a comment and (where missing) a unique constraint on engine_actions.
--            Nothing writes inbound_events until E-R1 ships, so applying this file changes no behaviour.
--            Service role only: RLS on with no policies, no privileges for anon or authenticated (as 444).
-- Depends:   442 (engine_actions), 444 (engine_set_updated_at), public.organization, public.campaigns, public.contacts.
-- Rollback:  rollback/551_engine-dedup-key-and-inbound-events.rollback.sql
-- Re-apply:  idempotent (IF NOT EXISTS, a guarded DO block, DROP TRIGGER IF EXISTS); a second run changes nothing.
-- ============================================================

SET LOCAL lock_timeout = '10s';

-- ---- 1. engine_actions.dedup_key --------------------------------------------------------------------------------
-- 442 made it `dedup_key text UNIQUE` (engine_actions_dedup_key_key). Add it only if a database lacks a unique index
-- on the column alone; never a second one.
DO $$
BEGIN
  IF to_regclass('public.engine_actions') IS NULL THEN
    RAISE EXCEPTION '551 needs public.engine_actions (442): apply 442 first';
  END IF;
  IF to_regprocedure('public.engine_set_updated_at()') IS NULL THEN
    RAISE EXCEPTION '551 needs public.engine_set_updated_at() (444): apply 444 first';
  END IF;
  IF NOT EXISTS (
    SELECT 1 FROM pg_index i
     WHERE i.indrelid = 'public.engine_actions'::regclass AND i.indisunique AND i.indnkeyatts = 1 AND i.indpred IS NULL
       AND i.indkey[0] = (SELECT attnum FROM pg_attribute
                           WHERE attrelid = 'public.engine_actions'::regclass AND attname = 'dedup_key')
  ) THEN
    ALTER TABLE public.engine_actions ADD CONSTRAINT engine_actions_dedup_key_key UNIQUE (dedup_key);
  END IF;
END $$;

COMMENT ON COLUMN public.engine_actions.dedup_key IS
  'The row''s idempotency key, unique across all workspaces; NULLs never collide. A second insert with the same key is '
  'a unique_violation (23505), which the engine reads as "already written". The universal form is '
  '{kind}:{play}:{person}:{step}:{version} (spec 9.7, E-R4); inbound rows use the provider''s own id '
  '(unipile:mail_received:<email_id>), the same key as their inbound_events row.';

-- ---- 2. inbound_events ------------------------------------------------------------------------------------------
-- Today (api/webhooks.py) a Unipile mail event goes straight to an engine_actions row (kind inbound) and an event that
-- is not ours is answered "ignored" and kept nowhere. E-R1: the receiver writes this row first, before parsing; the
-- row then becomes a ledger row (queued, action_id), or stays as `dropped` with the reason for 30 days.
--   status       received (written, not yet parsed) · queued (a ledger row made) · handled · dropped · failed
--   net          which of the three nets found it: webhook · poll (the 15-minute reconciliation) · audit (the daily
--                count) · manual ("I got a reply you didn't see")
--   drop_reason  required when dropped, a short key: not_our_thread, unknown_event, no_workspace, mailbox_gone, ...
--                Kept when a dropped row is found to be ours and handled late, as its history.
--   kind         what it turned out to be once parsed (reply, bounce, auto_reply, sent, status, lead, ...); NULL before
--   payload      the body as it came. For a dropped row the engine keeps only what finds the message again (ids,
--                sender, subject), never the body of mail in a thread we didn't start (D11)
-- organization_id is NULL only when the receiver could not tell the workspace (then the row is dropped, no_workspace).
CREATE TABLE IF NOT EXISTS public.inbound_events (
  id uuid PRIMARY KEY DEFAULT gen_random_uuid(),
  organization_id text REFERENCES public.organization(id) ON DELETE CASCADE,
  source text NOT NULL CHECK (source <> ''),  -- unipile · gmail_api · brain · form · ...
  hook text,                                  -- the receiver's route: mail · connected · account · ...
  event text,                                 -- the provider's event name: mail_received · mail_sent · ...
  net text NOT NULL DEFAULT 'webhook' CHECK (net IN ('webhook', 'poll', 'audit', 'manual')),
  external_id text,                           -- the provider's id of the thing (email_id, Message-ID)
  account_id text,                            -- the mailbox or account it came for
  dedup_key text,                             -- as the ledger's: a second delivery or the poll's copy is a 23505
  status text NOT NULL DEFAULT 'received' CHECK (status IN ('received', 'queued', 'handled', 'dropped', 'failed')),
  drop_reason text,
  kind text,
  play_id uuid REFERENCES public.campaigns(id) ON DELETE SET NULL,
  contact_id uuid REFERENCES public.contacts(id) ON DELETE SET NULL,
  action_id uuid REFERENCES public.engine_actions(id) ON DELETE SET NULL,  -- the ledger row it became
  payload jsonb NOT NULL DEFAULT '{}'::jsonb,
  handled_at timestamptz,
  created_at timestamptz NOT NULL DEFAULT now(),  -- when the receiver got it
  updated_at timestamptz NOT NULL DEFAULT now(),
  CONSTRAINT inbound_events_dedup_key_key UNIQUE (dedup_key),
  CONSTRAINT inbound_events_dropped_reason_check CHECK (status <> 'dropped' OR coalesce(drop_reason, '') <> '')
);
-- "Which replies did you drop this month and why", a workspace's own rows by status and time.
CREATE INDEX IF NOT EXISTS idx_inbound_events_org_status_created ON public.inbound_events (organization_id, status, created_at DESC);
-- The 30-day prune: DELETE ... WHERE status = 'dropped' AND created_at < now() - interval '30 days'.
CREATE INDEX IF NOT EXISTS idx_inbound_events_dropped_created ON public.inbound_events (created_at) WHERE status = 'dropped';
-- Rows written but never parsed (a receiver that died between the row and the ledger): the worker's sweep.
CREATE INDEX IF NOT EXISTS idx_inbound_events_received_created ON public.inbound_events (created_at) WHERE status = 'received';
-- The three links, so deleting a ledger row (the engine's prune), a person or a play (the web's deletes) never scans
-- this table.
CREATE INDEX IF NOT EXISTS idx_inbound_events_action ON public.inbound_events (action_id) WHERE action_id IS NOT NULL;
CREATE INDEX IF NOT EXISTS idx_inbound_events_contact ON public.inbound_events (contact_id) WHERE contact_id IS NOT NULL;
CREATE INDEX IF NOT EXISTS idx_inbound_events_play ON public.inbound_events (play_id) WHERE play_id IS NOT NULL;

-- updated_at: 444's shared function.
DROP TRIGGER IF EXISTS inbound_events_updated_at ON public.inbound_events;
CREATE TRIGGER inbound_events_updated_at BEFORE UPDATE ON public.inbound_events
  FOR EACH ROW EXECUTE FUNCTION public.engine_set_updated_at();

-- Access: the service role only (as 428, 443 and 444). RLS on with no policies, on purpose.
REVOKE ALL ON TABLE public.inbound_events FROM PUBLIC, anon, authenticated;
GRANT ALL ON TABLE public.inbound_events TO service_role;
ALTER TABLE public.inbound_events ENABLE ROW LEVEL SECURITY;

COMMENT ON TABLE public.inbound_events IS
  'Every event a receiver gets, one row each, written before parsing (E-R1). Queued rows point at their ledger row; '
  'dropped rows keep the reason and are pruned after 30 days. Service role only.';

-- Verify (read-only): the table with RLS on, one unique key on engine_actions.dedup_key.
SELECT tablename, rowsecurity FROM pg_tables WHERE schemaname = 'public' AND tablename = 'inbound_events';
SELECT conname FROM pg_constraint WHERE conrelid = 'public.engine_actions'::regclass AND contype = 'u';
