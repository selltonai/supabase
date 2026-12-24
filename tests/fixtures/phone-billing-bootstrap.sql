-- 569's contract: what stage has and payment-lock-bootstrap does not (organization.created_at, "user",
-- user_organizations, billing_customers.failed_at), and one phone workspace paused before 569, which must get a baseline row and no email.
ALTER TABLE public.organization ADD COLUMN IF NOT EXISTS created_at timestamptz DEFAULT now();
ALTER TABLE public.billing_customers ADD COLUMN IF NOT EXISTS failed_at timestamptz;  -- release_1.1.0 238
CREATE TABLE IF NOT EXISTS public."user" (id text PRIMARY KEY, created_at timestamptz DEFAULT now(), email text);
CREATE TABLE IF NOT EXISTS public.user_organizations (
  user_id text NOT NULL,
  organization_id text NOT NULL,
  role text NOT NULL DEFAULT 'org:member',
  invited_by text,
  joined_at timestamptz DEFAULT now()
);
INSERT INTO public.organization (id, name, signup_source, created_at)
VALUES ('org_569beforexxxxxxxxxxxxxxxA', 'Phone paused before 569', 'mobile', now() - interval '3 days')
ON CONFLICT (id) DO NOTHING;
