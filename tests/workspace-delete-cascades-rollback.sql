\set ON_ERROR_STOP on
-- rollback/567: no key of 567 and none of its three indexes is left; the orphan is kept. Runs after the rollback.
DO $$
BEGIN
  IF EXISTS (SELECT 1 FROM pg_constraint WHERE obj_description(oid, 'pg_constraint') LIKE '567%') THEN
    RAISE EXCEPTION 'failed: a key of 567 is left';
  END IF;
  IF to_regclass('public.idx_kb_gap_events_organization_id') IS NOT NULL
     OR to_regclass('public.idx_style_guidelines_backup_organization_id') IS NOT NULL
     OR to_regclass('public.idx_crm_opt_out_notes_organization_id') IS NOT NULL THEN
    RAISE EXCEPTION 'failed: an index of 567 is left';
  END IF;
  IF (SELECT count(*) FROM public.invitation_metadata WHERE organization_id = 'org_o567_gone') <> 1 THEN
    RAISE EXCEPTION 'failed: the rollback lost the orphan';
  END IF;
  INSERT INTO public.invitation_metadata (invitation_id, organization_id, email_address) VALUES ('inv_r_none', 'org_r567_none', 'r@example.test');
  DELETE FROM public.invitation_metadata WHERE invitation_id = 'inv_r_none';
END;
$$;
\echo '567 rollback: passed'
