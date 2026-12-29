#!/usr/bin/env bash
# D1-12 (migration 550): a disposable Docker Postgres only; never connects to any deployed environment.
# Applies the engine bootstrap, 442, 443 and 444 (what 550 stands on), then 550 twice (it must be re-runnable), its
# contract, the rollback against the schema before 550, then 550 again and the contract again.
# Each file runs as stage's runner runs it: one transaction, as supabase_admin. IMAGE may be set (stage runs supabase/postgres 15.8; the engine pg suite uses 17.6).
set -euo pipefail
cd "$(dirname "$0")/.."
IMAGE="${IMAGE:-public.ecr.aws/supabase/postgres:15.8.1.100}"
container="sellton-engine-providers-$$"
trap 'docker rm -f "$container" >/dev/null 2>&1 || true' EXIT
docker run --rm -d --name "$container" -e POSTGRES_PASSWORD=postgres -e PGPASSWORD=postgres "$IMAGE" >/dev/null
ready=0
for _ in $(seq 1 120); do
  if docker exec "$container" pg_isready -U supabase_admin -d postgres >/dev/null 2>&1; then
    ready=$((ready + 1)); [ "$ready" -ge 3 ] && break
  else ready=0; fi
  sleep 1
done
psql_() { docker exec -i -e PGOPTIONS='-c client_min_messages=warning' "$container" psql -X -q -U supabase_admin -d postgres -v ON_ERROR_STOP=1 "$@"; }
run() { echo "Checking $1"; psql_ --single-transaction < "$1" >/dev/null; }

run tests/fixtures/engine-tables-bootstrap.sql
run migrations/next-release/442_engine-tables.sql
run migrations/next-release/443_workspace-switch.sql
run migrations/next-release/444_engine-state-tables.sql
psql_ -c 'CREATE TABLE contract_fixture.schema_before AS SELECT * FROM contract_fixture.schema_items'
run migrations/next-release/550_engine-providers.sql
run migrations/next-release/550_engine-providers.sql
echo 'Checking tests/engine-providers-contract.sql'
psql_ < tests/engine-providers-contract.sql

run migrations/next-release/rollback/550_engine-providers.rollback.sql
run migrations/next-release/rollback/550_engine-providers.rollback.sql
psql_ <<'SQL'
DO $$
DECLARE extra text; missing text;
BEGIN
  SELECT string_agg(kind || ' ' || item, '; ') INTO extra
    FROM (SELECT * FROM contract_fixture.schema_items EXCEPT SELECT * FROM contract_fixture.schema_before) s;
  SELECT string_agg(kind || ' ' || item, '; ') INTO missing
    FROM (SELECT * FROM contract_fixture.schema_before EXCEPT SELECT * FROM contract_fixture.schema_items) s;
  IF extra IS NOT NULL THEN RAISE EXCEPTION 'the rollback left: %', extra; END IF;
  IF missing IS NOT NULL THEN RAISE EXCEPTION 'the rollback removed: %', missing; END IF;
END $$;
SQL
echo 'Checking the rollback: the schema is as before 550'

run migrations/next-release/550_engine-providers.sql
echo 'Checking tests/engine-providers-contract.sql after the re-apply'
psql_ < tests/engine-providers-contract.sql
echo 'engine_providers contract (550) passed.'
