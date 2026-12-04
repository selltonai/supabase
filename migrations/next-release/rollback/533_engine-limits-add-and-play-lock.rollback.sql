-- Reverses 533. engine_limits and its rows stay (444's). Lossy only for engine_play_leases: the holds in force are
-- dropped, so ship the engine that no longer calls these functions first (it would fail to take a play), or roll back
-- while the API runs one process. Re-runnable.
SET LOCAL lock_timeout = '10s';
DROP FUNCTION IF EXISTS public.engine_play_unlock(text, text, text);
DROP FUNCTION IF EXISTS public.engine_play_lock(text, text, text, integer);
DROP FUNCTION IF EXISTS public.engine_limits_add(text, text, text, text, jsonb);
DROP TABLE IF EXISTS public.engine_play_leases;
NOTIFY pgrst, 'reload schema';
