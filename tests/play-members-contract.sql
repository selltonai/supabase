-- D1-8: migration 534's contract (play_members and the play_members_json view). Run by
-- tests/run-play-members-contract.sh on a disposable database, after 442, 443, 444 and 534 twice (idempotency).
-- Lane E (E-M2) builds against what this file holds: the columns, the keys, the view's shape, the grants.

-- ---- 1. Shape: the columns lane E reads and writes, in order, with their types ------------------------------
DO $$
DECLARE got text; want text;
BEGIN
  SELECT string_agg(column_name || ' ' || data_type || ' ' || is_nullable, ', ' ORDER BY ordinal_position) INTO got
    FROM information_schema.columns WHERE table_schema = 'public' AND table_name = 'play_members';
  want := 'id uuid NO, organization_id text NO, play_id uuid NO, company_id text NO, person_id text NO, '
       || 'member_key text NO, state text NO, list_order bigint NO, step integer NO, waiting_for text YES, '
       || 'written_at timestamp with time zone YES, replied_at timestamp with time zone YES, stop_reason text YES, '
       || 'stopped_at timestamp with time zone YES, wave integer NO, moved_from_play_id uuid YES, said_no boolean NO, '
       || 'created_at timestamp with time zone NO, updated_at timestamp with time zone NO';
  IF got IS DISTINCT FROM want THEN RAISE EXCEPTION 'play_members columns: % (want %)', got, want; END IF;

  SELECT string_agg(column_name || ' ' || data_type, ', ' ORDER BY ordinal_position) INTO got
    FROM information_schema.columns WHERE table_schema = 'public' AND table_name = 'play_members_json';
  want := 'play_id uuid, organization_id text, company_ids jsonb, approved_company_ids jsonb, contact_ids jsonb, '
       || 'approved_contact_ids jsonb, stopped jsonb, moved_in jsonb';
  IF got IS DISTINCT FROM want THEN RAISE EXCEPTION 'play_members_json columns: % (want %)', got, want; END IF;

  SELECT string_agg(indexname, ', ' ORDER BY indexname) INTO got
    FROM pg_indexes WHERE schemaname = 'public' AND tablename = 'play_members';
  want := 'idx_play_members_org_company, idx_play_members_org_person, idx_play_members_org_play, '
       || 'play_members_pkey, play_members_play_member_key';
  IF got IS DISTINCT FROM want THEN RAISE EXCEPTION 'play_members indexes: % (want %)', got, want; END IF;
END $$;

-- ---- 2. Access: the service role only; the view runs with the caller's rights ------------------------------
DO $$
DECLARE p text;
BEGIN
  FOREACH p IN ARRAY ARRAY['SELECT', 'INSERT', 'UPDATE', 'DELETE'] LOOP
    IF has_table_privilege('anon', 'public.play_members', p) OR has_table_privilege('authenticated', 'public.play_members', p) THEN
      RAISE EXCEPTION 'anon/authenticated have % on play_members', p;
    END IF;
    IF NOT has_table_privilege('service_role', 'public.play_members', p) THEN
      RAISE EXCEPTION 'service_role lacks % on play_members', p;
    END IF;
  END LOOP;
  IF has_table_privilege('anon', 'public.play_members_json', 'SELECT')
     OR has_table_privilege('authenticated', 'public.play_members_json', 'SELECT') THEN
    RAISE EXCEPTION 'anon/authenticated can read play_members_json';
  END IF;
  IF NOT has_table_privilege('service_role', 'public.play_members_json', 'SELECT') THEN
    RAISE EXCEPTION 'service_role cannot read play_members_json';
  END IF;
  IF has_sequence_privilege('anon', 'public.play_members_list_order_seq', 'USAGE')
     OR has_sequence_privilege('authenticated', 'public.play_members_list_order_seq', 'USAGE')
     OR NOT has_sequence_privilege('service_role', 'public.play_members_list_order_seq', 'USAGE') THEN
    RAISE EXCEPTION 'play_members_list_order_seq grants are wrong';
  END IF;
  IF NOT (SELECT relrowsecurity FROM pg_class WHERE oid = 'public.play_members'::regclass) THEN
    RAISE EXCEPTION 'RLS is off on play_members';
  END IF;
  IF EXISTS (SELECT 1 FROM pg_policies WHERE schemaname = 'public' AND tablename = 'play_members') THEN
    RAISE EXCEPTION 'a policy exists on play_members; it is service-role only';
  END IF;
  IF NOT coalesce((SELECT 'security_invoker=true' = ANY (reloptions) FROM pg_class
                    WHERE oid = 'public.play_members_json'::regclass), false) THEN
    RAISE EXCEPTION 'play_members_json is not security_invoker';
  END IF;
  IF (SELECT count(*) FROM pg_trigger WHERE tgrelid = 'public.play_members'::regclass AND NOT tgisinternal) <> 1 THEN
    RAISE EXCEPTION 'expected exactly one trigger on play_members after two applies';
  END IF;
