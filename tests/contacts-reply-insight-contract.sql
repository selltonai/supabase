\set ON_ERROR_STOP on
-- Run against an isolated PostgreSQL test database containing public.contacts.
BEGIN;
\ir ../migrations/next-release/558_contacts-reply-insight.sql
\ir ../migrations/next-release/558_contacts-reply-insight.sql
DO $$
BEGIN
    IF NOT EXISTS (
        SELECT 1 FROM information_schema.columns
        WHERE table_schema = 'public' AND table_name = 'contacts'
          AND column_name = 'reply_insight' AND data_type = 'jsonb'
          AND is_nullable = 'YES' AND column_default IS NULL
    ) THEN
        RAISE EXCEPTION 'reply_insight must be a nullable JSONB column without a default';
    END IF;
END $$;
\ir ../migrations/next-release/rollback/558_contacts-reply-insight.rollback.sql
DO $$
BEGIN
    IF EXISTS (
        SELECT 1 FROM information_schema.columns
        WHERE table_schema = 'public' AND table_name = 'contacts' AND column_name = 'reply_insight'
    ) THEN
        RAISE EXCEPTION 'the rollback must drop reply_insight';
    END IF;
END $$;
ROLLBACK;
