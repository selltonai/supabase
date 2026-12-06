-- The note tables of the contact page and the company page (the columns 518 reads), for suites on the core fixture.
CREATE TABLE IF NOT EXISTS public.contact_activities (
  id uuid PRIMARY KEY DEFAULT gen_random_uuid(), organization_id text, contact_id uuid REFERENCES public.contacts(id) ON DELETE CASCADE,
  activity_type text, title text, description text, user_id text, created_at timestamptz DEFAULT now());
CREATE TABLE IF NOT EXISTS public.company_activities (
  id uuid PRIMARY KEY DEFAULT gen_random_uuid(), organization_id text, company_id uuid REFERENCES public.companies(id) ON DELETE CASCADE,
  activity_type text, title text, description text, created_by_user_id text, created_at timestamptz DEFAULT now());
