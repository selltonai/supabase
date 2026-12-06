\set ON_ERROR_STOP on

-- 486 (CRM I-14): deal files. Every refusal has a case; the "found inside its deal and nowhere else" check of plan
-- 10.4 is case 6. Run with tests/run-crm-deal-files-contract.sh. Everything rolls back.
BEGIN;

-- A refusal: runs p_sql, expects SQLSTATE p_state and DETAIL p_detail (NULL: any DETAIL), returns the HINT (or '').
CREATE FUNCTION pg_temp.refused(p_sql TEXT, p_state TEXT, p_detail TEXT) RETURNS TEXT
LANGUAGE plpgsql AS $$
DECLARE
  v_state TEXT;
  v_detail TEXT;
  v_hint TEXT;
BEGIN
  BEGIN
    EXECUTE p_sql;
  EXCEPTION WHEN OTHERS THEN
    GET STACKED DIAGNOSTICS v_state = RETURNED_SQLSTATE, v_detail = PG_EXCEPTION_DETAIL, v_hint = PG_EXCEPTION_HINT;
    IF v_state <> p_state OR (p_detail IS NOT NULL AND COALESCE(v_detail, '') <> p_detail) THEN
      RAISE EXCEPTION 'expected % % for [%], got % %', p_state, p_detail, LEFT(p_sql, 120), v_state, v_detail;
    END IF;
    RETURN COALESCE(v_hint, '');
  END;
  RAISE EXCEPTION 'expected % % for [%], got no error', p_state, p_detail, LEFT(p_sql, 120);
END;
$$;

INSERT INTO public.organization (id, name) VALUES ('org_files_a', 'Files A'), ('org_files_b', 'Files B');
INSERT INTO public."user" (id) VALUES ('user_files_a');
INSERT INTO public.user_organizations (user_id, organization_id) VALUES ('user_files_a', 'org_files_a');
INSERT INTO public.companies (id, organization_id, name) VALUES
  ('c4860000-0000-4000-8000-000000000001', 'org_files_a', 'Files One'),
  ('c4860000-0000-4000-8000-000000000002', 'org_files_a', 'Files Two'),
  ('c4860000-0000-4000-8000-000000000003', 'org_files_a', 'Files Three'),
  ('c4860000-0000-4000-8000-000000000009', 'org_files_b', 'Files B Co');
INSERT INTO public.deals (id, organization_id, company_id, name, stage) VALUES
  ('d4860000-0000-4000-8000-000000000001', 'org_files_a', 'c4860000-0000-4000-8000-000000000001', 'Deal A', 'NEGOTIATION'),
  ('d4860000-0000-4000-8000-000000000002', 'org_files_a', 'c4860000-0000-4000-8000-000000000002', 'Deal B', 'PRESENTATION'),
  ('d4860000-0000-4000-8000-000000000003', 'org_files_a', 'c4860000-0000-4000-8000-000000000003', 'Deal Lost', 'LEAD'),
  ('d4860000-0000-4000-8000-000000000009', 'org_files_b', 'c4860000-0000-4000-8000-000000000009', 'Deal Other', 'LEAD');

CREATE TEMP TABLE ids (k TEXT PRIMARY KEY, id UUID);

-- 1. crm_add_deal_file: row, file_added timeline row, deal_file_read job; added by a user; kind and sent on kept.
DO $$
DECLARE
  v public.deal_files;
  v_job public.crm_jobs;
