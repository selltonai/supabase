-- D1-13 contract bootstrap (552): public.tasks as it stands on stage and production, from the schema files:
-- full_schema.sql's table, constraints, grants and triggers, plus assigned_to_user_id and its sync trigger (246),
-- priority_rank's trigger (185) and deal_id (352). Neighbouring tables are keys only. Old-product rows are written
-- before 552, and a snapshot of everything 552 must not change is kept in schema d1_13. Disposable database only.
DO $$ BEGIN
  IF NOT EXISTS (SELECT 1 FROM pg_roles WHERE rolname = 'service_role') THEN CREATE ROLE service_role BYPASSRLS; END IF;
  IF NOT EXISTS (SELECT 1 FROM pg_roles WHERE rolname = 'anon') THEN CREATE ROLE anon; END IF;
  IF NOT EXISTS (SELECT 1 FROM pg_roles WHERE rolname = 'authenticated') THEN CREATE ROLE authenticated; END IF;
END $$;
GRANT USAGE ON SCHEMA public TO anon, authenticated, service_role;

CREATE TABLE public.organization (id text PRIMARY KEY);
INSERT INTO public.organization VALUES ('org_a'), ('org_b');
CREATE TABLE public."user" (id text PRIMARY KEY);
INSERT INTO public."user" VALUES ('owner'), ('rep'), ('other');
CREATE TABLE public.campaigns (id uuid PRIMARY KEY, organization_id text);
INSERT INTO public.campaigns VALUES ('11111111-1111-1111-1111-111111111111', 'org_a');
CREATE TABLE public.contacts (id uuid PRIMARY KEY, organization_id text);
INSERT INTO public.contacts VALUES ('aaaaaaaa-0000-0000-0000-000000000001', 'org_a');
CREATE TABLE public.companies (id uuid PRIMARY KEY, organization_id text);
CREATE TABLE public.deals (id uuid PRIMARY KEY, organization_id text);

-- The production enums (task_status with 'failed' and 'in_review'; task_type with every value added up to 417).
CREATE TYPE public.task_status AS ENUM ('pending', 'in_progress', 'completed', 'cancelled', 'scheduled', 'failed', 'in_review');
CREATE TYPE public.task_type AS ENUM ('review_draft', 'meeting', 'company_verification', 'email_generation_processing',
  'review_reply', 'nurture_reminder', 'linkedin_connect', 'manual_outreach', 'call', 'company_signal', 'add_contact', 'crm_task');

-- full_schema.sql, as is.
CREATE TABLE IF NOT EXISTS "public"."tasks" (
    "id" "uuid" DEFAULT "gen_random_uuid"() NOT NULL,
    "organization_id" "text" NOT NULL,
    "created_by_user_id" "text",
    "title" "text" NOT NULL,
    "description" "text",
    "status" "public"."task_status" DEFAULT 'pending'::"public"."task_status",
    "priority" "text",
    "contact_id" "uuid",
    "campaign_id" "uuid",
    "pre_generated_copy" "text",
    "due_date" timestamp with time zone,
    "completed_at" timestamp with time zone,
    "completed_by_user_id" "text",
    "metadata" "jsonb" DEFAULT '{}'::"jsonb",
    "created_at" timestamp with time zone DEFAULT "now"(),
    "updated_at" timestamp with time zone DEFAULT "now"(),
    "task_type" "public"."task_type",
    "company_id" "uuid",
    "reasoning_note" "text",
    "thread_id" "text",
    "email_id" "text",
    "sent_at" timestamp with time zone,
    "scheduled" boolean DEFAULT false NOT NULL,
    "subject" "text",
    "body" "text",
    "generation_log" "jsonb" DEFAULT '{}'::"jsonb",
    "priority_rank" integer DEFAULT 3 NOT NULL,
    "send_status" "text" DEFAULT 'not_sent'::"text",
    "send_error_message" "text",
    "conversation_summary" "jsonb" DEFAULT '{}'::"jsonb",
    "conversation_summary_text" "text",
    "feedback" "text",
    CONSTRAINT "tasks_feedback_check" CHECK ((("feedback" IS NULL) OR ("feedback" = ANY (ARRAY['liked'::"text", 'disliked'::"text"])))),
    CONSTRAINT "tasks_priority_check" CHECK ((("priority" IS NULL) OR ("priority" = ANY (ARRAY['low'::"text", 'normal'::"text", 'high'::"text", 'urgent'::"text"])))),
    CONSTRAINT "tasks_send_status_check" CHECK ((("send_status" IS NULL) OR ("send_status" = ANY (ARRAY['not_sent'::"text", 'sending'::"text", 'sent_success'::"text", 'sent_failed'::"text"])))),
    CONSTRAINT "tasks_valid_type_refs" CHECK (
CASE
    WHEN ("task_type" = 'review_draft'::"public"."task_type") THEN ("campaign_id" IS NOT NULL)
    WHEN ("task_type" = 'meeting'::"public"."task_type") THEN ("contact_id" IS NOT NULL)
    ELSE true
END)
);
ALTER TABLE ONLY "public"."tasks" ADD CONSTRAINT "tasks_pkey" PRIMARY KEY ("id");
ALTER TABLE ONLY "public"."tasks" ADD CONSTRAINT "tasks_campaign_id_fkey" FOREIGN KEY ("campaign_id") REFERENCES "public"."campaigns"("id") ON DELETE SET NULL;
ALTER TABLE ONLY "public"."tasks" ADD CONSTRAINT "tasks_company_id_fkey" FOREIGN KEY ("company_id") REFERENCES "public"."companies"("id") ON DELETE SET NULL;
ALTER TABLE ONLY "public"."tasks" ADD CONSTRAINT "tasks_contact_id_fkey" FOREIGN KEY ("contact_id") REFERENCES "public"."contacts"("id") ON DELETE SET NULL;
ALTER TABLE ONLY "public"."tasks" ADD CONSTRAINT "tasks_organization_id_fkey" FOREIGN KEY ("organization_id") REFERENCES "public"."organization"("id") ON DELETE CASCADE;
-- 246 and 352.
ALTER TABLE public.tasks ADD COLUMN IF NOT EXISTS assigned_to_user_id TEXT REFERENCES "user"(id) ON DELETE SET NULL;
ALTER TABLE public.tasks ADD COLUMN IF NOT EXISTS deal_id UUID;
ALTER TABLE public.tasks ADD CONSTRAINT tasks_deal_id_fkey FOREIGN KEY (deal_id) REFERENCES public.deals(id) ON DELETE SET NULL;

