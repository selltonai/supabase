-- Reverses 550. Lossy once rows exist: the rows are which provider each workspace's writer, readers and voice use, and
-- the judge's last runs. Copy public.engine_providers first if it has rows other than the seed, and do not roll back
-- while the engine reads it (after E-R3): it would fall back to its env. engine_set_updated_at() is 444's and stays.
SET LOCAL lock_timeout = '10s';
DROP FUNCTION IF EXISTS public.engine_switch_provider(text, text, text, boolean, text);
DROP TABLE IF EXISTS public.engine_providers;
