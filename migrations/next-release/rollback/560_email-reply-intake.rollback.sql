-- Reverses 560: the reply intake goes. Roll back Modal first (without the table Modal reads every reply at once,
-- as before), then this. Not recoverable: the stored intake rows (replies still waiting are lost; read them first).
SET LOCAL lock_timeout = '10s';

DROP FUNCTION IF EXISTS public.email_reply_intake_sweep(INTEGER);
DROP FUNCTION IF EXISTS public.email_reply_intake_claim(TEXT, INTEGER, INTEGER);
DROP FUNCTION IF EXISTS public.email_reply_intake_put(TEXT, TEXT, TEXT, TEXT, TEXT, TEXT, TEXT, TIMESTAMPTZ, JSONB);
DROP TABLE IF EXISTS public.email_reply_intake;
