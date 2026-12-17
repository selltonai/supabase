-- Reverses 562: the backfill, take-names and signal-note-now functions go, and the table crm_backfills with them. Roll
-- back the app first, then Modal, then this. What was written in the CRM stays (D95). Outbox rows still waiting with a
-- backfill:<switch> mark are pushed as ordinary rows by the Modal of before (the mark is read by nothing); the push
-- pipeline's earlier deals among them would end switched_off (557's from rule). Names taken stay taken; issues resolved
-- stay resolved. Signal notes queued by the button stay in crm_system_notes (557's table) and are written as any other.
SET LOCAL lock_timeout = '10s';

DROP FUNCTION IF EXISTS public.crm_signal_note_now(text, uuid, bigint, text);
DROP FUNCTION IF EXISTS public.crm_signal_note_status(text, uuid, uuid[], bigint[]);
DROP FUNCTION IF EXISTS public.crm_take_names(text, uuid, text);
DROP FUNCTION IF EXISTS public.crm_take_names_preview(text, uuid);
DROP FUNCTION IF EXISTS public.crm_take_names_candidates(text, uuid);
DROP FUNCTION IF EXISTS public.crm_backfill_status(text, uuid);
DROP FUNCTION IF EXISTS public.crm_backfill_stop(text, uuid, text, text);
DROP FUNCTION IF EXISTS public.crm_backfill_start(text, uuid, text, text, text);
DROP FUNCTION IF EXISTS public.crm_backfill_queue(text);
DROP FUNCTION IF EXISTS public.crm_backfill_preview(text, uuid, text);
DROP FUNCTION IF EXISTS public.crm_backfill_candidates(text, uuid, text, timestamptz);
DROP FUNCTION IF EXISTS public.crm_backfill_mark(text);
DROP TABLE IF EXISTS public.crm_backfills;