BEGIN
  SELECT * INTO v FROM public.crm_add_deal_file('org_files_a', 'd4860000-0000-4000-8000-000000000001',
    ' Proposal Q4.pdf ', 'application/pdf', 120000,
    'deal-files/org_files_a/d4860000-0000-4000-8000-000000000001/1_Proposal_Q4.pdf', 'proposal', DATE '2026-11-12',
    'user_files_a');
  INSERT INTO ids VALUES ('a_proposal', v.id);
  IF v.file_name <> 'Proposal Q4.pdf' OR v.kind <> 'proposal' OR v.sent_on <> DATE '2026-11-12'
     OR v.text_status <> 'waiting' OR v.added_by_user_id <> 'user_files_a' THEN
    RAISE EXCEPTION '1: row %', ROW_TO_JSON(v);
  END IF;
  IF (SELECT COUNT(*) FROM public.deal_activities a WHERE a.deal_id = v.deal_id AND a.activity_type = 'file_added'
        AND a.actor = 'user' AND a.metadata->>'deal_file_id' = v.id::TEXT) <> 1 THEN
    RAISE EXCEPTION '1: timeline row';
  END IF;
  SELECT * INTO v_job FROM public.crm_jobs j WHERE j.dedupe_key = 'deal_file_read:' || v.id::TEXT;
  IF v_job.id IS NULL OR v_job.kind <> 'deal_file_read' OR v_job.status <> 'waiting'
     OR v_job.organization_id <> 'org_files_a' OR v_job.payload->>'file_id' <> v.id::TEXT
     OR v_job.payload->>'deal_id' <> 'd4860000-0000-4000-8000-000000000001'
     OR v_job.payload->>'workspace_id' <> 'org_files_a' THEN
    RAISE EXCEPTION '1: job %', ROW_TO_JSON(v_job);
  END IF;

  SELECT * INTO v FROM public.crm_add_deal_file('org_files_a', 'd4860000-0000-4000-8000-000000000002',
    'Proposal other deal.pdf', 'application/pdf', 1000,
    'deal-files/org_files_a/d4860000-0000-4000-8000-000000000002/1_Proposal.pdf', 'proposal', NULL, NULL);
  INSERT INTO ids VALUES ('b_proposal', v.id);
  IF (SELECT actor FROM public.deal_activities a WHERE a.metadata->>'deal_file_id' = v.id::TEXT) <> 'system' THEN
    RAISE EXCEPTION '1: system actor';
  END IF;
END $$;

-- 2. Refusals: other workspace's deal, unknown deal, bad kind, too large, path outside the deal's folder, closed deal.
DO $$
BEGIN
  PERFORM pg_temp.refused($q$SELECT public.crm_add_deal_file('org_files_b', 'd4860000-0000-4000-8000-000000000001', 'x.pdf', 'application/pdf', 10, 'deal-files/org_files_b/d4860000-0000-4000-8000-000000000001/x.pdf')$q$, 'P0002', NULL);
  PERFORM pg_temp.refused($q$SELECT public.crm_add_deal_file('org_files_a', 'd4860000-0000-4000-8000-0000000000ff', 'x.pdf', 'application/pdf', 10, 'deal-files/org_files_a/d4860000-0000-4000-8000-0000000000ff/x.pdf')$q$, 'P0002', NULL);
  PERFORM pg_temp.refused($q$SELECT public.crm_add_deal_file('org_files_a', 'd4860000-0000-4000-8000-000000000001', 'x.pdf', 'application/pdf', 10, 'deal-files/org_files_a/d4860000-0000-4000-8000-000000000001/x.pdf', 'invoice')$q$, '22023', 'bad_kind');
  PERFORM pg_temp.refused($q$SELECT public.crm_add_deal_file('org_files_a', 'd4860000-0000-4000-8000-000000000001', 'x.pdf', 'application/pdf', 20971521, 'deal-files/org_files_a/d4860000-0000-4000-8000-000000000001/x.pdf')$q$, '23514', 'file_too_large');
  PERFORM pg_temp.refused($q$SELECT public.crm_add_deal_file('org_files_a', 'd4860000-0000-4000-8000-000000000001', 'x.pdf', 'application/pdf', 10, 'deal-files/org_files_a/d4860000-0000-4000-8000-000000000002/x.pdf')$q$, '23514', NULL);
  PERFORM pg_temp.refused($q$SELECT public.crm_add_deal_file('org_files_a', 'd4860000-0000-4000-8000-000000000001', 'x.pdf', 'application/pdf', 10, 'deal-files/org_files_a/d4860000-0000-4000-8000-000000000001/../x.pdf')$q$, '23514', NULL);
  PERFORM pg_temp.refused($q$INSERT INTO public.deal_files (organization_id, deal_id, file_name, mime_type, size_bytes, storage_path) VALUES ('org_files_b', 'd4860000-0000-4000-8000-000000000001', 'x.pdf', 'application/pdf', 10, 'deal-files/org_files_b/d4860000-0000-4000-8000-000000000001/x.pdf')$q$, '23514', 'deal_other_workspace');

  UPDATE public.deals SET stage = 'LOST' WHERE id = 'd4860000-0000-4000-8000-000000000003';
  PERFORM pg_temp.refused($q$SELECT public.crm_add_deal_file('org_files_a', 'd4860000-0000-4000-8000-000000000003', 'x.pdf', 'application/pdf', 10, 'deal-files/org_files_a/d4860000-0000-4000-8000-000000000003/x.pdf')$q$, '23514', 'deal_closed');
END $$;

