-- Reverses 483. Loses the import and export history and with it the undo of earlier imports.
SET LOCAL lock_timeout = '10s';

DROP TABLE IF EXISTS public.crm_imports;
