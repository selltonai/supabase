-- 572 (PLAN_300_TEST_FAULTS_2026_12_23.md decision 5): at most one first email draft per person per play, for rows made
-- after the cut-off. Disposable database only. Every insert below is expected to pass unless marked "refused".
\set ON_ERROR_STOP 1

DO $$
DECLARE
  c1 uuid := '00000000-0000-0000-0000-0000000572c1';
  c2 uuid := '00000000-0000-0000-0000-0000000572c2';
  p1 uuid := '00000000-0000-0000-0000-0000000572a1';
  p2 uuid := '00000000-0000-0000-0000-0000000572a2';
  refused boolean;
BEGIN
  IF to_regclass('public.idx_tasks_one_first_email_draft_per_play') IS NULL THEN
    RAISE EXCEPTION '572: index missing';
  END IF;

  -- History: two first drafts of one person in one play made before the cut-off stay (outside the index).
  INSERT INTO public.tasks (organization_id, task_type, status, contact_id, campaign_id, metadata, created_at) VALUES
    ('org_572', 'review_draft', 'completed', p1, c1, '{"email_type":"initial"}', now() - interval '5 days'),
    ('org_572', 'review_draft', 'completed', p1, c1, '{"email_type":"initial"}', now() - interval '5 days');

  -- A first draft made now: allowed (the old ones are outside the index).
  INSERT INTO public.tasks (organization_id, task_type, status, contact_id, campaign_id, metadata)
  VALUES ('org_572', 'review_draft', 'pending', p1, c1, '{"email_type":"initial"}');

  -- A second first draft now, whatever the first one's status: refused.
  refused := false;
  BEGIN
    INSERT INTO public.tasks (organization_id, task_type, status, contact_id, campaign_id, metadata)
    VALUES ('org_572', 'review_draft', 'pending', p1, c1, '{"email_type":"initial"}');
  EXCEPTION WHEN unique_violation THEN refused := true;
  END;
  IF NOT refused THEN RAISE EXCEPTION '572: a second first draft was saved'; END IF;

  -- The first one approved and sent (completed): a new first draft is still refused.
  UPDATE public.tasks SET status = 'completed' WHERE contact_id = p1 AND campaign_id = c1 AND created_at > now() - interval '1 minute';
  refused := false;
  BEGIN
    INSERT INTO public.tasks (organization_id, task_type, status, contact_id, campaign_id, metadata)
    VALUES ('org_572', 'review_draft', 'pending', p1, c1, '{"email_type":"initial"}');
  EXCEPTION WHEN unique_violation THEN refused := true;
  END;
  IF NOT refused THEN RAISE EXCEPTION '572: a first draft beside a completed one was saved'; END IF;

  -- Declined (cancelled) or failed first drafts do not count: the person can be drafted again.
  INSERT INTO public.tasks (organization_id, task_type, status, contact_id, campaign_id, metadata) VALUES
    ('org_572', 'review_draft', 'cancelled', p2, c1, '{"email_type":"initial"}'),
    ('org_572', 'review_draft', 'failed',    p2, c1, '{"email_type":"initial"}'),
    ('org_572', 'review_draft', 'pending',   p2, c1, '{"email_type":"initial"}');

  -- A manual email (new_email), a follow-up and a reply in the same play for the same person: never counted.
  INSERT INTO public.tasks (organization_id, task_type, status, contact_id, campaign_id, metadata) VALUES
    ('org_572', 'review_draft', 'pending', p1, c1, '{"email_type":"new_email"}'),
    ('org_572', 'review_draft', 'pending', p1, c1, '{"email_type":"new_email"}'),
    ('org_572', 'review_draft', 'pending', p1, c1, '{"email_type":"follow_up"}'),
    ('org_572', 'review_draft', 'pending', p1, c1, '{}'),
    ('org_572', 'review_reply', 'pending', p1, c1, '{"email_type":"initial"}');

  -- The same person in another play: allowed. No play or no person: never counted.
  INSERT INTO public.tasks (organization_id, task_type, status, contact_id, campaign_id, metadata) VALUES
    ('org_572', 'review_draft', 'pending', p1, c2, '{"email_type":"initial"}'),
    ('org_572', 'review_draft', 'pending', p1, NULL, '{"email_type":"initial"}'),
    ('org_572', 'review_draft', 'pending', p1, NULL, '{"email_type":"initial"}'),
    ('org_572', 'review_draft', 'pending', NULL, c1, '{"email_type":"initial"}'),
    ('org_572', 'review_draft', 'pending', NULL, c1, '{"email_type":"initial"}');

  -- A sent first draft whose send failed goes back to pending on the same row (gmail-api supabase.js): no clash.
  UPDATE public.tasks SET status = 'completed' WHERE contact_id = p1 AND campaign_id = c2;
  UPDATE public.tasks SET status = 'pending' WHERE contact_id = p1 AND campaign_id = c2;
EXCEPTION WHEN unique_violation THEN
  -- Only reached when an insert marked "allowed" was refused.
  RAISE EXCEPTION '572: an allowed row was refused: %', SQLERRM;
END;
$$;