-- 3. At most 20 files per deal: the 21st is refused with the count in HINT.
DO $$
DECLARE
  i INTEGER;
  v_hint TEXT;
BEGIN
  FOR i IN 2..20 LOOP
    PERFORM public.crm_add_deal_file('org_files_a', 'd4860000-0000-4000-8000-000000000001', 'Notes ' || i || '.txt',
      'text/plain', 10, 'deal-files/org_files_a/d4860000-0000-4000-8000-000000000001/n' || i || '.txt', 'notes');
  END LOOP;
  IF (SELECT COUNT(*) FROM public.deal_files WHERE deal_id = 'd4860000-0000-4000-8000-000000000001') <> 20 THEN
    RAISE EXCEPTION '3: 20 files';
  END IF;
  v_hint := pg_temp.refused($q$SELECT public.crm_add_deal_file('org_files_a', 'd4860000-0000-4000-8000-000000000001', 'n21.txt', 'text/plain', 10, 'deal-files/org_files_a/d4860000-0000-4000-8000-000000000001/n21.txt', 'notes')$q$, '23514', 'deal_files_limit');
  IF (v_hint::JSONB->>'count')::INTEGER <> 20 THEN RAISE EXCEPTION '3: hint %', v_hint; END IF;
  -- leave one file of the 19 notes for the later cases; the rest go
  DELETE FROM public.deal_files WHERE deal_id = 'd4860000-0000-4000-8000-000000000001' AND kind = 'notes'
     AND file_name <> 'Notes 2.txt';
END $$;

-- 4. crm_finish_deal_file_read: chunks stored in order, blanks skipped, status read; a second call replaces them;
--    an error or no text marks the file failed; another workspace is refused.
DO $$
DECLARE
  v public.deal_files;
  v_a UUID := (SELECT id FROM ids WHERE k = 'a_proposal');
  v_b UUID := (SELECT id FROM ids WHERE k = 'b_proposal');
  v_notes UUID := (SELECT id FROM public.deal_files WHERE file_name = 'Notes 2.txt');
BEGIN
  SELECT * INTO v FROM public.crm_finish_deal_file_read('org_files_a', v_a,
    ARRAY['Old text to be replaced.'], 1, NULL);
  SELECT * INTO v FROM public.crm_finish_deal_file_read('org_files_a', v_a,
    ARRAY['Scope: outbound pilot for twelve weeks.', '  ', 'Price: 18,000 EUR for the pilot, invoiced monthly.',
          'Terms: thirty days notice.'], 3, NULL);
  IF v.text_status <> 'read' OR v.chunks_count <> 3 OR v.pages_count <> 3 OR v.read_at IS NULL THEN
    RAISE EXCEPTION '4: read %', ROW_TO_JSON(v);
  END IF;
  IF (SELECT STRING_AGG(position::TEXT, ',' ORDER BY position) FROM public.deal_file_chunks WHERE deal_file_id = v_a) <> '0,1,2' THEN
    RAISE EXCEPTION '4: positions';
  END IF;
  IF EXISTS (SELECT 1 FROM public.deal_file_chunks WHERE deal_file_id = v_a AND content LIKE 'Old text%') THEN
    RAISE EXCEPTION '4: old chunks kept';
  END IF;

  PERFORM public.crm_finish_deal_file_read('org_files_a', v_b,
    ARRAY['Price: 9,500 USD for the other company, the pilot of deal B.'], 1, NULL);

  SELECT * INTO v FROM public.crm_finish_deal_file_read('org_files_a', v_notes, ARRAY[]::TEXT[], 0, NULL);
  IF v.text_status <> 'failed' OR v.text_error <> 'no_text' THEN RAISE EXCEPTION '4: no text %', ROW_TO_JSON(v); END IF;
  SELECT * INTO v FROM public.crm_finish_deal_file_read('org_files_a', v_notes, NULL, NULL, 'download_failed');
  IF v.text_status <> 'failed' OR v.text_error <> 'download_failed' THEN RAISE EXCEPTION '4: error %', ROW_TO_JSON(v); END IF;

  PERFORM pg_temp.refused(FORMAT($q$SELECT public.crm_finish_deal_file_read('org_files_b', %L, ARRAY['x'])$q$, v_a), 'P0002', NULL);
  IF (SELECT chunks_count FROM public.deal_files WHERE id = v_a) <> 3 THEN RAISE EXCEPTION '4: other workspace touched'; END IF;
END $$;

