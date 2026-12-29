-- Reverses 567: the sixteen tables lose their key to organization (a workspace delete leaves their rows again), and
-- the three indexes 567 added go. Rows already deleted by a cascade while 567 held do not come back.
SET LOCAL lock_timeout = '10s';

DO $$
DECLARE t TEXT;
BEGIN
  FOREACH t IN ARRAY ARRAY[
    'campaign_contacts', 'document_access_events', 'email_reply_events', 'invitation_metadata', 'kb_gap_events',
    'linkedin_accounts', 'linkedin_action_log', 'linkedin_messages', 'linkedin_profile_connections',
    'linkedin_threads', 'package_code_attempts', 'provider_event_log', 'reply_drafts', 'style_guidelines_backup',
    'crm_opt_out_addresses', 'crm_opt_out_notes'
  ] LOOP
    EXECUTE format('ALTER TABLE public.%I DROP CONSTRAINT IF EXISTS %I', t, t || '_organization_id_fkey');
  END LOOP;
END;
$$;

DROP INDEX IF EXISTS public.idx_kb_gap_events_organization_id;
DROP INDEX IF EXISTS public.idx_style_guidelines_backup_organization_id;
DROP INDEX IF EXISTS public.idx_crm_opt_out_notes_organization_id;
