-- The scope as it is before 520, kept under another name to compare with. A disposable database only.
DO $$
BEGIN
  EXECUTE replace(pg_get_functiondef('public.signal_scope_companies(text, boolean)'::regprocedure),
                  'signal_scope_companies', 'signal_scope_before_520');
END;
$$;
