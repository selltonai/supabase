\set ON_ERROR_STOP on

-- 570 (CRM two-way wave 5): a push answer with `final` ends its outbox row at once as failed, and the one push_failed
-- issue keeps the push's `issue_reason`; an answer without them is handled as before (557). Two made-up providers.
-- Run with tests/run-crm-push-final-contract.sh. Everything rolls back.
BEGIN;
SET LOCAL TIME ZONE 'UTC';
INSERT INTO organization (id, name) VALUES ('pf-a', 'A');
INSERT INTO "user" (id, email) VALUES ('pf-u1', 'ada@example.com');
INSERT INTO user_organizations (user_id, organization_id, role) VALUES ('pf-u1', 'pf-a', 'org:admin');
INSERT INTO crm_providers (provider, display_name, is_crm) VALUES ('acme_crm', 'Acme CRM', true)
ON CONFLICT (provider) DO NOTHING;

CREATE FUNCTION pg_temp.expect(p_what text, p_got text, p_want text) RETURNS void LANGUAGE plpgsql AS $$
BEGIN IF p_got IS DISTINCT FROM p_want THEN RAISE EXCEPTION '%: got %, want %', p_what, p_got, p_want; END IF; END $$;

DO $$
DECLARE
  c crm_connections; r1 bigint; r2 bigint; r3 bigint; r4 bigint; got jsonb;
BEGIN
  c := crm_connect('pf-a', 'acme_crm', '1', 'api_token', '{}', 'pf-u1');
  INSERT INTO crm_sync_outbox (organization_id, connection_id, object, sellton_id, operation, status, attempts, in_flight_until)
  VALUES ('pf-a', c.id, 'deal', gen_random_uuid(), 'create', 'in_flight', 0, now() + interval '5 minutes') RETURNING id INTO r1;
  INSERT INTO crm_sync_outbox (organization_id, connection_id, object, sellton_id, operation, status, attempts, in_flight_until)
  VALUES ('pf-a', c.id, 'company', gen_random_uuid(), 'create', 'in_flight', 0, now() + interval '5 minutes') RETURNING id INTO r2;
  INSERT INTO crm_sync_outbox (organization_id, connection_id, object, sellton_id, operation, status, attempts, in_flight_until)
  VALUES ('pf-a', c.id, 'person', gen_random_uuid(), 'create', 'in_flight', 0, now() + interval '5 minutes') RETURNING id INTO r3;
  INSERT INTO crm_sync_outbox (organization_id, connection_id, object, sellton_id, operation, status, attempts, in_flight_until)
  VALUES ('pf-a', c.id, 'person', gen_random_uuid(), 'create', 'in_flight', 3, now() + interval '5 minutes') RETURNING id INTO r4;

  got := crm_outbox_finish('pf-a', c.id, jsonb_build_array(
    -- 1. final with fields: failed at once, attempts 1, the remote's words kept, one issue with the fields
    jsonb_build_object('id', r1, 'ok', false, 'error_code', 'required_fields_missing', 'final', true,
                       'error_text', 'POST /x: HTTP 400 VALIDATION_ERROR: required properties were missing: [package]',
                       'issue_reason', 'required_fields_missing: Package'),
    -- 2. final, a word count of false: failed at once, no attempt counted, the error code as the reason
    jsonb_build_object('id', r2, 'ok', false, 'error_code', 'create_refused', 'final', true, 'count', false),
    -- 3. no final: waits as before
    jsonb_build_object('id', r3, 'ok', false, 'error_code', 'remote_400', 'error_text', 'refused'),
    -- 4. no final, the fourth try: failed as before, the error code as the reason
    jsonb_build_object('id', r4, 'ok', false, 'error_code', 'remote_400')));
  PERFORM pg_temp.expect('counts', got::text, '{"done": 0, "failed": 3, "folded": 0, "retried": 1}');
  PERFORM pg_temp.expect('rows', (SELECT string_agg(concat_ws('/', status, attempts, error_code), ',' ORDER BY id)
                                    FROM crm_sync_outbox WHERE connection_id = c.id),
    'failed/1/required_fields_missing,failed/0/create_refused,waiting/1/remote_400,failed/4/remote_400');
  PERFORM pg_temp.expect('words kept', (SELECT error_text FROM crm_sync_outbox WHERE id = r1),
    'POST /x: HTTP 400 VALIDATION_ERROR: required properties were missing: [package]');
  PERFORM pg_temp.expect('finished', (SELECT count(*) FROM crm_sync_outbox WHERE connection_id = c.id
                                        AND status = 'failed' AND finished_at IS NOT NULL AND in_flight_until IS NULL)::text, '3');
  PERFORM pg_temp.expect('issues', (SELECT string_agg(concat_ws('/', object, kind, reason), ',' ORDER BY id)
                                      FROM crm_sync_issues WHERE connection_id = c.id),
    'deal/push_failed/required_fields_missing: Package,company/push_failed/create_refused,person/push_failed/remote_400');
END $$;

ROLLBACK;
\echo 'crm-push-final-contract: ok'