-- 5. crm_deal_file_excerpts: best match first; no query gives the newest file's first chunks; 700 characters; a
--    query with tsquery syntax characters is harmless; limit kept between 1 and 10.
DO $$
DECLARE
  r RECORD;
  v_n INTEGER;
  v_long UUID;
BEGIN
  SELECT * INTO r FROM public.crm_deal_file_excerpts('org_files_a', 'd4860000-0000-4000-8000-000000000001',
    'what was the price of the pilot?', 3) LIMIT 1;
  IF r.excerpt NOT LIKE 'Price: 18,000 EUR%' OR NOT r.matched OR r.file_name <> 'Proposal Q4.pdf' OR r.kind <> 'proposal'
     OR r.sent_on <> DATE '2026-11-12' THEN
    RAISE EXCEPTION '5: best match %', ROW_TO_JSON(r);
  END IF;
  SELECT COUNT(*) INTO v_n FROM public.crm_deal_file_excerpts('org_files_a', 'd4860000-0000-4000-8000-000000000001', NULL, 3);
  IF v_n <> 3 THEN RAISE EXCEPTION '5: no query gives % rows', v_n; END IF;
  SELECT * INTO r FROM public.crm_deal_file_excerpts('org_files_a', 'd4860000-0000-4000-8000-000000000001', NULL, 1);
  IF r.chunk_position <> 0 OR r.matched THEN RAISE EXCEPTION '5: no query first chunk %', ROW_TO_JSON(r); END IF;
  SELECT COUNT(*) INTO v_n FROM public.crm_deal_file_excerpts('org_files_a', 'd4860000-0000-4000-8000-000000000001',
    $x$ ' & | ! ( ) :* <-> "price" $x$, 50);
  IF v_n <> 3 THEN RAISE EXCEPTION '5: syntax query gives % rows', v_n; END IF;
  SELECT COUNT(*) INTO v_n FROM public.crm_deal_file_excerpts('org_files_a', 'd4860000-0000-4000-8000-000000000001', 'price', 0);
  IF v_n <> 1 THEN RAISE EXCEPTION '5: limit 0 gives % rows', v_n; END IF;

  SELECT id INTO v_long FROM public.crm_add_deal_file('org_files_a', 'd4860000-0000-4000-8000-000000000002', 'Long.txt',
    'text/plain', 10, 'deal-files/org_files_a/d4860000-0000-4000-8000-000000000002/long.txt', 'notes');
  PERFORM public.crm_finish_deal_file_read('org_files_a', v_long, ARRAY[REPEAT('a', 3990)], 1, NULL);
  IF (SELECT MAX(LENGTH(excerpt)) FROM public.crm_deal_file_excerpts('org_files_a', 'd4860000-0000-4000-8000-000000000002', NULL, 10)) <> 700 THEN
    RAISE EXCEPTION '5: excerpt length';
  END IF;
END $$;

-- 6. Found inside its deal and nowhere else (plan 10.4 I-14): deal A's price is never an excerpt of deal B, a
--    second workspace gets nothing for deal A, and a waiting or failed file gives nothing.
DO $$
DECLARE
  v_n INTEGER;
BEGIN
  SELECT COUNT(*) INTO v_n FROM public.crm_deal_file_excerpts('org_files_a', 'd4860000-0000-4000-8000-000000000002', '18,000 EUR pilot price', 10)
   WHERE excerpt LIKE '%18,000 EUR%';
  IF v_n <> 0 THEN RAISE EXCEPTION '6: deal A text in deal B'; END IF;
  SELECT COUNT(*) INTO v_n FROM public.crm_deal_file_excerpts('org_files_b', 'd4860000-0000-4000-8000-000000000001', 'price', 10);
  IF v_n <> 0 THEN RAISE EXCEPTION '6: other workspace sees deal A'; END IF;
  SELECT COUNT(*) INTO v_n FROM public.crm_deal_file_excerpts('org_files_a', 'd4860000-0000-4000-8000-000000000001', NULL, 10)
   WHERE file_name = 'Notes 2.txt';
  IF v_n <> 0 THEN RAISE EXCEPTION '6: failed file gives text'; END IF;
END $$;

-- 7. crm_update_deal_file and crm_remove_deal_file: kind and date change; clear the date; remove returns the path and
--    takes the chunks; both refused on a closed deal and on another deal's file; files of a closed deal stay.
DO $$
DECLARE
  v public.deal_files;
  v_a UUID := (SELECT id FROM ids WHERE k = 'a_proposal');
  v_b UUID := (SELECT id FROM ids WHERE k = 'b_proposal');
  v_path TEXT;
BEGIN
  SELECT * INTO v FROM public.crm_update_deal_file('org_files_a', 'd4860000-0000-4000-8000-000000000001', v_a, 'contract', DATE '2026-11-20');
  IF v.kind <> 'contract' OR v.sent_on <> DATE '2026-11-20' THEN RAISE EXCEPTION '7: update %', ROW_TO_JSON(v); END IF;
  SELECT * INTO v FROM public.crm_update_deal_file('org_files_a', 'd4860000-0000-4000-8000-000000000001', v_a, NULL, NULL, TRUE);
  IF v.kind <> 'contract' OR v.sent_on IS NOT NULL THEN RAISE EXCEPTION '7: clear %', ROW_TO_JSON(v); END IF;
  PERFORM pg_temp.refused(FORMAT($q$SELECT public.crm_update_deal_file('org_files_a', 'd4860000-0000-4000-8000-000000000001', %L, 'x', NULL)$q$, v_a), '22023', 'bad_kind');
  PERFORM pg_temp.refused(FORMAT($q$SELECT public.crm_update_deal_file('org_files_a', 'd4860000-0000-4000-8000-000000000001', %L, 'notes', NULL)$q$, v_b), 'P0002', NULL);
  PERFORM pg_temp.refused(FORMAT($q$SELECT public.crm_remove_deal_file('org_files_a', 'd4860000-0000-4000-8000-000000000001', %L)$q$, v_b), 'P0002', NULL);
  PERFORM pg_temp.refused(FORMAT($q$SELECT public.crm_remove_deal_file('org_files_b', 'd4860000-0000-4000-8000-000000000002', %L)$q$, v_b), 'P0002', NULL);

  UPDATE public.deals SET stage = 'WON' WHERE id = 'd4860000-0000-4000-8000-000000000001';
  PERFORM pg_temp.refused(FORMAT($q$SELECT public.crm_update_deal_file('org_files_a', 'd4860000-0000-4000-8000-000000000001', %L, 'notes', NULL)$q$, v_a), '23514', 'deal_closed');
  PERFORM pg_temp.refused(FORMAT($q$SELECT public.crm_remove_deal_file('org_files_a', 'd4860000-0000-4000-8000-000000000001', %L)$q$, v_a), '23514', 'deal_closed');
  IF (SELECT COUNT(*) FROM public.crm_deal_file_excerpts('org_files_a', 'd4860000-0000-4000-8000-000000000001', 'price', 3)) = 0 THEN
    RAISE EXCEPTION '7: a closed deal keeps its excerpts';
  END IF;

  v_path := public.crm_remove_deal_file('org_files_a', 'd4860000-0000-4000-8000-000000000002', v_b);
  IF v_path <> 'deal-files/org_files_a/d4860000-0000-4000-8000-000000000002/1_Proposal.pdf' THEN RAISE EXCEPTION '7: path %', v_path; END IF;
  IF EXISTS (SELECT 1 FROM public.deal_file_chunks WHERE deal_file_id = v_b) THEN RAISE EXCEPTION '7: chunks kept'; END IF;
END $$;

-- 8. Security pattern: RLS on, no rights for anon and authenticated on the tables and functions.
DO $$
BEGIN
  IF NOT (SELECT relrowsecurity FROM pg_class WHERE oid = 'public.deal_files'::REGCLASS)
     OR NOT (SELECT relrowsecurity FROM pg_class WHERE oid = 'public.deal_file_chunks'::REGCLASS) THEN
    RAISE EXCEPTION '8: RLS';
  END IF;
  IF EXISTS (SELECT 1 FROM pg_roles WHERE rolname = 'anon') THEN
    IF HAS_TABLE_PRIVILEGE('anon', 'public.deal_files', 'SELECT')
       OR HAS_TABLE_PRIVILEGE('authenticated', 'public.deal_file_chunks', 'SELECT')
       OR HAS_FUNCTION_PRIVILEGE('anon', 'public.crm_deal_file_excerpts(TEXT, UUID, TEXT, INTEGER)', 'EXECUTE')
       OR HAS_FUNCTION_PRIVILEGE('authenticated', 'public.crm_add_deal_file(TEXT, UUID, TEXT, TEXT, BIGINT, TEXT, TEXT, DATE, TEXT)', 'EXECUTE') THEN
      RAISE EXCEPTION '8: rights';
    END IF;
  END IF;
END $$;

\echo 'CRM deal files contract passed.'
ROLLBACK;
