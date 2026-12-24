\set ON_ERROR_STOP on

-- 573 (CONTRACT_CRM_DEAL_NOTES_2026_12_23.md section 1): what marks a deal for the reading of its notes, the claim, the save, the
-- failure, the owner's corrections, the step's task, the last CRM contact and the longer texts. Run with
-- tests/run-crm-deal-notes-reading-contract.sh. Everything rolls back.
BEGIN;
SET LOCAL TIME ZONE 'UTC';
INSERT INTO organization (id, name) VALUES ('nr-a', 'A'), ('nr-b', 'B');
INSERT INTO "user" (id, email) VALUES ('nr-u1', 'ada@example.com');
INSERT INTO user_organizations (user_id, organization_id, role) VALUES ('nr-u1', 'nr-a', 'org:admin');
INSERT INTO crm_providers (provider, display_name, is_crm) VALUES ('acme_crm', 'Acme CRM', true) ON CONFLICT (provider) DO NOTHING;

CREATE FUNCTION pg_temp.expect(p_what text, p_got text, p_want text) RETURNS void LANGUAGE plpgsql AS $$
BEGIN IF p_got IS DISTINCT FROM p_want THEN RAISE EXCEPTION '%: got %, want %', p_what, p_got, p_want; END IF; END $$;
CREATE FUNCTION pg_temp.refused(p_what text, p_sql text, p_detail text) RETURNS void LANGUAGE plpgsql AS $$
DECLARE d text := 'not refused';
BEGIN
  BEGIN EXECUTE p_sql; EXCEPTION WHEN OTHERS THEN GET STACKED DIAGNOSTICS d = PG_EXCEPTION_DETAIL; END;
  IF d IS DISTINCT FROM p_detail THEN RAISE EXCEPTION '%: got %, want %', p_what, d, p_detail; END IF;
END $$;
-- soon (within 10 minutes), later (with the next follow-up), read, or none; and it is read after the question
CREATE FUNCTION pg_temp.mark(p_deal uuid) RETURNS text LANGUAGE plpgsql AS $$
DECLARE r deal_note_readings;
BEGIN
  SELECT * INTO r FROM deal_note_readings WHERE deal_id = p_deal;
  UPDATE deal_note_readings SET dirty_at = NULL, read_after = NULL WHERE deal_id = p_deal;
  RETURN CASE WHEN r.deal_id IS NULL THEN 'none' WHEN r.dirty_at IS NULL THEN 'read' WHEN r.read_after IS NULL THEN 'later'
              WHEN r.read_after = now() + interval '10 minutes' THEN 'soon' ELSE 'at ' || r.read_after END;
END $$;
CREATE FUNCTION pg_temp.deal(p_org text, p_company uuid, p_person uuid, p_name text) RETURNS uuid LANGUAGE plpgsql AS $$
DECLARE v uuid;
BEGIN
  INSERT INTO company_contacts (organization_id, company_id, contact_id) SELECT p_org, p_company, p_person WHERE p_person IS NOT NULL ON CONFLICT DO NOTHING;
  INSERT INTO deals (organization_id, company_id, primary_contact_id, name, pipeline_id, source_kind)
  VALUES (p_org, p_company, p_person, p_name, ensure_crm_default_pipeline(p_org), 'manual') RETURNING id INTO v;
  RETURN v;
END $$;
CREATE FUNCTION pg_temp.line(p_key text, p_kind text, p_text text, p_source_kind text, p_source uuid, p_more jsonb DEFAULT '{}') RETURNS jsonb
LANGUAGE sql AS $$
  SELECT jsonb_build_object('line_key', p_key, 'kind', p_kind, 'text', p_text, 'quote', p_text, 'source_kind', p_source_kind,
                            'source_id', p_source, 'source_at', now(), 'said_by', 'us') || p_more $$;
CREATE FUNCTION pg_temp.lines(p_deal uuid) RETURNS text LANGUAGE sql AS $$
  SELECT COALESCE(string_agg(l.line_key || ':' || l.state || ':' || l.text, ', ' ORDER BY l.line_key), '') FROM deal_note_lines l WHERE l.deal_id = p_deal $$;

DO $$
DECLARE
  co uuid; co2 uuid; ann uuid; bob uuid; cy uuid; d uuid; d2 uuid; shut uuid; n uuid; n2 uuid; note uuid; f uuid; c uuid;
  bad jsonb; act text; seen timestamptz; r jsonb; l deal_note_lines; a deal_activities; t uuid := gen_random_uuid(); x record;
