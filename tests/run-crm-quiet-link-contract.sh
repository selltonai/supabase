#!/usr/bin/env bash
# 472 quiet company link contract. A disposable database only; never connects to any deployed environment.
set -euo pipefail
cd "$(dirname "$0")/.."

BASE=(
  tests/fixtures/crm-core-bootstrap.sql
  migrations/release_1.3.0/349_crm-deals-foundation.sql
  migrations/release_1.3.0/350_crm-deals-contact-projection.sql
)
CORE=(
  migrations/next-release/472_crm-quiet-company-link.sql
)
SUITES=(
  tests/crm-quiet-company-link-contract.sql
)

container="sellton-crm-quiet-link-$$"
trap 'docker rm -f "$container" >/dev/null 2>&1 || true' EXIT
docker run --rm -d --name "$container" -e POSTGRES_HOST_AUTH_METHOD=trust postgres:15-alpine >/dev/null
for attempt in {1..30}; do
  if docker exec "$container" pg_isready -U postgres >/dev/null 2>&1; then break; fi
  sleep 1
done
for sql in "${BASE[@]}" "${CORE[@]}"; do
  docker exec -i "$container" psql -X -q -U postgres -v ON_ERROR_STOP=1 < "$sql" >/dev/null
done
for suite in "${SUITES[@]}"; do
  echo "Checking $suite"
  docker exec -i "$container" psql -X -q -U postgres -v ON_ERROR_STOP=1 < "$suite"
done
echo 'CRM quiet company link contract passed.'
