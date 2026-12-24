-- campaign_emails as on stage (full_schema.sql): what 553's keep condition reads and what the cascade from contacts deletes.
-- Only the columns the tests use; the three keys and the contact index are stage's.
CREATE TABLE IF NOT EXISTS public.campaign_emails (
  id uuid PRIMARY KEY DEFAULT gen_random_uuid(),
  campaign_id uuid NOT NULL REFERENCES public.campaigns(id) ON DELETE CASCADE,
  contact_id uuid NOT NULL REFERENCES public.contacts(id) ON DELETE CASCADE,
  organization_id text NOT NULL REFERENCES public.organization(id) ON DELETE CASCADE,
  status text,
  subject text,
  sent_at timestamptz,
  metadata jsonb DEFAULT '{}'::jsonb
);
CREATE INDEX IF NOT EXISTS idx_campaign_emails_contact_id ON public.campaign_emails USING btree (contact_id);