-- A few of production's indexes, the ones the engine's reads lean on.
CREATE INDEX idx_tasks_org_status ON public.tasks USING btree (organization_id, status);
CREATE INDEX idx_tasks_org_due_date ON public.tasks USING btree (organization_id, due_date) WHERE (due_date IS NOT NULL);
CREATE INDEX idx_tasks_org_status_priority_created ON public.tasks USING btree (organization_id, status, priority_rank, created_at DESC);
CREATE INDEX idx_tasks_assigned_to_user_id ON public.tasks USING btree (assigned_to_user_id);

-- The triggers (release_1.0.0, 185, 246).
CREATE OR REPLACE FUNCTION public.update_updated_at_column() RETURNS trigger LANGUAGE plpgsql AS $$
BEGIN NEW.updated_at = now(); RETURN NEW; END; $$;
CREATE OR REPLACE FUNCTION public.set_task_priority_rank() RETURNS trigger LANGUAGE plpgsql AS $$
BEGIN
  NEW.priority_rank := CASE NEW.priority WHEN 'urgent' THEN 1 WHEN 'high' THEN 2 WHEN 'normal' THEN 3 WHEN 'low' THEN 4 ELSE 3 END;
  RETURN NEW;
END; $$;
CREATE OR REPLACE FUNCTION public.sync_tasks_assigned_to_user_id() RETURNS trigger LANGUAGE plpgsql AS $$
BEGIN IF NEW.assigned_to_user_id IS NULL THEN NEW.assigned_to_user_id = NEW.created_by_user_id; END IF; RETURN NEW; END; $$;
CREATE TRIGGER update_tasks_updated_at BEFORE UPDATE ON public.tasks FOR EACH ROW EXECUTE FUNCTION public.update_updated_at_column();
CREATE TRIGGER trigger_set_task_priority_rank BEFORE INSERT OR UPDATE OF priority ON public.tasks FOR EACH ROW EXECUTE FUNCTION public.set_task_priority_rank();
CREATE TRIGGER sync_tasks_assigned_to_user_id_trigger BEFORE INSERT OR UPDATE ON public.tasks FOR EACH ROW EXECUTE FUNCTION public.sync_tasks_assigned_to_user_id();

-- full_schema.sql's grants and RLS.
GRANT ALL ON TABLE public.tasks TO anon, authenticated, service_role;
ALTER TABLE public.tasks ENABLE ROW LEVEL SECURITY;

-- Old-product rows, written the way the web and Modal write them today.
INSERT INTO public.tasks (organization_id, created_by_user_id, title, task_type, campaign_id, contact_id, subject, body, priority)
VALUES ('org_a', 'rep', 'Review email draft for Ana', 'review_draft', '11111111-1111-1111-1111-111111111111',
        'aaaaaaaa-0000-0000-0000-000000000001', 'Hello', 'Body', NULL);
INSERT INTO public.tasks (organization_id, created_by_user_id, title, task_type, contact_id, due_date, priority, metadata)
VALUES ('org_a', 'owner', 'Meet Ana', 'meeting', 'aaaaaaaa-0000-0000-0000-000000000001', now() + interval '1 day', 'high',
        '{"snoozed_at": "2026-12-01T10:00:00Z"}');
INSERT INTO public.tasks (organization_id, title, task_type, status) VALUES ('org_b', 'Verify company', 'company_verification', 'completed');

-- The snapshot 552 is checked against: storage, every column, constraint, trigger, index and grant as they were.
CREATE SCHEMA d1_13;
CREATE TABLE d1_13.storage AS SELECT relfilenode FROM pg_class WHERE oid = 'public.tasks'::regclass;
CREATE TABLE d1_13.columns AS
  SELECT column_name::text, ordinal_position::int, data_type::text, column_default::text, is_nullable::text
    FROM information_schema.columns WHERE table_schema = 'public' AND table_name = 'tasks';
CREATE TABLE d1_13.constraints AS
  SELECT conname::text, pg_get_constraintdef(oid) AS def, convalidated FROM pg_constraint WHERE conrelid = 'public.tasks'::regclass;
CREATE TABLE d1_13.triggers AS
  SELECT tgname::text, pg_get_triggerdef(oid) AS def, tgenabled FROM pg_trigger WHERE tgrelid = 'public.tasks'::regclass AND NOT tgisinternal;
CREATE TABLE d1_13.indexes AS SELECT indexname::text, indexdef FROM pg_indexes WHERE schemaname = 'public' AND tablename = 'tasks';
CREATE TABLE d1_13.grants AS
  SELECT grantee::text, privilege_type::text FROM information_schema.role_table_grants
   WHERE table_schema = 'public' AND table_name = 'tasks';
CREATE TABLE d1_13.rows AS SELECT * FROM public.tasks;
