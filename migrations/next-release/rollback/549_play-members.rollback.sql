-- Reverses 549. Lossy once rows exist: after E-M2 the rows are a play's members. Copy public.play_members first if it
-- has rows, and do not roll back while the engine reads them (a reader's flag on) or once the JSON lists are dropped.
-- engine_set_updated_at() is 444's and stays.
SET LOCAL lock_timeout = '10s';
DROP VIEW IF EXISTS public.play_members_json;
DROP TABLE IF EXISTS public.play_members;
