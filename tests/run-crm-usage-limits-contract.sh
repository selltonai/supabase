#!/usr/bin/env bash
# CRM limits per workspace contract tests (477, C68, contract 6.5). A disposable database only; never connects to any
# deployed environment.
set -euo pipefail
cd "$(dirname "$0")/.."

BASE=(
  tests/fixtures/crm-core-bootstrap.sql
)
CORE=(
  migrations/next-release/477_crm-usage-limits.sql
)
SUITES=(
  tests/crm-usage-limits-contract.sql
)
container="sellton-crm-usage-limits-$$"
trap 'docker rm -f "$container" >/dev/null 2>&1 || true' EXIT
docker run --rm -d --name "$container" -e POSTGRES_HOST_AUTH_METHOD=trust postgres:15-alpine >/dev/null
for attempt in {1..30}; do
  if docker exec "$container" pg_isready -U postgres >/dev/null 2>&1; then break; fi
  sleep 1
done

n=0
for suite in "${SUITES[@]}"; do
  [ -f "$suite" ] || continue
  n=$((n + 1))
  db="crm_limits_$n"
  docker exec "$container" createdb -U postgres "$db"
  for sql in "${BASE[@]}" "${CORE[@]}"; do
    [ -f "$sql" ] || continue
    docker exec -i "$container" psql -X -q -U postgres -d "$db" -v ON_ERROR_STOP=1 < "$sql" >/dev/null
  done
  echo "Checking $suite"
  docker exec -i "$container" psql -X -q -U postgres -d "$db" -v ON_ERROR_STOP=1 < "$suite"
done
echo 'CRM limits per workspace contracts passed.'
