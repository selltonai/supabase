-- ============================================================
-- Migration: 567_workspace-delete-cascades-sixteen-tables (stage: next-release/567)
-- Date:      2026-12-18
-- Status:    Lane D1 (GAP-701b; W2's ANSWER of 2026-12-17 13:30, Milka: "all deletes by your migration, a key with
--            ON DELETE CASCADE, not by our route").
-- Purpose:   Sixteen tables carry an organization_id (text, like organization.id) and no key, so a workspace delete
--            left their rows behind. Each gets REFERENCES organization(id) ON DELETE CASCADE:
--              campaign_contacts, document_access_events, email_reply_events, invitation_metadata, kb_gap_events,
--              linkedin_accounts, linkedin_action_log, linkedin_messages, linkedin_profile_connections,
--              linkedin_threads, package_code_attempts, provider_event_log, reply_drafts, style_guidelines_backup,
--              crm_opt_out_addresses, crm_opt_out_notes.
--            Kept (no key on purpose, W2's list): workspace_deletions, billing_week_snapshot, usage, usage_summary,
--            usage_analytics_projection_contributions, usage_analytics_projection_rollups, token_usage; and the
--            billing records of 554.
--            Each key is added NOT VALID and validated where the table has no orphan (a row whose workspace is already
--            gone). Where one has orphans the key stays NOT VALID: it still checks every new row and still cascades on
--            a workspace delete; the orphans stay until someone decides on them (query below). Stage had none on
--            2026-12-18; production is unknown.
--            Three tables had no index that a delete's lookup by organization_id could use (kb_gap_events,
--            style_guidelines_backup, crm_opt_out_notes): one each, so a workspace delete doesn't scan them.
-- Checked:   on stage 2026-12-18, read only: 0 orphans in all sixteen; every key pointing INTO these tables is
--            CASCADE or SET NULL (campaign_sequence_actions -> campaign_contacts cascades, so a workspace's sequence
--            actions go with it); no DELETE trigger on any of them or on organization. The opt-out tables are read
--            only by functions that filter by workspace (crm_take_opt_outs, crm_look_for_opt_outs, the erase and carry
--            functions); their hashes use a per-workspace secret (crm_opt_out_secrets, which already cascades); the
--            global suppression list is outreach_email_suppressions (545), which stays (its key is SET NULL).
-- Behaviour change for writers: a new row naming a workspace that doesn't exist is now refused (23503). The writers
--            name the workspace of a row they just read (provider_event_log from linkedin_accounts; the
--            package-code functions from the caller's own organization), so nothing should hit it. A package code
--            tried for a workspace that isn't in organization would now raise instead of logging the attempt.
-- Projects:  selltonai (W2's account delete route deletes nothing of these by hand: none to remove); backoffice and
--            whatever else deletes an organization now removes these rows too. No contract or API shape change.
-- Orphans:   SELECT count(*) FROM public.<table> x WHERE x.organization_id IS NOT NULL
--              AND NOT EXISTS (SELECT 1 FROM public.organization o WHERE o.id = x.organization_id);
-- Rollback:  rollback/567_workspace-delete-cascades-sixteen-tables.rollback.sql.
-- ============================================================
SET LOCAL lock_timeout = '10s';

DO $$
DECLARE
  t TEXT;
  k TEXT;
  orphans BIGINT;
BEGIN
  FOREACH t IN ARRAY ARRAY[
    'campaign_contacts', 'document_access_events', 'email_reply_events', 'invitation_metadata', 'kb_gap_events',
    'linkedin_accounts', 'linkedin_action_log', 'linkedin_messages', 'linkedin_profile_connections',
    'linkedin_threads', 'package_code_attempts', 'provider_event_log', 'reply_drafts', 'style_guidelines_backup',
    'crm_opt_out_addresses', 'crm_opt_out_notes'
  ] LOOP
    k := t || '_organization_id_fkey';
    IF NOT EXISTS (SELECT 1 FROM pg_constraint WHERE conname = k AND conrelid = format('public.%I', t)::regclass) THEN
      EXECUTE format(
        'ALTER TABLE public.%I ADD CONSTRAINT %I FOREIGN KEY (organization_id) REFERENCES public.organization(id) ON DELETE CASCADE NOT VALID',
        t, k);
    END IF;
    EXECUTE format(
      'SELECT count(*) FROM public.%I x WHERE x.organization_id IS NOT NULL AND NOT EXISTS (SELECT 1 FROM public.organization o WHERE o.id = x.organization_id)',
      t) INTO orphans;
    IF orphans = 0 THEN
      EXECUTE format('ALTER TABLE public.%I VALIDATE CONSTRAINT %I', t, k);
    ELSE
      RAISE NOTICE '567: % has % row(s) whose workspace is gone; % stays NOT VALID', t, orphans, k;
    END IF;
    EXECUTE format(
      'COMMENT ON CONSTRAINT %I ON public.%I IS %L',
      k, t, '567 (GAP-701b): the rows go with their workspace.');
  END LOOP;
END;
$$;

CREATE INDEX IF NOT EXISTS idx_kb_gap_events_organization_id ON public.kb_gap_events (organization_id);
CREATE INDEX IF NOT EXISTS idx_style_guidelines_backup_organization_id ON public.style_guidelines_backup (organization_id);
CREATE INDEX IF NOT EXISTS idx_crm_opt_out_notes_organization_id ON public.crm_opt_out_notes (organization_id);
