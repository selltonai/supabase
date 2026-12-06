-- Rows that exist before 513 runs, so the suite can read what its backfill made of them. A disposable database only.
INSERT INTO public.organization (id, name) VALUES ('org_modes_old', 'Modes before 513');
SELECT public.ensure_crm_default_pipeline('org_modes_old');
INSERT INTO public.pipelines (organization_id, name, followups_enabled, source) VALUES
  ('org_modes_old', 'Own off', FALSE, 'sellton'),
  ('org_modes_old', 'Pulled', FALSE, 'crm_sync'),
  ('org_modes_old', 'Pulled on', TRUE, 'crm_sync'),
  ('org_modes_old', 'Imported', FALSE, 'import');
