-- D1-10 (551) contract: the dedup key on engine_actions and the inbound_events table. Runs after
-- tests/fixtures/engine-dedup-inbound-bootstrap.sql, 442, 444 and 551 (applied, rolled back, applied twice).
-- Disposable database only. Every check raises on failure; the rows it writes are rolled back at the end.
BEGIN;

-- 1. engine_actions.dedup_key: one unique key, NULLs never collide, a second delivery is a unique_violation ----------
DO $$
DECLARE n integer;
BEGIN
  SELECT count(*) INTO n FROM pg_index i
   WHERE i.indrelid = 'public.engine_actions'::regclass AND i.indisunique AND i.indnkeyatts = 1
     AND i.indpred IS NULL
     AND i.indkey[0] = (SELECT attnum FROM pg_attribute WHERE attrelid = 'public.engine_actions'::regclass AND attname = 'dedup_key');
  IF n <> 1 THEN RAISE EXCEPTION 'engine_actions has % unique indexes on dedup_key alone, expected 1', n; END IF;
  IF coalesce(col_description('public.engine_actions'::regclass,
       (SELECT attnum FROM pg_attribute WHERE attrelid = 'public.engine_actions'::regclass AND attname = 'dedup_key')), '')
     NOT LIKE '%{kind}:{play}:{person}:{step}:{version}%' THEN
    RAISE EXCEPTION 'engine_actions.dedup_key has no comment naming the universal key';
  END IF;

  INSERT INTO public.engine_actions (organization_id, kind, due_at, dedup_key)
  VALUES ('org_a', 'send_followup', now(), 'send_followup:11111111-1111-1111-1111-111111111111:p1:2:v1');
  BEGIN
    INSERT INTO public.engine_actions (organization_id, kind, due_at, dedup_key)
    VALUES ('org_a', 'send_followup', now(), 'send_followup:11111111-1111-1111-1111-111111111111:p1:2:v1');
    RAISE EXCEPTION 'a second row with the same dedup key was accepted';
  EXCEPTION WHEN unique_violation THEN NULL;
  END;
  -- The key is global, as 442 made it: another workspace cannot reuse it either.
  BEGIN
    INSERT INTO public.engine_actions (organization_id, kind, due_at, dedup_key)
    VALUES ('org_b', 'send_followup', now(), 'send_followup:11111111-1111-1111-1111-111111111111:p1:2:v1');
    RAISE EXCEPTION 'the same dedup key was accepted for another workspace';
  EXCEPTION WHEN unique_violation THEN NULL;
  END;
  INSERT INTO public.engine_actions (organization_id, kind, due_at) VALUES ('org_a', 'brain_poll', now()), ('org_a', 'brain_poll', now());
  SELECT count(*) INTO n FROM public.engine_actions WHERE dedup_key IS NULL;
  IF n <> 2 THEN RAISE EXCEPTION 'rows without a dedup key collided (% kept, expected 2)', n; END IF;
END $$;

-- 2. inbound_events: shape -----------------------------------------------------------------------------------------
DO $$
DECLARE
  n integer;
  missing text;
