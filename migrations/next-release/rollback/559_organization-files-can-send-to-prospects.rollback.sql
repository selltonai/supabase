-- Reverses 559: organization_files.can_send_to_prospects goes. Roll back the app first, then Modal (its read is guarded
-- and finds no ticked file once the column is gone), then this. Not recoverable: which files were ticked.
SET LOCAL lock_timeout = '10s';

ALTER TABLE public.organization_files DROP COLUMN IF EXISTS can_send_to_prospects;
