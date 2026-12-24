\set ON_ERROR_STOP on
-- Run against an isolated PostgreSQL test database containing public.organization_files.
BEGIN;
\ir ../migrations/next-release/559_organization-files-can-send-to-prospects.sql
\ir ../migrations/next-release/559_organization-files-can-send-to-prospects.sql
DO $$
BEGIN
    IF NOT EXISTS (
        SELECT 1 FROM information_schema.columns
        WHERE table_schema = 'public' AND table_name = 'organization_files'
          AND column_name = 'can_send_to_prospects' AND data_type = 'boolean'
          AND is_nullable = 'NO' AND column_default = 'false'
    ) THEN
        RAISE EXCEPTION 'can_send_to_prospects must be a NOT NULL boolean column with default false';
    END IF;
END $$;
\ir ../migrations/next-release/rollback/559_organization-files-can-send-to-prospects.rollback.sql
DO $$
BEGIN
    IF EXISTS (
        SELECT 1 FROM information_schema.columns
        WHERE table_schema = 'public' AND table_name = 'organization_files' AND column_name = 'can_send_to_prospects'
    ) THEN
        RAISE EXCEPTION 'the rollback must drop can_send_to_prospects';
    END IF;
END $$;
ROLLBACK;