BEGIN
  IF to_regclass('public.inbound_events') IS NULL THEN RAISE EXCEPTION 'public.inbound_events does not exist'; END IF;
  SELECT count(*) INTO n FROM information_schema.columns WHERE table_schema = 'public' AND table_name = 'inbound_events';
  IF n <> 19 THEN RAISE EXCEPTION 'inbound_events has % columns, expected 19', n; END IF;

  SELECT string_agg(want.col || ' ' || want.typ || ' ' || want.nul, ', ') INTO missing
  FROM (VALUES
    ('id', 'uuid', 'NO'), ('organization_id', 'text', 'YES'), ('source', 'text', 'NO'), ('hook', 'text', 'YES'),
    ('event', 'text', 'YES'), ('net', 'text', 'NO'), ('external_id', 'text', 'YES'), ('account_id', 'text', 'YES'),
    ('dedup_key', 'text', 'YES'), ('status', 'text', 'NO'), ('drop_reason', 'text', 'YES'), ('kind', 'text', 'YES'),
    ('play_id', 'uuid', 'YES'), ('contact_id', 'uuid', 'YES'), ('action_id', 'uuid', 'YES'), ('payload', 'jsonb', 'NO'),
    ('handled_at', 'timestamp with time zone', 'YES'), ('created_at', 'timestamp with time zone', 'NO'),
    ('updated_at', 'timestamp with time zone', 'NO')
  ) AS want(col, typ, nul)
  WHERE NOT EXISTS (SELECT 1 FROM information_schema.columns c
                     WHERE c.table_schema = 'public' AND c.table_name = 'inbound_events'
                       AND c.column_name = want.col AND c.data_type = want.typ AND c.is_nullable = want.nul);
  IF missing IS NOT NULL THEN RAISE EXCEPTION 'inbound_events columns missing or of another type: %', missing; END IF;

  -- Applied twice: one unique key, one trigger, the six indexes once each.
  SELECT count(*) INTO n FROM pg_constraint WHERE conrelid = 'public.inbound_events'::regclass AND contype = 'u';
  IF n <> 1 THEN RAISE EXCEPTION 'inbound_events has % unique constraints, expected 1 (dedup_key)', n; END IF;
  SELECT count(*) INTO n FROM pg_constraint
   WHERE conrelid = 'public.inbound_events'::regclass AND conname = 'inbound_events_dedup_key_key' AND contype = 'u';
  IF n <> 1 THEN RAISE EXCEPTION 'inbound_events_dedup_key_key is missing'; END IF;
  SELECT count(*) INTO n FROM pg_constraint WHERE conrelid = 'public.inbound_events'::regclass AND contype = 'f';
  IF n <> 4 THEN RAISE EXCEPTION 'inbound_events has % foreign keys, expected 4', n; END IF;
  SELECT count(*) INTO n FROM pg_trigger WHERE tgrelid = 'public.inbound_events'::regclass AND NOT tgisinternal;
  IF n <> 1 THEN RAISE EXCEPTION 'inbound_events has % triggers, expected 1 (updated_at)', n; END IF;
  SELECT string_agg(want, ', ') INTO missing FROM unnest(ARRAY[
    'idx_inbound_events_org_status_created', 'idx_inbound_events_dropped_created', 'idx_inbound_events_received_created',
    'idx_inbound_events_action', 'idx_inbound_events_contact', 'idx_inbound_events_play']) AS want
  WHERE NOT EXISTS (SELECT 1 FROM pg_indexes WHERE schemaname = 'public' AND tablename = 'inbound_events' AND indexname = want);
  IF missing IS NOT NULL THEN RAISE EXCEPTION 'inbound_events indexes missing: %', missing; END IF;
  SELECT count(*) INTO n FROM pg_indexes WHERE schemaname = 'public' AND tablename = 'inbound_events';
  IF n <> 8 THEN RAISE EXCEPTION 'inbound_events has % indexes, expected 8 (key, dedup key, six)', n; END IF;
  IF (SELECT indexdef FROM pg_indexes WHERE indexname = 'idx_inbound_events_dropped_created') NOT LIKE '%WHERE (status = ''dropped''::text)%' THEN
    RAISE EXCEPTION 'the prune index is not partial on dropped rows';
  END IF;

  -- Access: the service role only (as 444). RLS on with no policies.
  IF NOT (SELECT relrowsecurity FROM pg_class WHERE oid = 'public.inbound_events'::regclass) THEN
    RAISE EXCEPTION 'RLS is off on inbound_events';
  END IF;
  SELECT count(*) INTO n FROM pg_policies WHERE schemaname = 'public' AND tablename = 'inbound_events';
  IF n <> 0 THEN RAISE EXCEPTION 'inbound_events has % policies, expected none', n; END IF;
  IF has_table_privilege('anon', 'public.inbound_events', 'SELECT')
     OR has_table_privilege('authenticated', 'public.inbound_events', 'SELECT')
     OR has_table_privilege('anon', 'public.inbound_events', 'INSERT')
     OR has_table_privilege('authenticated', 'public.inbound_events', 'INSERT')
     OR has_table_privilege('authenticated', 'public.inbound_events', 'UPDATE')
     OR has_table_privilege('authenticated', 'public.inbound_events', 'DELETE') THEN
    RAISE EXCEPTION 'anon or authenticated holds a privilege on inbound_events';
  END IF;
  IF NOT has_table_privilege('service_role', 'public.inbound_events', 'SELECT')
     OR NOT has_table_privilege('service_role', 'public.inbound_events', 'INSERT')
     OR NOT has_table_privilege('service_role', 'public.inbound_events', 'UPDATE')
     OR NOT has_table_privilege('service_role', 'public.inbound_events', 'DELETE') THEN
    RAISE EXCEPTION 'service_role cannot read and write inbound_events';
  END IF;
  IF obj_description('public.inbound_events'::regclass, 'pg_class') IS NULL THEN
    RAISE EXCEPTION 'inbound_events has no table comment';
  END IF;