BEGIN
  INSERT INTO companies (organization_id, name) VALUES ('nr-a', 'Quill') RETURNING id INTO co;
  INSERT INTO companies (organization_id, name) VALUES ('nr-a', 'Other') RETURNING id INTO co2;
  INSERT INTO contacts (organization_id, name) VALUES ('nr-a', 'Ann') RETURNING id INTO ann;
  INSERT INTO contacts (organization_id, name) VALUES ('nr-a', 'Bob') RETURNING id INTO bob;
  INSERT INTO contacts (organization_id, name) VALUES ('nr-a', 'Cy') RETURNING id INTO cy;
  INSERT INTO company_contacts (organization_id, company_id, contact_id) VALUES ('nr-a', co, bob), ('nr-a', co2, cy);
  d := pg_temp.deal('nr-a', co, ann, 'Quill deal');
  shut := pg_temp.deal('nr-a', co2, cy, 'Closed deal');
  PERFORM pg_temp.expect('a deal without notes is not marked', pg_temp.mark(d), 'none');

  -- the deal's own notes: new, changed, another title, gone
  a := add_crm_deal_note(d, 'nr-a', 'nr-u1', 'Send the offer');
  note := a.id;
  PERFORM pg_temp.expect('a typed note', pg_temp.mark(d), 'soon');
  UPDATE deal_activities SET title = 'Another title' WHERE id = note;
  PERFORM pg_temp.expect('the same words', pg_temp.mark(d), 'read');
  UPDATE deal_activities SET metadata = metadata || '{"content": "Send the offer on Friday"}' WHERE id = note;
  PERFORM pg_temp.expect('changed words', pg_temp.mark(d), 'soon');
  INSERT INTO deal_activities (deal_id, organization_id, activity_type, title, metadata, created_at)
  VALUES (d, 'nr-a', 'note', 'Old', '{"content": "An imported note"}', now() - interval '40 days') RETURNING id INTO n;
  PERFORM pg_temp.expect('an old note waits for the follow-up', pg_temp.mark(d), 'later');
  UPDATE deal_activities SET metadata = metadata || '{"content": "Somebody wrote it anew"}' WHERE id = n;
  PERFORM pg_temp.expect('an old typed note changed now', pg_temp.mark(d), 'soon');
  UPDATE deal_activities SET metadata = metadata || '{"source": "crm_connect", "content": "Changed there"}' WHERE id = n;
  PERFORM pg_temp.expect('an old CRM note changed', pg_temp.mark(d), 'later');
  DELETE FROM deal_activities WHERE id = n;
  PERFORM pg_temp.expect('an old note deleted', pg_temp.mark(d), 'later');
  INSERT INTO deal_activities (deal_id, organization_id, activity_type, title, metadata) VALUES (d, 'nr-a', 'stage_change', 'Moved', '{}');
  PERFORM pg_temp.expect('no note', pg_temp.mark(d), 'read');
  -- a recent note and an old one in one step: read soon; an old one after a recent one does not put it off
  INSERT INTO deal_activities (deal_id, organization_id, activity_type, title, metadata, created_at)
  VALUES (d, 'nr-a', 'note', 'a', '{"content": "x"}', now()), (d, 'nr-a', 'note', 'b', '{"content": "y"}', now() - interval '9 days');
  INSERT INTO deal_activities (deal_id, organization_id, activity_type, title, metadata, created_at)
  VALUES (d, 'nr-a', 'note', 'c', '{"content": "z"}', now() - interval '9 days');
  PERFORM pg_temp.expect('recent and old', pg_temp.mark(d), 'soon');
  DELETE FROM deal_activities WHERE deal_id = d AND title IN ('a', 'b', 'c');
  PERFORM pg_temp.mark(d);

  -- a CRM activity that is open there is nothing to read until it is done
  INSERT INTO deal_activities (deal_id, organization_id, activity_type, title, metadata)
  VALUES (d, 'nr-a', 'note', 'Open call', '{"content": "Call", "source": "crm_connect", "crm_object": "activity", "kind": "call"}') RETURNING id INTO n;
  PERFORM pg_temp.expect('an open activity', pg_temp.mark(d), 'read');
  UPDATE deal_activities SET metadata = metadata || '{"done": true}' WHERE id = n;
  PERFORM pg_temp.expect('it is done', pg_temp.mark(d), 'soon');
  DELETE FROM deal_activities WHERE id = n;
  PERFORM pg_temp.mark(d);

  -- a person's notes: the main person, then a person who joins and leaves
  INSERT INTO contact_notes (organization_id, contact_id, content) VALUES ('nr-a', ann, 'Likes calls') RETURNING id INTO n;
  PERFORM pg_temp.expect('a note of the main person', pg_temp.mark(d), 'soon');
  UPDATE contact_notes SET is_pinned = true WHERE id = n;
  PERFORM pg_temp.expect('pinned only', pg_temp.mark(d), 'read');
  UPDATE contact_notes SET content = 'Likes mail' WHERE id = n;
  PERFORM pg_temp.expect('a changed note of a person', pg_temp.mark(d), 'soon');
  INSERT INTO contact_notes (organization_id, contact_id, content, created_at) VALUES ('nr-a', ann, 'Years ago', now() - interval '400 days') RETURNING id INTO n2;
  PERFORM pg_temp.expect('an old note of a person', pg_temp.mark(d), 'later');
  UPDATE contact_notes SET content = 'Still true' WHERE id = n2;
  PERFORM pg_temp.expect('changed now', pg_temp.mark(d), 'soon');
  DELETE FROM contact_notes WHERE id = n2;
  -- a note typed on another deal of the same person: its copy at the person marks only that deal
  INSERT INTO companies (organization_id, name) VALUES ('nr-a', 'Quill North') RETURNING id INTO f;
  d2 := pg_temp.deal('nr-a', f, ann, 'Second deal');
  PERFORM pg_temp.mark(d), pg_temp.mark(d2);
  a := add_crm_deal_note(d2, 'nr-a', 'nr-u1', 'Of the second deal', ann);
  PERFORM pg_temp.expect('the deal it was typed on', pg_temp.mark(d2), 'soon');
  PERFORM pg_temp.expect('the other deal', pg_temp.mark(d), 'read');
  DELETE FROM contact_notes WHERE id = (a.metadata->>'contact_note_id')::uuid;
  PERFORM pg_temp.expect('its copy deleted', pg_temp.mark(d), 'read');
  DELETE FROM deals WHERE id = d2;
  INSERT INTO contact_notes (organization_id, contact_id, content) VALUES ('nr-a', bob, 'Signs contracts') RETURNING id INTO n2;
  PERFORM pg_temp.expect('a person not on the deal', pg_temp.mark(d), 'read');
  INSERT INTO deal_people (deal_id, organization_id, contact_id, role) VALUES (d, 'nr-a', bob, 'other');
  PERFORM pg_temp.expect('a person with a note joins', pg_temp.mark(d), 'soon');
  UPDATE contact_notes SET content = 'Signs all contracts' WHERE id = n2;
  PERFORM pg_temp.expect('a note of the joined person', pg_temp.mark(d), 'soon');
  DELETE FROM deal_people WHERE deal_id = d AND contact_id = bob;
  PERFORM pg_temp.expect('a person leaves', pg_temp.mark(d), 'soon');
  DELETE FROM contact_notes WHERE id IN (n, n2);
  PERFORM pg_temp.expect('a deleted note of a person', pg_temp.mark(d), 'soon');

  -- a CRM row on the person; another row of that table is none
  INSERT INTO contact_activities (organization_id, contact_id, activity_type, title, description, metadata)
  VALUES ('nr-a', ann, 'note', 'Note', 'words', '{"source": "crm_connect", "crm_object": "note"}') RETURNING id INTO n;
  PERFORM pg_temp.expect('a CRM note of a person', pg_temp.mark(d), 'soon');
  UPDATE contact_activities SET description = 'words' WHERE id = n;
  PERFORM pg_temp.expect('read again there, the same', pg_temp.mark(d), 'read');
  INSERT INTO contact_activities (organization_id, contact_id, activity_type, title, description) VALUES ('nr-a', ann, 'note', 'Note', 'words');
  PERFORM pg_temp.expect('not from a CRM', pg_temp.mark(d), 'read');
  DELETE FROM contact_activities WHERE id = n;
  PERFORM pg_temp.expect('gone there', pg_temp.mark(d), 'soon');

  -- the company's notes
  INSERT INTO company_activities (organization_id, company_id, activity_type, title, description, created_by_user_id)
  VALUES ('nr-a', co, 'note_added', 'Note', 'words', 'nr-u1') RETURNING id INTO n;
  PERFORM pg_temp.expect('a note of the company', pg_temp.mark(d), 'soon');
  INSERT INTO company_activities (organization_id, company_id, activity_type, title, created_by_user_id) VALUES ('nr-a', co, 'contact_added', 'x', 'nr-u1');
  PERFORM pg_temp.expect('no note of the company', pg_temp.mark(d), 'read');
  DELETE FROM company_activities WHERE id = n;
  PERFORM pg_temp.expect('a deleted note of the company', pg_temp.mark(d), 'soon');

  -- files: of the kind notes, once read; another kind is none
  f := gen_random_uuid();
  INSERT INTO deal_files (id, organization_id, deal_id, file_name, mime_type, size_bytes, storage_path, kind)
  VALUES (f, 'nr-a', d, 'call.txt', 'text/plain', 10, 'deal-files/nr-a/' || d || '/' || f, 'notes');
  PERFORM pg_temp.expect('a file that waits', pg_temp.mark(d), 'read');
  PERFORM crm_finish_deal_file_read('nr-a', f, ARRAY['Transcript'], 1, NULL);
  PERFORM pg_temp.expect('a file of notes is read', pg_temp.mark(d), 'soon');
  UPDATE deal_files SET kind = 'proposal' WHERE id = f;
  PERFORM pg_temp.expect('it is no notes', pg_temp.mark(d), 'soon');
  UPDATE deal_files SET read_at = now() + interval '1 second' WHERE id = f;
  PERFORM pg_temp.expect('a proposal', pg_temp.mark(d), 'read');
  UPDATE deal_files SET kind = 'notes' WHERE id = f;
  PERFORM pg_temp.expect('it is notes again', pg_temp.mark(d), 'soon');
  DELETE FROM deal_files WHERE id = f;
  PERFORM pg_temp.expect('a deleted file', pg_temp.mark(d), 'soon');

  -- a closed deal is not marked, and is when it opens again with something to read
  UPDATE deals SET stage = 'WON' WHERE id = shut;
  PERFORM pg_temp.expect('closed', (SELECT (closed_at IS NOT NULL)::text FROM deals WHERE id = shut), 'true');
  INSERT INTO contact_notes (organization_id, contact_id, content, created_at) VALUES ('nr-a', cy, 'Old words', now() - interval '30 days');
  PERFORM pg_temp.expect('a closed deal', pg_temp.mark(shut), 'none');
  UPDATE deals SET stage = 'LEAD', closed_at = NULL WHERE id = shut;
  PERFORM pg_temp.expect('reopened', pg_temp.mark(shut), 'later');

  -- due and claim
  UPDATE deal_note_readings SET dirty_at = now(), read_after = now() - interval '1 minute' WHERE deal_id = d;
  UPDATE deal_note_readings SET dirty_at = now(), read_after = NULL WHERE deal_id = shut;
  PERFORM pg_temp.expect('due', (SELECT string_agg(q.organization_id || q.deal_count, ',') FROM crm_due_note_readings(now(), 10) q
                                  WHERE q.organization_id LIKE 'nr-%'), 'nr-a1');
  PERFORM pg_temp.expect('another workspace claims none', (SELECT count(*)::text FROM crm_claim_note_readings('nr-b', now(), 10)), '0');
  SELECT * INTO x FROM crm_claim_note_readings('nr-a', now(), 10);
  PERFORM pg_temp.expect('claimed', x.deal_id || ' ' || x.dirty_at, d || ' ' || now());
  PERFORM pg_temp.expect('15 minutes on', (SELECT read_after::text FROM deal_note_readings WHERE deal_id = d), (now() + interval '15 minutes')::text);
  PERFORM pg_temp.expect('claimed once', (SELECT count(*)::text FROM crm_claim_note_readings('nr-a', now(), 10)), '0');

  -- save: three lines, one of a source that is gone, one about a person of nobody's
  seen := now();
  r := crm_save_note_reading('nr-a', d, seen, jsonb_build_array(
    pg_temp.line('k1', 'our_step', 'Send the offer', 'deal_note', note, jsonb_build_object('due_on', '2027-01-04', 'channel', 'email', 'about_contact_id', ann)),
    pg_temp.line('k2', 'fact', 'They use Quill', 'deal_note', note, jsonb_build_object('about_contact_id', gen_random_uuid())),
    pg_temp.line('k3', 'internal', 'Our floor', 'deal_note', note),
    pg_temp.line('k9', 'fact', 'Of a deleted note', 'person_note', gen_random_uuid())), '{"model": "m", "sources_read": 1, "sources_left_out": 2}');
  PERFORM pg_temp.expect('saved', r::text, '{"lines": 3, "saved": true, "changed": true}');
  PERFORM pg_temp.expect('the lines', pg_temp.lines(d), 'k1:active:Send the offer, k2:active:They use Quill, k3:active:Our floor');
  PERFORM pg_temp.expect('the reading', (SELECT concat_ws('|', dirty_at IS NULL, read_after IS NULL, model, sources_read, sources_left_out, attempts)
                                          FROM deal_note_readings WHERE deal_id = d), 't|t|m|1|2|0');
  PERFORM pg_temp.expect('nobody of ours', (SELECT count(*)::text FROM deal_note_lines WHERE deal_id = d AND about_contact_id IS NOT NULL), '1');
  -- one that began before is thrown away
  r := crm_save_note_reading('nr-a', d, seen, '[]', '{}');
  PERFORM pg_temp.expect('a late reading', r::text, '{"lines": 3, "saved": false, "changed": false}');
  PERFORM pg_temp.expect('nothing lost', (SELECT count(*)::text FROM deal_note_lines WHERE deal_id = d), '3');
  r := crm_save_note_reading('nr-b', d, seen, '[]', '{}');
  PERFORM pg_temp.expect('another workspace', r->>'saved', 'false');

  -- the owner's hand
  SELECT * INTO l FROM deal_note_lines WHERE deal_id = d AND line_key = 'k1';
  SELECT * INTO l FROM crm_edit_deal_note_line('nr-a', d, l.id, 'nr-u1', 'edit', ' Send the long offer ');
  PERFORM pg_temp.expect('edited', concat_ws('|', l.state, l.text, l.due_on, l.edited_by, l.edited_at IS NOT NULL), 'edited|Send the long offer|2027-01-04|nr-u1|t');
  SELECT * INTO l FROM crm_edit_deal_note_line('nr-a', d, l.id, 'nr-u1', 'edit', NULL, '2027-01-05');
  PERFORM pg_temp.expect('the date only', concat_ws('|', l.state, l.text, l.due_on), 'edited|Send the long offer|2027-01-05');
  SELECT * INTO l FROM crm_edit_deal_note_line('nr-a', d, l.id, 'nr-u1', 'edit', p_clear_due_on => true);
  PERFORM pg_temp.expect('the date taken off', concat_ws('|', l.state, l.text, COALESCE(l.due_on::text, 'none')), 'edited|Send the long offer|none');
  SELECT * INTO l FROM crm_edit_deal_note_line('nr-a', d, l.id, 'nr-u1', 'edit', 'Send the long offer', '2027-01-05', false);
  PERFORM pg_temp.expect('and set again', l.due_on::text, '2027-01-05');
  PERFORM pg_temp.refused('a date and none', format('SELECT crm_edit_deal_note_line(%L, %L, %L, %L, %L, NULL, %L, true)', 'nr-a', d, l.id, 'nr-u1', 'edit', '2027-01-05'), 'input_invalid');
  PERFORM pg_temp.refused('off with another action', format('SELECT crm_edit_deal_note_line(%L, %L, %L, %L, %L, NULL, NULL, true)', 'nr-a', d, l.id, 'nr-u1', 'done'), 'input_invalid');
  SELECT * INTO l FROM crm_edit_deal_note_line('nr-a', d, l.id, 'nr-u1', 'done');
  PERFORM pg_temp.expect('done', l.state, 'done');
  SELECT * INTO l FROM crm_edit_deal_note_line('nr-a', d, l.id, 'nr-u1', 'restore');
  PERFORM pg_temp.expect('restored, the words are the owner''s', l.state, 'edited');
  SELECT * INTO l FROM crm_edit_deal_note_line('nr-a', d, (SELECT id FROM deal_note_lines WHERE deal_id = d AND line_key = 'k3'), 'nr-u1', 'remove');
  PERFORM pg_temp.expect('removed', l.state, 'removed');
  SELECT * INTO l FROM crm_edit_deal_note_line('nr-a', d, l.id, 'nr-u1', 'restore');
  PERFORM pg_temp.expect('restored', l.state, 'active');
  PERFORM crm_edit_deal_note_line('nr-a', d, l.id, 'nr-u1', 'remove');
  PERFORM pg_temp.refused('of another workspace', format('SELECT crm_edit_deal_note_line(%L, %L, %L, %L, %L)', 'nr-b', d, l.id, 'nr-u1', 'done'), 'line_not_found');
  PERFORM pg_temp.refused('an unknown action', format('SELECT crm_edit_deal_note_line(%L, %L, %L, %L, %L)', 'nr-a', d, l.id, 'nr-u1', 'drop'), 'input_invalid');
  PERFORM pg_temp.refused('no text', format('SELECT crm_edit_deal_note_line(%L, %L, %L, %L, %L, %L)', 'nr-a', d, l.id, 'nr-u1', 'edit', '  '), 'input_invalid');
  PERFORM pg_temp.refused('nothing to edit', format('SELECT crm_edit_deal_note_line(%L, %L, %L, %L, %L)', 'nr-a', d, l.id, 'nr-u1', 'edit'), 'input_invalid');
  PERFORM pg_temp.refused('too long', format('SELECT crm_edit_deal_note_line(%L, %L, %L, %L, %L, %L)', 'nr-a', d, l.id, 'nr-u1', 'edit', repeat('x', 401)), 'input_invalid');

  -- the task of a step: the first who asks; put back; not of a removed line
  SELECT * INTO l FROM deal_note_lines WHERE deal_id = d AND line_key = 'k1';
  PERFORM pg_temp.expect('taken', crm_set_note_line_task('nr-a', l.id, t)::text, 'true');
  PERFORM pg_temp.expect('taken once', crm_set_note_line_task('nr-a', l.id, gen_random_uuid())::text, 'false');
  PERFORM pg_temp.expect('another workspace', crm_set_note_line_task('nr-b', l.id, NULL)::text, 'false');
  PERFORM pg_temp.expect('put back', crm_set_note_line_task('nr-a', l.id, NULL)::text, 'true');
  PERFORM pg_temp.expect('taken again', crm_set_note_line_task('nr-a', l.id, t)::text, 'true');
  PERFORM pg_temp.expect('a removed line', crm_set_note_line_task('nr-a', (SELECT id FROM deal_note_lines WHERE deal_id = d AND line_key = 'k3'), t)::text, 'false');

  -- a second reading: the edited line, its task and the removed one stay; an active one that is not found again goes
  UPDATE deal_note_readings SET dirty_at = seen, read_after = now() WHERE deal_id = d;
  r := crm_save_note_reading('nr-a', d, seen, jsonb_build_array(
    pg_temp.line('k1', 'fact', 'Other words', 'deal_note', note), pg_temp.line('k3', 'internal', 'Our floor', 'deal_note', note)), '{}');
  PERFORM pg_temp.expect('what stays', pg_temp.lines(d), 'k1:edited:Send the long offer, k3:removed:Our floor');
  PERFORM pg_temp.expect('its task', (SELECT task_id::text FROM deal_note_lines WHERE deal_id = d AND line_key = 'k1'), t::text);
  PERFORM pg_temp.expect('one line went', r::text, '{"lines": 1, "saved": true, "changed": true}');
  UPDATE deal_note_readings SET dirty_at = seen WHERE deal_id = d;
  r := crm_save_note_reading('nr-a', d, seen, jsonb_build_array(pg_temp.line('k1', 'fact', 'Other words', 'deal_note', note)), '{}');
  PERFORM pg_temp.expect('the same again', r->>'changed', 'false');
  -- a newer note came while it was read: kept, and the deal stays marked
  UPDATE deal_note_readings SET dirty_at = seen + interval '1 second', read_after = now() + interval '10 minutes' WHERE deal_id = d;
  r := crm_save_note_reading('nr-a', d, seen, jsonb_build_array(pg_temp.line('k4', 'fact', 'New', 'deal_note', note)), '{}');
  PERFORM pg_temp.expect('kept', r->>'saved', 'true');
  PERFORM pg_temp.expect('still marked', (SELECT (dirty_at = seen + interval '1 second' AND read_after IS NOT NULL)::text FROM deal_note_readings WHERE deal_id = d), 'true');

  -- a failure
  PERFORM crm_fail_note_reading('nr-a', d, 'model_failed');
  PERFORM pg_temp.expect('an hour', (SELECT concat_ws('|', attempts, error_code, read_after - now()) FROM deal_note_readings WHERE deal_id = d), '1|model_failed|01:00:00');
  UPDATE deal_note_readings SET attempts = 4 WHERE deal_id = d;
  PERFORM crm_fail_note_reading('nr-a', d, 'model_failed');
  PERFORM pg_temp.expect('the next day', (SELECT concat_ws('|', attempts, read_after - now()) FROM deal_note_readings WHERE deal_id = d), '5|1 day');

  -- the source goes: its lines with it, edited ones too, at once; the next save says so
  DELETE FROM deal_activities WHERE id = note;
  PERFORM pg_temp.expect('no word is left', pg_temp.lines(d), '');
  PERFORM pg_temp.expect('a new mark counts from the start', (SELECT attempts::text || lines_gone::text FROM deal_note_readings WHERE deal_id = d), '0true');
  r := crm_save_note_reading('nr-a', d, (SELECT dirty_at FROM deal_note_readings WHERE deal_id = d), '[]', '{}');
  PERFORM pg_temp.expect('gone is changed', r::text, '{"lines": 0, "saved": true, "changed": true}');

  -- what a line may be
  UPDATE deal_note_readings SET dirty_at = seen WHERE deal_id = d;
  note := (add_crm_deal_note(d, 'nr-a', 'nr-u1', 'Words')).id;
  BEGIN
    PERFORM crm_save_note_reading('nr-a', d, now(), jsonb_build_array(pg_temp.line('k', 'fact', repeat('x', 401), 'deal_note', note)), '{}');
    RAISE EXCEPTION 'a long line was kept';
  EXCEPTION WHEN check_violation THEN NULL; END;
  BEGIN
    PERFORM crm_save_note_reading('nr-a', d, now(), jsonb_build_array(pg_temp.line('k', 'fact', 'x', 'deal_note', note, '{"channel": "email"}')), '{}');
    RAISE EXCEPTION 'a fact with a channel was kept';
  EXCEPTION WHEN check_violation THEN NULL; END;
  -- stops_writing: a timing line without a day only; false when the reading says nothing; the owner's words keep it, a date ends it
  FOREACH bad IN ARRAY ARRAY['{"stops_writing": true, "due_on": "2027-01-11"}', '{"stops_writing": true, "kind": "fact"}']::jsonb[] LOOP
    BEGIN
      PERFORM crm_save_note_reading('nr-a', d, now(), jsonb_build_array(pg_temp.line('s1', 'timing', 'Go through Mark', 'deal_note', note, bad)), '{}');
      RAISE EXCEPTION 'a line that cannot stop the writing did';
    EXCEPTION WHEN check_violation THEN NULL; END;
  END LOOP;
  UPDATE deal_note_readings SET dirty_at = seen WHERE deal_id = d;
  PERFORM crm_save_note_reading('nr-a', d, seen, jsonb_build_array(pg_temp.line('s1', 'timing', 'Go through Mark', 'deal_note', note, jsonb_build_object('about_contact_id', ann))), '{}');
  SELECT * INTO l FROM deal_note_lines WHERE deal_id = d AND line_key = 's1';
  PERFORM pg_temp.expect('unsaid is false', l.stops_writing::text, 'false');
  UPDATE deal_note_readings SET dirty_at = seen WHERE deal_id = d;
  r := crm_save_note_reading('nr-a', d, seen, jsonb_build_array(pg_temp.line('s1', 'timing', 'Go through Mark', 'deal_note', note, jsonb_build_object('about_contact_id', ann, 'stops_writing', true))), '{}');
  SELECT * INTO l FROM deal_note_lines WHERE deal_id = d AND line_key = 's1';
  PERFORM pg_temp.expect('said, and seen as a change', concat_ws('|', l.stops_writing, r->>'changed'), 't|true');
  SELECT * INTO l FROM crm_edit_deal_note_line('nr-a', d, l.id, 'nr-u1', 'edit', 'Go through Mark Hale');
  PERFORM pg_temp.expect('kept with other words', concat_ws('|', l.state, l.text, l.stops_writing), 'edited|Go through Mark Hale|t');
  FOREACH act IN ARRAY ARRAY['done', 'restore', 'remove', 'restore'] LOOP
    SELECT * INTO l FROM crm_edit_deal_note_line('nr-a', d, l.id, 'nr-u1', act);
    PERFORM pg_temp.expect('kept after ' || act, l.stops_writing::text, 'true');
  END LOOP;
  SELECT * INTO l FROM crm_edit_deal_note_line('nr-a', d, l.id, 'nr-u1', 'edit', NULL, '2027-01-11');
  PERFORM pg_temp.expect('a date makes it a wait', concat_ws('|', l.due_on, l.stops_writing), '2027-01-11|f');
  SELECT * INTO l FROM crm_edit_deal_note_line('nr-a', d, l.id, 'nr-u1', 'edit', 'Go through Mark');
  PERFORM pg_temp.expect('other words keep the wait', concat_ws('|', l.due_on, l.stops_writing), '2027-01-11|f');
  SELECT * INTO l FROM crm_edit_deal_note_line('nr-a', d, l.id, 'nr-u1', 'edit', NULL, NULL, true);
  PERFORM pg_temp.expect('the date off, a stop again', concat_ws('|', l.due_on, l.stops_writing), 't');
  SELECT * INTO l FROM crm_edit_deal_note_line('nr-a', d, l.id, 'nr-u1', 'edit', NULL, '2027-01-11');
  SELECT * INTO l FROM crm_edit_deal_note_line('nr-a', d, l.id, 'nr-u1', 'edit', NULL, '2027-01-12');
  SELECT * INTO l FROM crm_edit_deal_note_line('nr-a', d, l.id, 'nr-u1', 'edit', NULL, NULL, true);
  PERFORM pg_temp.expect('also after a second date', concat_ws('|', l.due_on, l.stops_writing), 't');
  UPDATE deal_note_lines SET stops_writing = false, stopped_before = false, due_on = '2027-01-11' WHERE id = l.id;
  SELECT * INTO l FROM crm_edit_deal_note_line('nr-a', d, l.id, 'nr-u1', 'edit', NULL, NULL, true);
  PERFORM pg_temp.expect('a wait that never stopped stays none', concat_ws('|', l.due_on, l.stops_writing), 'f');
  DELETE FROM deal_note_lines WHERE id = l.id;
  -- answers_question: a step of ours only, and through the same doors
  UPDATE deal_note_readings SET dirty_at = seen WHERE deal_id = d;
  BEGIN
    PERFORM crm_save_note_reading('nr-a', d, seen, jsonb_build_array(pg_temp.line('q1', 'fact', 'Leo asked about SAP', 'deal_note', note, '{"answers_question": true}')), '{}');
    RAISE EXCEPTION 'a fact answers a question';
  EXCEPTION WHEN check_violation THEN NULL; END;
  PERFORM crm_save_note_reading('nr-a', d, seen, jsonb_build_array(pg_temp.line('q1', 'our_step', 'Get back to Leo about SAP', 'deal_note', note)), '{}');
  PERFORM pg_temp.expect('unsaid is false', (SELECT answers_question::text FROM deal_note_lines WHERE deal_id = d AND line_key = 'q1'), 'false');
  UPDATE deal_note_readings SET dirty_at = seen WHERE deal_id = d;
  r := crm_save_note_reading('nr-a', d, seen, jsonb_build_array(pg_temp.line('q1', 'our_step', 'Get back to Leo about SAP', 'deal_note', note, '{"answers_question": true}')), '{}');
  SELECT * INTO l FROM deal_note_lines WHERE deal_id = d AND line_key = 'q1';
  PERFORM pg_temp.expect('an answer, and seen as a change', concat_ws('|', l.answers_question, l.stops_writing, r->>'changed'), 't|f|true');
  SELECT * INTO l FROM crm_edit_deal_note_line('nr-a', d, l.id, 'nr-u1', 'edit', 'Tell Leo about SAP', '2027-01-11');
  PERFORM pg_temp.expect('kept with other words and a day', concat_ws('|', l.state, l.due_on, l.answers_question), 'edited|2027-01-11|t');
  DELETE FROM deal_note_lines WHERE id = l.id;
  UPDATE deal_note_readings SET dirty_at = seen WHERE deal_id = d;
  PERFORM pg_temp.refused('no mark', format('SELECT crm_save_note_reading(%L, %L, NULL, %L, %L)', 'nr-a', d, '[]', '{}'), 'input_invalid');

  -- 100,000 characters of a typed note, not one more
  a := add_crm_deal_note(d, 'nr-a', 'nr-u1', repeat('w', 100000), ann);
  PERFORM pg_temp.expect('a long note', length(a.metadata->>'content')::text, '100000');
  PERFORM pg_temp.expect('and its copy', (SELECT length(content)::text FROM contact_notes WHERE id = (a.metadata->>'contact_note_id')::uuid), '100000');
  BEGIN
    PERFORM add_crm_deal_note(d, 'nr-a', 'nr-u1', repeat('w', 100001));
    RAISE EXCEPTION 'too long a note was kept';
  EXCEPTION WHEN invalid_parameter_value THEN
    PERFORM pg_temp.expect('the words of the refusal', SQLERRM, 'Deal note must contain between 1 and 100000 characters');
  END;

  -- a note of a CRM: 100,000 characters at its three places, marked, and read again without a mark
  INSERT INTO crm_connections (organization_id, provider, status, auth_type, created_by) VALUES ('nr-a', 'acme_crm', 'active', 'oauth', 'nr-u1') RETURNING id INTO c;
  INSERT INTO crm_external_ids (organization_id, connection_id, object, sellton_id, remote_id)
  VALUES ('nr-a', c, 'deal', d, '1'), ('nr-a', c, 'person', ann, '1'), ('nr-a', c, 'company', co, '1');
  PERFORM pg_temp.mark(d);
  r := jsonb_build_array(jsonb_build_object('key', 'n1', 'names', '["deal:1", "person:1", "company:1"]'::jsonb, 'title', 'Note', 'content', repeat('w', 100100),
    'at', now(), 'deal_id', d, 'contact_id', ann, 'company_id', co));
  PERFORM pg_temp.expect('written', (SELECT written::text FROM crm_sync_timeline('nr-a', c, 'note', r, (SELECT settings FROM crm_connections WHERE id = c))), '3');
  PERFORM pg_temp.expect('the longer cut', (SELECT concat_ws('|', (SELECT max(length(metadata->>'content')) FROM deal_activities WHERE metadata->>'crm_remote_id' = 'n1'),
    (SELECT max(length(description)) FROM contact_activities WHERE metadata->>'crm_remote_id' = 'n1'),
    (SELECT max(length(description)) FROM company_activities WHERE metadata->>'crm_remote_id' = 'n1'))), '100000|100000|100000');
  PERFORM pg_temp.expect('a CRM note marks', pg_temp.mark(d), 'soon');
  PERFORM crm_sync_timeline('nr-a', c, 'note', r, (SELECT settings FROM crm_connections WHERE id = c));
  PERFORM pg_temp.expect('read again there', pg_temp.mark(d), 'read');
  PERFORM crm_sync_timeline('nr-a', c, 'note', jsonb_set(r, '{0,content}', '"Other words"'), (SELECT settings FROM crm_connections WHERE id = c));
  PERFORM pg_temp.expect('other words there', pg_temp.mark(d), 'soon');
  -- an open call shows nothing to read, a done one does
  r := r || jsonb_build_array(jsonb_build_object('key', 'c1', 'names', '["deal:1"]'::jsonb, 'title', 'Call', 'content', 'Asked for a date', 'at', now(),
    'meta', '{"kind": "call"}'::jsonb, 'deal_id', d)) - 0;
  PERFORM crm_sync_timeline('nr-a', c, 'activity', r, (SELECT settings FROM crm_connections WHERE id = c));
  PERFORM pg_temp.expect('an open call there', pg_temp.mark(d), 'read');
  PERFORM crm_sync_timeline('nr-a', c, 'activity', jsonb_set(r, '{0,meta}', '{"kind": "call", "done": true}'), (SELECT settings FROM crm_connections WHERE id = c));
  PERFORM pg_temp.expect('a call done there', pg_temp.mark(d), 'soon');
  -- the switch of the page is off again
  PERFORM pg_temp.expect('the page is over', COALESCE(current_setting('app.crm_note_page', true), ''), '');
  r := jsonb_build_array(jsonb_build_object('key', 't1', 'names', '["deal:1"]'::jsonb, 'title', 'Task', 'content', 'x', 'task', jsonb_build_object('title', 'Task',
    'description', repeat('w', 100100), 'due_at', '2027-01-09', 'assigned_to_user_id', 'nr-u1', 'deal_id', d)));
  PERFORM crm_sync_timeline('nr-a', c, 'activity', r, (SELECT settings FROM crm_connections WHERE id = c));
  PERFORM pg_temp.expect('a task''s text', (SELECT length(description)::text FROM tasks WHERE metadata->>'crm_remote_id' = 't1'), '100000');

  -- a CRM record that turns private there leaves no word: not in the lines either
  UPDATE deal_note_readings SET dirty_at = now() WHERE deal_id = d;
  PERFORM crm_save_note_reading('nr-a', d, now(), jsonb_build_array(pg_temp.line('p1', 'fact', 'From the CRM', 'crm_person_note',
    (SELECT id FROM contact_activities WHERE metadata->>'crm_remote_id' = 'n1' AND metadata->>'crm_object' = 'note'))), '{}');
  PERFORM pg_temp.expect('a line of it', pg_temp.lines(d), 'p1:active:From the CRM');
  PERFORM crm_leave_out_links('nr-a', c, 'person', ARRAY['1']);
  SET CONSTRAINTS ALL IMMEDIATE;   -- 511 takes the words off at the commit
  PERFORM pg_temp.expect('private there', pg_temp.lines(d), '');

  -- the last contact: a note, a done call later, a task and an open call do not count, nor what is to come
  DELETE FROM contact_activities WHERE contact_id IN (ann, bob);
  INSERT INTO contact_activities (organization_id, contact_id, activity_type, title, occurred_at, metadata)
  SELECT 'nr-a', q.who, 'note', 'x', now() - q.ago, jsonb_strip_nulls(jsonb_build_object('source', q.src, 'crm_connection_id', c, 'crm_object', q.obj, 'kind', q.kind, 'done', q.done))
    FROM (VALUES (ann, interval '9 days', 'crm_connect', 'note', NULL, NULL::boolean), (ann, interval '5 days', 'crm_connect', 'activity', 'call', true),
                 (ann, interval '3 days', 'crm_connect', 'activity', 'task', true), (ann, interval '2 days', 'crm_connect', 'activity', 'call', NULL),
                 (ann, interval '-1 day', 'crm_connect', 'activity', 'meeting', true), (ann, interval '1 day', 'other', 'note', NULL, NULL),
                 (bob, interval '7 days', 'crm_connect', 'note', NULL, NULL)) q(who, ago, src, obj, kind, done);
  PERFORM pg_temp.expect('last contact', (SELECT string_agg(concat_ws('|', k.kind, now() - k.at, k.provider), ',' ORDER BY k.kind)
    FROM crm_last_contact('nr-a', ARRAY[ann, bob, cy, ann]) k), 'call|5 days|acme_crm,note|7 days|acme_crm');
  PERFORM pg_temp.expect('of another workspace', (SELECT count(*)::text FROM crm_last_contact('nr-b', ARRAY[ann])), '0');
  -- a call or meeting that stands on the deal only and names the person; a note there, an open call and one to come do not count
  UPDATE crm_external_ids SET private_remote_at = NULL, remote_deleted_at = NULL, tombstoned_at = NULL, sellton_id = bob WHERE connection_id = c AND object = 'person' AND remote_id = '1';
  IF NOT FOUND THEN INSERT INTO crm_external_ids (organization_id, connection_id, object, sellton_id, remote_id) VALUES ('nr-a', c, 'person', bob, '1'); END IF;
  FOR x IN SELECT * FROM (VALUES ('m1', 'activity', 'meeting', true, interval '4 days'), ('m2', 'activity', 'call', false, interval '3 days'),
                                 ('m3', 'activity', 'task', true, interval '2 days'), ('m4', 'note', NULL, NULL, interval '1 day')) q(k, obj, kind, done, ago) LOOP
    INSERT INTO crm_timeline_items (connection_id, object, remote_id, organization_id) VALUES (c, x.obj, x.k, 'nr-a');
    INSERT INTO crm_timeline_names (connection_id, object, remote_id, named) VALUES (c, x.obj, x.k, 'deal:1'), (c, x.obj, x.k, 'person:1');
    INSERT INTO deal_activities (id, deal_id, organization_id, activity_type, title, created_at, metadata)
    VALUES (crm_timeline_id(c, x.obj, x.k, 'deal'), d, 'nr-a', 'note', 'x', now() - x.ago,
            jsonb_strip_nulls(jsonb_build_object('source', 'crm_connect', 'crm_connection_id', c, 'crm_object', x.obj, 'crm_remote_id', x.k, 'kind', x.kind, 'done', x.done, 'content', 'x')));
  END LOOP;
  PERFORM pg_temp.expect('a meeting on the deal', (SELECT concat_ws('|', k.kind, now() - k.at, k.provider) FROM crm_last_contact('nr-a', ARRAY[bob]) k), 'meeting|4 days|acme_crm');
  UPDATE deal_activities SET created_at = now() - interval '20 days' WHERE id = crm_timeline_id(c, 'activity', 'm1', 'deal');
  PERFORM pg_temp.expect('the newer of the two places', (SELECT concat_ws('|', k.kind, now() - k.at) FROM crm_last_contact('nr-a', ARRAY[bob]) k), 'note|7 days');
  UPDATE deal_activities SET created_at = now() + interval '1 day' WHERE id = crm_timeline_id(c, 'activity', 'm1', 'deal');
  PERFORM pg_temp.expect('one to come', (SELECT k.kind FROM crm_last_contact('nr-a', ARRAY[bob]) k), 'note');
  PERFORM pg_temp.refused('too many people', 'SELECT * FROM crm_last_contact(''nr-a'', ARRAY(SELECT gen_random_uuid() FROM generate_series(1, 1001)))', 'input_invalid');

  -- the job and the counter
  PERFORM crm_enqueue_job('nr-a', 'deal_notes_reading', '{}', 'deal_notes_reading:nr-a');
  PERFORM pg_temp.expect('counted', concat_ws('|', bump_crm_usage('nr-a', 'notes_reading', 2), bump_crm_usage('nr-a', 'notes_reading', 2), bump_crm_usage('nr-a', 'notes_reading', 2)), 't|t|f');
  PERFORM pg_temp.expect('per day', crm_usage_window('notes_reading', '2026-12-23 15:20+00')::text, '2026-12-23 00:00:00+00');

  -- a deal, and a workspace, go with all of it
  UPDATE deal_note_readings SET dirty_at = now() WHERE deal_id = d;
  PERFORM crm_save_note_reading('nr-a', d, now(), jsonb_build_array(pg_temp.line('z', 'fact', 'x', 'deal_note', note)), '{}');
  DELETE FROM deals WHERE id = d;
  PERFORM pg_temp.expect('the deal went', (SELECT count(*)::text FROM deal_note_readings WHERE deal_id = d) || (SELECT count(*) FROM deal_note_lines WHERE deal_id = d), '00');
  DELETE FROM contacts WHERE id = cy;
  DELETE FROM companies WHERE id = co2;
  PERFORM pg_temp.expect('nothing of a deal that is gone', (SELECT count(*)::text FROM deal_note_readings r WHERE NOT EXISTS (SELECT 1 FROM deals q WHERE q.id = r.deal_id)), '0');
