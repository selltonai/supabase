-- Reverses 465. Drops the Won trigger, the three functions, company_offers and the four customer columns of companies.
-- The customer marks and owned offers written while 465 was live are lost (no other table holds them). The app
-- (W-8) and Modal (M-5) must stop reading them first.
SET LOCAL lock_timeout = '10s';

DROP TRIGGER IF EXISTS trg_crm_deal_won_customer ON public.deals;
DROP FUNCTION IF EXISTS public.crm_deal_won_customer();
DROP FUNCTION IF EXISTS public.crm_mark_customer_from_won_deal(UUID);
DROP FUNCTION IF EXISTS public.set_crm_company_customer(TEXT, UUID, TEXT, BOOLEAN, TEXT);
DROP FUNCTION IF EXISTS public.crm_scope_excludes_customers(TEXT, UUID, UUID[]);

DROP TABLE IF EXISTS public.company_offers;
DROP FUNCTION IF EXISTS public.check_crm_company_offer_scope();

DROP INDEX IF EXISTS public.idx_companies_customers;
ALTER TABLE public.companies DROP CONSTRAINT IF EXISTS companies_customer_source_check;
ALTER TABLE public.companies DROP COLUMN IF EXISTS customer_ended_at;
ALTER TABLE public.companies DROP COLUMN IF EXISTS customer_source;
ALTER TABLE public.companies DROP COLUMN IF EXISTS customer_since;
ALTER TABLE public.companies DROP COLUMN IF EXISTS is_customer;
