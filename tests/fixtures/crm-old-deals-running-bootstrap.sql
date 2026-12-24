-- Between 513 and 577: the follow-ups of org_old_running already run, as on stage (two of its deals have a time). A
-- disposable database only.
UPDATE public.deals d SET next_nurture_at = NOW() + INTERVAL '3 days'
FROM public.t577_seed s WHERE s.org = 'org_old_running' AND s.n <= 2 AND d.id = s.deal_id;
