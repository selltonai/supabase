\set ON_ERROR_STOP on
-- 567 over an orphan (an invitation_metadata row whose workspace was already gone before 567): that table's key stays
-- NOT VALID, still refuses a new row naming no workspace and still cascades; every other table's key is validated.
-- Runs in its own database after 567. Everything rolls back.
BEGIN;
CREATE FUNCTION pg_temp.is(ok BOOLEAN, what TEXT) RETURNS VOID LANGUAGE plpgsql AS $$
BEGIN IF NOT ok THEN RAISE EXCEPTION 'failed: %', what; END IF; END $$;

SELECT pg_temp.is((SELECT NOT convalidated FROM pg_constraint WHERE conname = 'invitation_metadata_organization_id_fkey'),
                  'invitation_metadata''s key NOT VALID over the orphan');
SELECT pg_temp.is((SELECT bool_and(convalidated) FROM pg_constraint WHERE conname LIKE '%\_organization\_id\_fkey'
                     AND conname <> 'invitation_metadata_organization_id_fkey'
                     AND obj_description(oid, 'pg_constraint') LIKE '567%'), 'the other fifteen validated');
SELECT pg_temp.is((SELECT count(*) FROM pg_constraint WHERE obj_description(oid, 'pg_constraint') LIKE '567%') = 16, 'sixteen keys of 567');
SELECT pg_temp.is((SELECT count(*) FROM public.invitation_metadata WHERE organization_id = 'org_o567_gone') = 1, 'the orphan is kept');

DO $$
BEGIN
  BEGIN
    INSERT INTO public.invitation_metadata (invitation_id, organization_id, email_address) VALUES ('inv_o_none', 'org_o567_none', 'x@example.test');
    RAISE EXCEPTION 'failed: a NOT VALID key let a row naming no workspace in';
  EXCEPTION WHEN foreign_key_violation THEN NULL;
  END;
END;
$$;
INSERT INTO public.organization (id, name) VALUES ('org_o567_live', 'L');
INSERT INTO public.invitation_metadata (invitation_id, organization_id, email_address) VALUES ('inv_o_live', 'org_o567_live', 'l@example.test');
DELETE FROM public.organization WHERE id = 'org_o567_live';
SELECT pg_temp.is((SELECT count(*) FROM public.invitation_metadata WHERE organization_id = 'org_o567_live') = 0, 'the NOT VALID key still cascades');
ROLLBACK;
\echo '567 over an orphan: passed'