END $$;

-- a trigger's own fault never ends the save of a note
SAVEPOINT broken;
DO $$
DECLARE d uuid; co uuid; p uuid;
BEGIN
  INSERT INTO companies (organization_id, name) VALUES ('nr-a', 'Third') RETURNING id INTO co;
  INSERT INTO contacts (organization_id, name) VALUES ('nr-a', 'Dee') RETURNING id INTO p;
  d := pg_temp.deal('nr-a', co, p, 'Third deal');
  ALTER TABLE deal_note_readings RENAME TO deal_note_readings_away;
  PERFORM add_crm_deal_note(d, 'nr-a', 'nr-u1', 'Kept');
  IF NOT EXISTS (SELECT 1 FROM deal_activities a WHERE a.deal_id = d AND a.metadata->>'content' = 'Kept') THEN RAISE EXCEPTION 'the note was lost'; END IF;
END $$;
ROLLBACK TO SAVEPOINT broken;

-- service role only
DO $$
DECLARE f text;
BEGIN
  FOR f IN SELECT p.oid::regprocedure::text FROM pg_proc p JOIN pg_namespace n ON n.oid = p.pronamespace
            WHERE n.nspname = 'public' AND (p.proname LIKE 'crm\_%note\_%' OR p.proname IN ('crm_deal_notes_newest', 'crm_mark_note_readings', 'crm_due_note_readings', 'crm_claim_note_readings', 'crm_last_contact')) LOOP
    IF has_function_privilege('anon', f, 'EXECUTE') OR has_function_privilege('authenticated', f, 'EXECUTE') THEN
      RAISE EXCEPTION '% may be called by a browser', f;
    END IF;
  END LOOP;
  FOREACH f IN ARRAY ARRAY['deal_note_readings', 'deal_note_lines'] LOOP
    IF has_table_privilege('anon', 'public.' || f, 'SELECT') OR has_table_privilege('authenticated', 'public.' || f, 'SELECT')
       OR NOT has_table_privilege('service_role', 'public.' || f, 'INSERT')
       OR NOT (SELECT relrowsecurity FROM pg_class WHERE oid = ('public.' || f)::regclass) THEN
      RAISE EXCEPTION '% is open', f;
    END IF;
  END LOOP;
END $$;
ROLLBACK;
\echo 'crm-deal-notes-reading-contract: ok'
