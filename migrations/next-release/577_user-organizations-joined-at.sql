-- ============================================================
-- Migration: 577_user-organizations-joined-at
-- Date:      2026-12-24
-- Purpose:   569 (phone_billing_address) orders a workspace's admins by user_organizations.joined_at. The column is on the
--            stage database but no migration ever made it, and production does not have it (read 2026-12-24: 42703), so 569
--            would stop the production release. This file makes it, with the type and default stage has.
--            It stands BEFORE 569 in deploy-manifest.txt although its number is higher.
--            The default fills the members of today with one same time, so a member who joins later is never "first".
-- Projects:  selltonai-database/supabase (owner). No code writes the column; the Clerk route leaves it to the default.
-- Contract:  Additive. On a database that has the column this file changes nothing.
-- Rollback:  rollback/577_user-organizations-joined-at.rollback.sql (changes nothing: 569 reads the column).
-- ============================================================

SET LOCAL lock_timeout = '10s';

ALTER TABLE public.user_organizations
  ADD COLUMN IF NOT EXISTS joined_at TIMESTAMPTZ DEFAULT NOW();