END $$;

-- ---- 3. Rows: keys, defaults, checks, the trigger, the view against the JSON it stands in for --------------
DO $$
DECLARE
  old_play uuid := '00000000-0000-0000-0000-0000000000a0';
  play uuid := '00000000-0000-0000-0000-0000000000a1';
  other uuid := '00000000-0000-0000-0000-0000000000a2';
  empty_play uuid := '00000000-0000-0000-0000-0000000000a3';
  r record; v record; m jsonb; k text;
BEGIN
  INSERT INTO public.campaigns (id, organization_id, name, lead_source, metadata) VALUES
    (old_play, 'org_a', 'Old play', 'mobile', '{}'::jsonb),
    (other, 'org_a', 'Other play', 'mobile', '{}'::jsonb),
    (empty_play, 'org_a', 'Empty play', 'mobile', jsonb_build_object('mobile', jsonb_build_object('company_ids', '[]'::jsonb))),
    (play, 'org_a', 'A play', 'mobile', jsonb_build_object('mobile', jsonb_build_object(
      'company_ids', '["b-c2", "b-c1", "b-c3"]'::jsonb,
      'approved_company_ids', '["b-c2", "b-c1"]'::jsonb,
      'contact_ids', '["b-p2", "b-p1", "b-p3"]'::jsonb,
      'approved_contact_ids', '["b-p2", "b-p1"]'::jsonb,
      'stopped', '{"b-p1": "bounced"}'::jsonb,
      'moved_in', jsonb_build_object('b-p2', old_play::text))));

  -- A company's own row: defaults.
  INSERT INTO public.play_members (organization_id, play_id, company_id, state) VALUES ('org_a', play, 'b-c2', 'kept')
  RETURNING * INTO r;
  IF r.id IS NULL OR r.person_id <> '' OR r.member_key <> 'c:b-c2' OR r.step <> 0 OR r.wave <> 0 OR r.said_no
     OR r.list_order IS NULL OR r.waiting_for IS NOT NULL OR r.created_at IS NULL OR r.updated_at IS NULL THEN
    RAISE EXCEPTION 'bad defaults: %', row_to_json(r);
  END IF;
  INSERT INTO public.play_members (organization_id, play_id, company_id) VALUES ('org_a', play, 'b-c1') RETURNING * INTO r;
  IF r.state <> 'shown' THEN RAISE EXCEPTION 'the default state is not shown: %', r.state; END IF;
  -- Kept by its upsert (PostgREST's on_conflict=play_id,member_key).
  INSERT INTO public.play_members (organization_id, play_id, company_id, state) VALUES ('org_a', play, 'b-c1', 'kept')
  ON CONFLICT (play_id, member_key) DO UPDATE SET state = EXCLUDED.state;
  INSERT INTO public.play_members (organization_id, play_id, company_id) VALUES ('org_a', play, 'b-c3');
  INSERT INTO public.play_members (organization_id, play_id, company_id, state, said_no) VALUES ('org_a', play, 'b-c9', 'dropped', true);

  -- People, in the order the play keeps them; one moved in from another play, one stopped.
  INSERT INTO public.play_members (organization_id, play_id, company_id, person_id, state, step, written_at, wave, moved_from_play_id)
  VALUES ('org_a', play, 'b-c2', 'b-p2', 'kept', 1, now(), 0, old_play) RETURNING * INTO r;
  IF r.member_key <> 'p:b-p2' THEN RAISE EXCEPTION 'a person''s member_key: %', r.member_key; END IF;
  INSERT INTO public.play_members (organization_id, play_id, company_id, person_id, state, step, written_at, stop_reason, stopped_at)
  VALUES ('org_a', play, 'b-c1', 'b-p1', 'kept', 1, now(), 'bounced', now());
  INSERT INTO public.play_members (organization_id, play_id, company_id, person_id, waiting_for, wave)
  VALUES ('org_a', play, 'b-c3', 'b-p3', 'email', 1);
  INSERT INTO public.play_members (organization_id, play_id, company_id, person_id, state, said_no)
  VALUES ('org_a', play, 'b-c3', 'b-p9', 'dropped', true);
  -- A person with no company known yet (a call list's, S490).
  INSERT INTO public.play_members (organization_id, play_id, person_id, state) VALUES ('org_a', other, 'b-p1', 'kept');

  -- One row per person and one per company in a play.
  BEGIN
    INSERT INTO public.play_members (organization_id, play_id, company_id, person_id) VALUES ('org_a', play, 'b-c3', 'b-p2');
    RAISE EXCEPTION 'a person twice in one play was accepted';
  EXCEPTION WHEN unique_violation THEN NULL; END;
  BEGIN
    INSERT INTO public.play_members (organization_id, play_id, company_id) VALUES ('org_a', play, 'b-c2');
    RAISE EXCEPTION 'a company twice in one play was accepted';
  EXCEPTION WHEN unique_violation THEN NULL; END;

  -- Checks.
  BEGIN
    INSERT INTO public.play_members (organization_id, play_id) VALUES ('org_a', play);
    RAISE EXCEPTION 'a row with neither a company nor a person was accepted';
  EXCEPTION WHEN check_violation THEN NULL; END;
  BEGIN
    INSERT INTO public.play_members (organization_id, play_id, company_id, state) VALUES ('org_a', play, 'b-x1', 'written');
    RAISE EXCEPTION 'an unknown state was accepted';
  EXCEPTION WHEN check_violation THEN NULL; END;
  BEGIN
    INSERT INTO public.play_members (organization_id, play_id, company_id, step) VALUES ('org_a', play, 'b-x2', -1);
    RAISE EXCEPTION 'a negative step was accepted';
  EXCEPTION WHEN check_violation THEN NULL; END;
  BEGIN
    INSERT INTO public.play_members (organization_id, play_id, company_id, wave) VALUES ('org_a', play, 'b-x3', -1);
    RAISE EXCEPTION 'a negative wave was accepted';
  EXCEPTION WHEN check_violation THEN NULL; END;
  BEGIN
    INSERT INTO public.play_members (organization_id, play_id, company_id, person_id, stopped_at) VALUES ('org_a', play, 'b-c1', 'b-x4', now());
    RAISE EXCEPTION 'a stop time with no reason was accepted';
  EXCEPTION WHEN check_violation THEN NULL; END;
  BEGIN
    INSERT INTO public.play_members (organization_id, play_id, company_id) VALUES ('org_nobody', play, 'b-x5');
    RAISE EXCEPTION 'a row for no organization was accepted';
  EXCEPTION WHEN foreign_key_violation THEN NULL; END;
  BEGIN
    INSERT INTO public.play_members (organization_id, play_id, company_id) VALUES ('org_a', gen_random_uuid(), 'b-x6');
    RAISE EXCEPTION 'a row for no play was accepted';
  EXCEPTION WHEN foreign_key_violation THEN NULL; END;
  BEGIN
    UPDATE public.play_members SET member_key = 'x' WHERE play_id = play AND person_id = 'b-p3';
    RAISE EXCEPTION 'member_key was written';
  EXCEPTION WHEN generated_always THEN NULL; END;

  -- The view is the play's old lists, key for key, as campaigns.metadata.mobile holds them.
  SELECT * INTO v FROM public.play_members_json WHERE play_id = play;
  IF v.play_id IS NULL OR v.organization_id <> 'org_a' THEN RAISE EXCEPTION 'no view row for the play'; END IF;
  m := (SELECT metadata -> 'mobile' FROM public.campaigns WHERE id = play);
  FOREACH k IN ARRAY ARRAY['company_ids', 'approved_company_ids', 'contact_ids', 'approved_contact_ids', 'stopped', 'moved_in'] LOOP
    IF (to_jsonb(v) -> k) IS DISTINCT FROM (m -> k) THEN
      RAISE EXCEPTION 'the view''s % is % (the JSON holds %)', k, to_jsonb(v) -> k, m -> k;
    END IF;
  END LOOP;
  -- A play with no rows has no view row (a dual reader falls back to the JSON); one with no stops or moves gives
  -- empty objects, as the JSON's defaults.
  IF EXISTS (SELECT 1 FROM public.play_members_json WHERE play_id = empty_play) THEN
    RAISE EXCEPTION 'a play with no rows has a view row';
  END IF;
  SELECT * INTO v FROM public.play_members_json WHERE play_id = other;
  IF v.company_ids <> '[]'::jsonb OR v.contact_ids <> '["b-p1"]'::jsonb OR v.stopped <> '{}'::jsonb OR v.moved_in <> '{}'::jsonb THEN
    RAISE EXCEPTION 'the other play''s view row: %', row_to_json(v);
  END IF;

  -- The trigger keeps updated_at.
  UPDATE public.play_members SET updated_at = '2000-01-01' WHERE play_id = play AND person_id = 'b-p3';
  UPDATE public.play_members SET waiting_for = NULL WHERE play_id = play AND person_id = 'b-p3';
  IF (SELECT updated_at FROM public.play_members WHERE play_id = play AND person_id = 'b-p3') <= '2000-01-02' THEN
    RAISE EXCEPTION 'updated_at did not move';
  END IF;

  -- A play moved from may go; the row keeps where they came from. The play's own rows go with it.
  DELETE FROM public.campaigns WHERE id = old_play;
  IF (SELECT moved_from_play_id FROM public.play_members WHERE play_id = play AND person_id = 'b-p2') IS DISTINCT FROM old_play THEN
    RAISE EXCEPTION 'moved_from_play_id was lost with the old play';
  END IF;
  DELETE FROM public.campaigns WHERE id = play;
  IF EXISTS (SELECT 1 FROM public.play_members WHERE play_id = play) THEN RAISE EXCEPTION 'a deleted play''s rows stayed'; END IF;
  DELETE FROM public.organization WHERE id = 'org_a';
  IF EXISTS (SELECT 1 FROM public.play_members WHERE organization_id = 'org_a') THEN
    RAISE EXCEPTION 'a deleted workspace''s rows stayed';
  END IF;
  INSERT INTO public.organization (id, name) VALUES ('org_a', 'A');
END $$;

-- ---- 4. A signed-in user cannot read the rows, through the table or the view --------------------------------
SET ROLE authenticated;
DO $$ BEGIN
  BEGIN
    PERFORM 1 FROM public.play_members LIMIT 1;
    RAISE EXCEPTION 'authenticated read play_members';
  EXCEPTION WHEN insufficient_privilege THEN NULL; END;
  BEGIN
    PERFORM 1 FROM public.play_members_json LIMIT 1;
    RAISE EXCEPTION 'authenticated read play_members_json';
  EXCEPTION WHEN insufficient_privilege THEN NULL; END;
END $$;
RESET ROLE;

SELECT 'play_members contract (534) passed' AS result;
