\set ON_ERROR_STOP on
-- Run against an isolated PostgreSQL test database containing public.organization.
BEGIN;
\ir ../migrations/next-release/563_email-reply-intake.sql
\ir ../migrations/next-release/563_email-reply-intake.sql

INSERT INTO public.organization (id) VALUES ('org_intake_test') ON CONFLICT DO NOTHING;

DO $$
DECLARE
  v JSONB;
  v_first UUID;
  r public.email_reply_intake;
  n INTEGER;
BEGIN
  -- A new reply is stored.
  v := public.email_reply_intake_put('org_intake_test', 'mid:a@x', 'a@x', 'g1', 'acc1', 't1', 'c1',
                                     '2026-12-17 10:00+00', '{"k": 1}'::jsonb);
  IF NOT (v->>'stored')::boolean THEN RAISE EXCEPTION 'first put must store: %', v; END IF;
  v_first := (v->>'id')::uuid;

  -- The same Message-ID again (another mailbox): a repeat, nothing stored.
  v := public.email_reply_intake_put('org_intake_test', 'mid:a@x', 'a@x', 'g2', 'acc2', 't2', 'c1',
                                     '2026-12-17 10:00+00', '{"k": 2}'::jsonb);
  IF (v->>'stored')::boolean OR NOT (v->>'repeat')::boolean OR (v->>'reopened')::boolean THEN
    RAISE EXCEPTION 'second put must be a repeat: %', v;
  END IF;
  SELECT COUNT(*) INTO n FROM public.email_reply_intake WHERE organization_id = 'org_intake_test';
  IF n <> 1 THEN RAISE EXCEPTION 'one row expected, got %', n; END IF;

  -- A later reply of the same person waits while the older one is open.
  v := public.email_reply_intake_put('org_intake_test', 'mid:b@x', 'b@x', 'g3', 'acc1', 't1', 'c1',
                                     '2026-12-17 10:05+00', '{"k": 3}'::jsonb);
  SELECT * INTO r FROM public.email_reply_intake_claim('w1', 600, 3);
  IF r.id IS DISTINCT FROM v_first OR r.state <> 'reading' OR r.attempts <> 1 THEN
    RAISE EXCEPTION 'the oldest reply must be claimed first';
  END IF;
  SELECT * INTO r FROM public.email_reply_intake_claim('w2', 600, 3);
  IF r.id IS NOT NULL THEN RAISE EXCEPTION 'no second read of the same person while one runs'; END IF;

  -- An expired lease goes back to received; after 3 tries it is failed.
  UPDATE public.email_reply_intake SET lease_until = NOW() - INTERVAL '1 minute' WHERE id = v_first;
  v := public.email_reply_intake_sweep(3);
  IF (v->>'requeued')::int <> 1 THEN RAISE EXCEPTION 'sweep must requeue: %', v; END IF;
  UPDATE public.email_reply_intake SET state = 'reading', attempts = 3, lease_until = NOW() - INTERVAL '1 minute'
   WHERE id = v_first;
  v := public.email_reply_intake_sweep(3);
  IF jsonb_array_length(v->'failed') <> 1 THEN RAISE EXCEPTION 'sweep must fail the row: %', v; END IF;

  -- A failed row is read again when the reply is delivered again.
  v := public.email_reply_intake_put('org_intake_test', 'mid:a@x', 'a@x', 'g1', 'acc1', 't1', 'c1',
                                     '2026-12-17 10:00+00', '{"k": 4}'::jsonb);
  IF NOT (v->>'reopened')::boolean THEN RAISE EXCEPTION 'a failed row must reopen: %', v; END IF;
  SELECT * INTO r FROM public.email_reply_intake WHERE id = v_first;
  IF r.state <> 'received' OR r.attempts <> 0 OR r.payload <> '{"k": 4}'::jsonb THEN
    RAISE EXCEPTION 'reopened row must be received with the new payload';
  END IF;
END $$;

\ir ../migrations/next-release/rollback/563_email-reply-intake.rollback.sql
DO $$
BEGIN
  IF EXISTS (SELECT 1 FROM information_schema.tables WHERE table_schema = 'public' AND table_name = 'email_reply_intake') THEN
    RAISE EXCEPTION 'the rollback must drop email_reply_intake';
  END IF;
END $$;
ROLLBACK;