END $$;

-- 3. inbound_events: behaviour -------------------------------------------------------------------------------------
DO $$
DECLARE
  v_id uuid;
  v_action uuid;
  v_row public.inbound_events;
  v_before timestamptz;
  n integer;
BEGIN
  -- The row before parsing: only the source and the body are needed; the rest has its defaults.
  INSERT INTO public.inbound_events (organization_id, source, hook, event, external_id, account_id, dedup_key, payload)
  VALUES ('org_a', 'unipile', 'mail', 'mail_received', 'em_1', 'acc_1', 'unipile:mail_received:em_1',
          '{"event": "mail_received", "email_id": "em_1"}')
  RETURNING * INTO v_row;
  IF v_row.status <> 'received' OR v_row.net <> 'webhook' OR v_row.kind IS NOT NULL OR v_row.handled_at IS NOT NULL
     OR v_row.created_at IS NULL OR v_row.updated_at IS NULL THEN
    RAISE EXCEPTION 'a new inbound row does not start received, by webhook, unparsed: %', row_to_json(v_row);
  END IF;
  v_id := v_row.id;

  -- Delivered twice (or found again by the poll): the same key is a unique_violation, so the receiver answers duplicate.
  BEGIN
    INSERT INTO public.inbound_events (organization_id, source, net, dedup_key, payload)
    VALUES ('org_a', 'unipile', 'poll', 'unipile:mail_received:em_1', '{}');
    RAISE EXCEPTION 'the same inbound event was written twice';
  EXCEPTION WHEN unique_violation THEN NULL;
  END;
  -- Rows without a key never collide (a status event that may recur).
  INSERT INTO public.inbound_events (organization_id, source, hook, payload) VALUES ('org_a', 'unipile', 'account', '{}');
  INSERT INTO public.inbound_events (organization_id, source, hook, payload) VALUES ('org_a', 'unipile', 'account', '{}');

  -- The workspace unknown (a callback whose name we can't read): kept, as a dropped row with its reason.
  INSERT INTO public.inbound_events (organization_id, source, hook, status, drop_reason, payload)
  VALUES (NULL, 'unipile', 'connected', 'dropped', 'no_workspace', '{}');

  -- Checks: the status, the net, the source, a dropped row's reason.
  BEGIN
    INSERT INTO public.inbound_events (source, status, payload) VALUES ('unipile', 'ignored', '{}');
    RAISE EXCEPTION 'an unknown status was accepted';
  EXCEPTION WHEN check_violation THEN NULL;
  END;
  BEGIN
    INSERT INTO public.inbound_events (source, net, payload) VALUES ('unipile', 'carrier_pigeon', '{}');
    RAISE EXCEPTION 'an unknown net was accepted';
  EXCEPTION WHEN check_violation THEN NULL;
  END;
  BEGIN
    INSERT INTO public.inbound_events (source, payload) VALUES ('', '{}');
    RAISE EXCEPTION 'an empty source was accepted';
  EXCEPTION WHEN check_violation THEN NULL;
  END;
  BEGIN
    INSERT INTO public.inbound_events (source, status, payload) VALUES ('unipile', 'dropped', '{}');
    RAISE EXCEPTION 'a dropped row without a reason was accepted';
  EXCEPTION WHEN check_violation THEN NULL;
  END;
  BEGIN
    INSERT INTO public.inbound_events (source, status, drop_reason, payload) VALUES ('unipile', 'dropped', '', '{}');
    RAISE EXCEPTION 'a dropped row with an empty reason was accepted';
  EXCEPTION WHEN check_violation THEN NULL;
  END;
  BEGIN
    INSERT INTO public.inbound_events (source, payload) VALUES ('unipile', NULL);
    RAISE EXCEPTION 'an inbound row without its body was accepted';
  EXCEPTION WHEN not_null_violation THEN NULL;
  END;

  -- Parsed and queued: the ledger row it became, the play and the person it matched; updated_at moves.
  INSERT INTO public.engine_actions (organization_id, kind, due_at, dedup_key)
  VALUES ('org_a', 'inbound', now(), 'unipile:mail_received:em_1') RETURNING id INTO v_action;
  -- now() is fixed inside one transaction: start the row an hour back, so the trigger's now() is a move.
  ALTER TABLE public.inbound_events DISABLE TRIGGER inbound_events_updated_at;
  UPDATE public.inbound_events SET updated_at = now() - interval '1 hour' WHERE id = v_id;
  ALTER TABLE public.inbound_events ENABLE TRIGGER inbound_events_updated_at;
  v_before := (SELECT updated_at FROM public.inbound_events WHERE id = v_id);
  UPDATE public.inbound_events
     SET status = 'queued', kind = 'reply', action_id = v_action,
         play_id = '11111111-1111-1111-1111-111111111111', contact_id = 'aaaaaaaa-0000-0000-0000-000000000001'
   WHERE id = v_id;
  IF (SELECT updated_at FROM public.inbound_events WHERE id = v_id) <= v_before THEN
    RAISE EXCEPTION 'updated_at did not move on update';
  END IF;
  -- A row dropped by mistake is found and handled late: the reason stays as history.
  UPDATE public.inbound_events SET status = 'dropped', drop_reason = 'not_our_thread' WHERE id = v_id;
  UPDATE public.inbound_events SET status = 'handled', handled_at = now() WHERE id = v_id;
  IF (SELECT drop_reason FROM public.inbound_events WHERE id = v_id) <> 'not_our_thread' THEN
    RAISE EXCEPTION 'the drop reason was lost when the row was handled late';
  END IF;

  -- The ledger row pruned, the play and the person deleted: the inbound row stays, its links emptied.
  DELETE FROM public.engine_actions WHERE id = v_action;
  DELETE FROM public.contacts WHERE id = 'aaaaaaaa-0000-0000-0000-000000000001';
  DELETE FROM public.campaigns WHERE id = '11111111-1111-1111-1111-111111111111';
  SELECT * INTO v_row FROM public.inbound_events WHERE id = v_id;
  IF NOT FOUND OR v_row.action_id IS NOT NULL OR v_row.contact_id IS NOT NULL OR v_row.play_id IS NOT NULL THEN
    RAISE EXCEPTION 'deleting the ledger row, person or play did not leave the inbound row with empty links';
  END IF;

  -- The 30-day prune of dropped rows (the engine's delete) reaches only dropped rows past 30 days.
  INSERT INTO public.inbound_events (organization_id, source, status, drop_reason, payload, created_at) VALUES
    ('org_a', 'unipile', 'dropped', 'not_our_thread', '{}', now() - interval '31 days'),
    ('org_a', 'unipile', 'dropped', 'not_our_thread', '{}', now() - interval '29 days'),
    ('org_a', 'unipile', 'handled', NULL, '{}', now() - interval '90 days');
  DELETE FROM public.inbound_events WHERE status = 'dropped' AND created_at < now() - interval '30 days';
  GET DIAGNOSTICS n = ROW_COUNT;
  IF n <> 1 THEN RAISE EXCEPTION 'the 30-day prune removed % rows, expected 1', n; END IF;

  -- A workspace deleted takes its inbound rows with it.
  INSERT INTO public.inbound_events (organization_id, source, payload) VALUES ('org_gone', 'unipile', '{}');
  DELETE FROM public.organization WHERE id = 'org_gone';
  SELECT count(*) INTO n FROM public.inbound_events WHERE organization_id = 'org_gone';
  IF n <> 0 THEN RAISE EXCEPTION 'a deleted workspace left % inbound rows', n; END IF;
END $$;

ROLLBACK;
\echo 'D1-10 dedup and inbound contract: all checks passed'
