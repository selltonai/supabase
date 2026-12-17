-- ============================================================
-- Migration: 559_organization-files-can-send-to-prospects (stage: next-release/559; renumber at promotion if 559 is taken)
-- Date:      2026-12-17
-- Purpose:   Reply lane 3 (REVIEW_REPLY_INTELLIGENCE_2026_12_17.md R5, confirmed by Borce 2026-12-17). One tick per
--            knowledge-base file, "Can be sent to prospects", off by default. Only a ticked file can become a share
--            link in an email reply (one link per reply, the rep approves it first). Case studies keep their own path.
--            organization_files.shared_with_client is not reused: the app sets it to true on every upload.
-- Projects:  selltonai-database/supabase (owner); selltonai (the Knowledge Brain file list ticks it) and selltonai-modal
--            (the reply writer reads it, guarded: a missing column means no file is ticked, never a failed webhook).
-- Contract:  Additive. NOT NULL with a constant default, so existing rows read false and nothing changes for them.
--            No existing column, function or row changes. Safe to run twice.
-- Rollback:  rollback/559_organization-files-can-send-to-prospects.rollback.sql
-- ============================================================
ALTER TABLE public.organization_files
    ADD COLUMN IF NOT EXISTS can_send_to_prospects boolean NOT NULL DEFAULT false;

COMMENT ON COLUMN public.organization_files.can_send_to_prospects IS
    'Reply lane 3: the workspace ticked "Can be sent to prospects". Only such a file may be linked in an email reply, one link per reply, chosen when their question or objection matches it; the reply always waits for the rep. Off by default.';
