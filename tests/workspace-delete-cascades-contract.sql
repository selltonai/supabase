\set ON_ERROR_STOP on

-- 567 (GAP-701b): sixteen tables go with their workspace. On stage's schema (operations/schema-dumps/stage-schema.sql)
-- with 567 applied. Run with tests/run-workspace-delete-cascades-contract.sh. Everything rolls back. A disposable
-- database only.
BEGIN;
SET LOCAL TIME ZONE 'UTC';

CREATE FUNCTION pg_temp.is(ok BOOLEAN, what TEXT) RETURNS VOID LANGUAGE plpgsql AS $$
BEGIN IF NOT ok THEN RAISE EXCEPTION 'failed: %', what; END IF; END $$;

-- 1. Each of the sixteen has one validated key to organization that cascades; the three indexes are there
DO $$
DECLARE t TEXT;
BEGIN
  FOREACH t IN ARRAY ARRAY[
    'campaign_contacts', 'document_access_events', 'email_reply_events', 'invitation_metadata', 'kb_gap_events',
    'linkedin_accounts', 'linkedin_action_log', 'linkedin_messages', 'linkedin_profile_connections',
    'linkedin_threads', 'package_code_attempts', 'provider_event_log', 'reply_drafts', 'style_guidelines_backup',
    'crm_opt_out_addresses', 'crm_opt_out_notes'
  ] LOOP
    PERFORM pg_temp.is(EXISTS (SELECT 1 FROM pg_constraint WHERE conname = t || '_organization_id_fkey'
                                 AND conrelid = ('public.' || t)::regclass AND confrelid = 'public.organization'::regclass
                                 AND confdeltype = 'c' AND convalidated), t || ' cascades from organization, validated');
  END LOOP;
  PERFORM pg_temp.is(to_regclass('public.idx_kb_gap_events_organization_id') IS NOT NULL
                     AND to_regclass('public.idx_style_guidelines_backup_organization_id') IS NOT NULL
                     AND to_regclass('public.idx_crm_opt_out_notes_organization_id') IS NOT NULL, 'the three indexes');
END;
$$;

-- 2. The kept tables have no key to organization (W2's keep list), and the suppression list still only SET NULL
DO $$
DECLARE t TEXT;
BEGIN
  FOREACH t IN ARRAY ARRAY['workspace_deletions', 'billing_week_snapshot', 'usage', 'usage_summary',
                           'usage_analytics_projection_contributions', 'usage_analytics_projection_rollups', 'token_usage'] LOOP
    PERFORM pg_temp.is(to_regclass('public.' || t) IS NULL OR NOT EXISTS (
      SELECT 1 FROM pg_constraint WHERE conrelid = ('public.' || t)::regclass AND contype = 'f'
        AND confrelid = 'public.organization'::regclass), t || ' kept: no key to organization');
  END LOOP;
  PERFORM pg_temp.is(NOT EXISTS (SELECT 1 FROM pg_constraint WHERE conrelid = 'public.outreach_email_suppressions'::regclass
                                   AND confrelid = 'public.organization'::regclass AND confdeltype <> 'n'),
                     'outreach_email_suppressions still SET NULL');
END;
$$;

-- 3. A workspace delete takes its rows and leaves another workspace's
INSERT INTO public.organization (id, name) VALUES ('org_c567_a', 'Cascade A'), ('org_c567_b', 'Cascade B');
DO $$
DECLARE o TEXT; acc UUID;
BEGIN
  FOREACH o IN ARRAY ARRAY['org_c567_a', 'org_c567_b'] LOOP
    INSERT INTO public.invitation_metadata (invitation_id, organization_id, email_address) VALUES ('inv_' || o, o, o || '@example.test');
    INSERT INTO public.package_code_attempts (organization_id, code_tried, reason) VALUES (o, 'CODE', 'inactive');
    INSERT INTO public.provider_event_log (organization_id, channel, event_type, dedup_key) VALUES (o, 'LINKEDIN', 'message_received', 'd_' || o);
    INSERT INTO public.style_guidelines_backup (organization_id) VALUES (o);
    INSERT INTO public.linkedin_accounts (organization_id, user_id, unipile_account_id) VALUES (o, 'user_' || o, 'u_' || o) RETURNING id INTO acc;
    INSERT INTO public.linkedin_threads (organization_id, owner_user_id, unipile_account_id, unipile_chat_id, linkedin_account_id)
    VALUES (o, 'user_' || o, 'u_' || o, 'chat_' || o, acc);
  END LOOP;
END;
$$;

DELETE FROM public.organization WHERE id = 'org_c567_a';

DO $$
DECLARE t TEXT; n_a BIGINT; n_b BIGINT;
BEGIN
  FOREACH t IN ARRAY ARRAY['invitation_metadata', 'package_code_attempts', 'provider_event_log', 'style_guidelines_backup',
                           'linkedin_accounts', 'linkedin_threads'] LOOP
    EXECUTE format('SELECT count(*) FILTER (WHERE organization_id = %L), count(*) FILTER (WHERE organization_id = %L) FROM public.%I',
                   'org_c567_a', 'org_c567_b', t) INTO n_a, n_b;
    PERFORM pg_temp.is(n_a = 0, t || ': the deleted workspace''s rows are gone');
    PERFORM pg_temp.is(n_b = 1, t || ': the other workspace''s row stays');
  END LOOP;
END;
$$;

-- 4. A new row naming no workspace is refused with 23503; a NULL workspace (nullable columns) is still allowed
DO $$
BEGIN
  BEGIN
    INSERT INTO public.invitation_metadata (invitation_id, organization_id, email_address) VALUES ('inv_none', 'org_c567_none', 'x@example.test');
    RAISE EXCEPTION 'failed: a row naming no workspace was written';
  EXCEPTION WHEN foreign_key_violation THEN NULL;
  END;
END;
$$;
INSERT INTO public.provider_event_log (organization_id, channel, event_type, dedup_key) VALUES (NULL, 'LINKEDIN', 'message_received', 'd_null');
SELECT pg_temp.is((SELECT count(*) FROM public.provider_event_log WHERE dedup_key = 'd_null') = 1, 'a row with no workspace is still allowed');

ROLLBACK;
\echo '567 workspace delete cascades: passed'
