-- Reverses 558: contacts.reply_insight goes. Roll back the app first, then Modal (its write is guarded and stops by
-- itself once the column is gone), then this. Not recoverable: the stored insights.
SET LOCAL lock_timeout = '10s';

ALTER TABLE public.contacts DROP COLUMN IF EXISTS reply_insight;
