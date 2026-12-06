#!/usr/bin/env bash
# CRM scale proof (DB-13, A to Z plan 9.7 and 9.9) on a disposable database: the CRM stack in stage's manifest order, then
# operations/crm-scale/seed_crm_scale.sql (2,000 workspaces, 100,000 deals, 300,000 deal people, 1,000,000
# activities), then the check. Never connects to any deployed environment. Takes several minutes.
set -euo pipefail
cd "$(dirname "$0")/.."

BASE=(
  tests/fixtures/crm-core-bootstrap.sql
  tests/fixtures/crm-import-bootstrap.sql
  migrations/release_1.3.0/349_crm-deals-foundation.sql
  tests/fixtures/crm-source-event-key-bootstrap.sql
  migrations/release_1.3.0/350_crm-deals-contact-projection.sql
  migrations/release_1.3.0/367_crm-deal-notes-and-stage-reasons.sql
  migrations/next-release/415_crm-deal-goal-and-note-clock.sql
  migrations/next-release/452_deal-hold-and-aged-close.sql
  tests/fixtures/crm-scale-bootstrap.sql
)
CORE=(
  migrations/next-release/456_crm-close-reasons.sql
  migrations/next-release/457_crm-reply-no-closes-own-deal.sql
  migrations/next-release/458_crm-company-history.sql
  migrations/next-release/472_crm-quiet-company-link.sql
  migrations/next-release/480_crm-jobs-queue.sql
  migrations/next-release/481_crm-connections-runs-cursors.sql
  migrations/next-release/482_crm-staging-links-resolver.sql
  migrations/next-release/483_crm-imports.sql
  migrations/next-release/459_crm-core-tables.sql
  migrations/next-release/460_crm-deals-pipeline-columns.sql
  migrations/next-release/461_crm-core-backfill.sql
  migrations/next-release/464_crm-pipeline-functions.sql
  migrations/next-release/462_crm-open-deal-per-pipeline-routing.sql
  migrations/next-release/463_crm-holds-per-pipeline.sql
  migrations/next-release/465_crm-customers.sql
  migrations/next-release/466_crm-next-nurture-claim.sql
  migrations/next-release/486_crm-deal-files.sql
  migrations/next-release/471_crm-pipeline-nurture-prefs.sql
  migrations/next-release/467_crm-deal-records.sql
  migrations/next-release/468_crm-deal-health.sql
  migrations/next-release/469_crm-pipeline-rollups-lessons.sql
  migrations/next-release/470_crm-report-functions.sql
  migrations/next-release/485_crm-csv-import-deals-and-undo.sql
  migrations/next-release/473_crm-board-writes.sql
  migrations/next-release/474_crm-sync-guard.sql
  migrations/next-release/475_crm-next-nurture-writes.sql
  migrations/next-release/476_crm-deal-health-writes.sql
  migrations/next-release/477_crm-usage-limits.sql
  migrations/next-release/478_crm-expected-close-activity.sql
  migrations/next-release/479_crm-renewal-date-on-win.sql
  migrations/next-release/500_crm-pipeline-report-no-jit.sql
  operations/crm-scale/seed_crm_scale.sql
)
SUITES=(
  operations/crm-scale/check_crm_scale.sql
)
container="sellton-crm-scale-proof-$$"
trap 'docker rm -f "$container" >/dev/null 2>&1 || true' EXIT
docker run --rm -d --name "$container" -e POSTGRES_HOST_AUTH_METHOD=trust postgres:15-alpine >/dev/null
for attempt in {1..30}; do
  if docker exec "$container" pg_isready -U postgres >/dev/null 2>&1; then break; fi
  sleep 1
done

docker exec "$container" createdb -U postgres crm_scale
for sql in "${BASE[@]}" "${CORE[@]}"; do
  echo "Applying $sql"
  docker exec -i "$container" psql -X -q -U postgres -d crm_scale -v ON_ERROR_STOP=1 < "$sql" >/dev/null
done
echo "Checking ${SUITES[0]}"
docker exec -i "$container" psql -X -q -U postgres -d crm_scale -v ON_ERROR_STOP=1 < "${SUITES[0]}"
echo 'CRM scale proof passed.'
