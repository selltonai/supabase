#!/usr/bin/env bash
# CRM expected close activity contract tests (478, W-9's report), with the board writes, records and reports suites
# (473, 467 to 470) on top. A disposable database only; never connects to any deployed environment.
set -euo pipefail
cd "$(dirname "$0")/.."

BASE=(
  tests/fixtures/crm-core-bootstrap.sql
  migrations/release_1.3.0/349_crm-deals-foundation.sql
  migrations/release_1.3.0/350_crm-deals-contact-projection.sql
  migrations/release_1.3.0/367_crm-deal-notes-and-stage-reasons.sql
  migrations/next-release/415_crm-deal-goal-and-note-clock.sql
  migrations/next-release/452_deal-hold-and-aged-close.sql
)
CORE=(
  migrations/next-release/456_crm-close-reasons.sql
  migrations/next-release/457_crm-reply-no-closes-own-deal.sql
  migrations/next-release/458_crm-company-history.sql
  migrations/next-release/459_crm-core-tables.sql
  migrations/next-release/460_crm-deals-pipeline-columns.sql
  migrations/next-release/461_crm-core-backfill.sql
  migrations/next-release/464_crm-pipeline-functions.sql
  migrations/next-release/462_crm-open-deal-per-pipeline-routing.sql
  migrations/next-release/463_crm-holds-per-pipeline.sql
  migrations/next-release/465_crm-customers.sql
  migrations/next-release/466_crm-next-nurture-claim.sql
  migrations/next-release/480_crm-jobs-queue.sql
  migrations/next-release/486_crm-deal-files.sql
  migrations/next-release/467_crm-deal-records.sql
  migrations/next-release/468_crm-deal-health.sql
  migrations/next-release/469_crm-pipeline-rollups-lessons.sql
  migrations/next-release/470_crm-report-functions.sql
  migrations/next-release/473_crm-board-writes.sql
  migrations/next-release/476_crm-deal-health-writes.sql
  migrations/next-release/478_crm-expected-close-activity.sql
)
SUITES=(
  tests/crm-expected-close-activity-contract.sql
  tests/crm-board-writes-contract.sql
  tests/crm-deal-records-contract.sql
  tests/crm-reports-lessons-contract.sql
)
container="sellton-crm-expected-close-$$"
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
  db="crm_ec_$n"
  docker exec "$container" createdb -U postgres "$db"
  for sql in "${BASE[@]}" "${CORE[@]}"; do
    [ -f "$sql" ] || continue
    docker exec -i "$container" psql -X -q -U postgres -d "$db" -v ON_ERROR_STOP=1 < "$sql" >/dev/null
  done
  echo "Checking $suite"
  docker exec -i "$container" psql -X -q -U postgres -d "$db" -v ON_ERROR_STOP=1 < "$suite"
done
echo 'CRM expected close activity contracts passed.'
