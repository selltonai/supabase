#!/usr/bin/env bash
# Migration 555: a disposable local Postgres only; never connects to any deployed environment.
# Applies 422, 423, 427, 432 and 434, keeps 434's two function definitions, applies 555 twice (it must be re-runnable),
# checks the contract, then the rollback (434's definitions exactly, and 434's own contract passes), then 555 once more.
set -euo pipefail
export LC_ALL="${LC_ALL:-C}"
cd "$(dirname "$0")/.."
PG_BIN="${PG_BIN:-$(dirname "$(command -v postgres || echo /opt/homebrew/opt/postgresql@15/bin/postgres)")}"
data="$(mktemp -d)"; sock="$(mktemp -d /tmp/pgs.XXXX)"; port="${PG_TEST_PORT:-55453}"
trap '"$PG_BIN/pg_ctl" -D "$data" -m immediate stop >/dev/null 2>&1 || true; rm -rf "$data" "$sock"' EXIT
"$PG_BIN/initdb" -D "$data" -U postgres -A trust >/dev/null
"$PG_BIN/pg_ctl" -D "$data" -o "-p $port -k $sock -c listen_addresses=''" -l "$data/server.log" -w start >/dev/null || { cat "$data/server.log"; exit 1; }
run() {
  echo "Checking $1"
  # One transaction per file, as the migration runner applies them (SET LOCAL needs it).
  "$PG_BIN/psql" -X -q -h "$sock" -p "$port" -U postgres -v ON_ERROR_STOP=1 --single-transaction -f "$1"
}
run tests/fixtures/backoffice-cs-agent-facts-bootstrap.sql
run tests/fixtures/backoffice-cs-agent-trial-facts-bootstrap.sql
run tests/fixtures/backoffice-cs-agent-plan-facts-bootstrap.sql
run migrations/next-release/422_backoffice-cs-agent-core.sql
run migrations/next-release/423_backoffice-cs-agent-facts.sql
"$PG_BIN/psql" -X -q -h "$sock" -p "$port" -U postgres -v ON_ERROR_STOP=1 <<'SQL'
INSERT INTO contract_432.functions_423 (signature, definition, comment, acl)
SELECT s, pg_get_functiondef(to_regprocedure(s)), obj_description(to_regprocedure(s), 'pg_proc'),
       (SELECT proacl::text FROM pg_proc WHERE oid = to_regprocedure(s))
FROM unnest(ARRAY['public.backoffice_cs_segment_inputs_v1()', 'public.backoffice_cs_workspace_facts_v1(text)']) s;
SQL
run migrations/next-release/427_backoffice-cs-agent-commercial.sql
run migrations/next-release/432_backoffice-cs-agent-trial-facts.sql
"$PG_BIN/psql" -X -q -h "$sock" -p "$port" -U postgres -v ON_ERROR_STOP=1 <<'SQL'
INSERT INTO contract_434.functions_432 (signature, definition, comment, acl)
SELECT s, pg_get_functiondef(to_regprocedure(s)), obj_description(to_regprocedure(s), 'pg_proc'),
       (SELECT proacl::text FROM pg_proc WHERE oid = to_regprocedure(s))
FROM unnest(ARRAY['public.backoffice_cs_segment_inputs_v1()', 'public.backoffice_cs_workspace_facts_v1(text)']) s;
SQL
run migrations/next-release/434_backoffice-cs-agent-plan-facts.sql
run migrations/next-release/434_backoffice-cs-agent-plan-facts.sql
run tests/backoffice-cs-agent-plan-facts-contract.sql
run tests/fixtures/backoffice-cs-agent-counts-bootstrap.sql
run migrations/next-release/434_backoffice-cs-agent-plan-facts.sql
"$PG_BIN/psql" -X -q -h "$sock" -p "$port" -U postgres -v ON_ERROR_STOP=1 <<'SQL'
INSERT INTO contract_555.functions_434 (signature, definition, comment, acl)
SELECT s, pg_get_functiondef(to_regprocedure(s)), obj_description(to_regprocedure(s), 'pg_proc'),
       (SELECT proacl::text FROM pg_proc WHERE oid = to_regprocedure(s))
FROM unnest(ARRAY['public.backoffice_cs_segment_inputs_v1()', 'public.backoffice_cs_workspace_facts_v1(text)']) s;
SQL
run migrations/next-release/555_backoffice-cs-agent-counts-from-tasks.sql
run migrations/next-release/555_backoffice-cs-agent-counts-from-tasks.sql
run tests/backoffice-cs-agent-counts-contract.sql
run migrations/next-release/rollback/555_backoffice-cs-agent-counts-from-tasks.rollback.sql
"$PG_BIN/psql" -X -q -h "$sock" -p "$port" -U postgres -v ON_ERROR_STOP=1 <<'SQL'
DO $$
DECLARE c record;
BEGIN
  FOR c IN SELECT * FROM contract_555.functions_434 LOOP
    IF pg_get_functiondef(to_regprocedure(c.signature)) IS DISTINCT FROM c.definition THEN
      RAISE EXCEPTION 'the rollback did not restore 434''s definition of %', c.signature;
    END IF;
    IF obj_description(to_regprocedure(c.signature), 'pg_proc') IS DISTINCT FROM c.comment THEN
      RAISE EXCEPTION 'the rollback did not restore 434''s comment on %', c.signature;
    END IF;
    IF (SELECT proacl::text FROM pg_proc WHERE oid = to_regprocedure(c.signature)) IS DISTINCT FROM c.acl THEN
      RAISE EXCEPTION 'the rollback did not restore 434''s grants on %', c.signature;
    END IF;
  END LOOP;
  IF to_regprocedure('public.backoffice_cs_counted_reply(text,jsonb)') IS NOT NULL THEN
    RAISE EXCEPTION 'the rollback did not drop the helper';
  END IF;
END $$;
SQL
echo "Checking the rollback: passed"
run tests/backoffice-cs-agent-plan-facts-contract.sql
run migrations/next-release/555_backoffice-cs-agent-counts-from-tasks.sql
echo 'Backoffice cs agent counts contract passed.'
