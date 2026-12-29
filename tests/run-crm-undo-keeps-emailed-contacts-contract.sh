#!/usr/bin/env bash
# 553 (D1-28: an import's undo keeps a person somebody was emailed from) on 521's build, with the undo suites of 521, 519, 518, 515
# and 485 on it, and 553's rollback. Pass --without-553 to see the new suite fail on 521 alone (GAP-1062 reproduced).
# A disposable database only; never connects to any deployed environment.
set -euo pipefail
cd "$(dirname "$0")/.."

BASE=(
  tests/fixtures/crm-core-bootstrap.sql
  tests/fixtures/crm-import-bootstrap.sql
  tests/fixtures/crm-connector-bootstrap.sql
  tests/fixtures/crm-notes-bootstrap.sql
  tests/fixtures/crm-signals-scope-bootstrap.sql
  migrations/release_1.3.0/349_crm-deals-foundation.sql
  tests/fixtures/crm-source-event-key-bootstrap.sql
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
  migrations/next-release/480_crm-jobs-queue.sql
  migrations/next-release/481_crm-connections-runs-cursors.sql
  migrations/next-release/482_crm-staging-links-resolver.sql
  migrations/next-release/483_crm-imports.sql
  migrations/next-release/485_crm-csv-import-deals-and-undo.sql
  migrations/next-release/474_crm-sync-guard.sql
  migrations/next-release/466_crm-next-nurture-claim.sql
  migrations/next-release/486_crm-deal-files.sql
  migrations/next-release/471_crm-pipeline-nurture-prefs.sql
  migrations/next-release/467_crm-deal-records.sql
  migrations/next-release/473_crm-board-writes.sql
  migrations/next-release/501_crm-pipedrive-users-maps-connect.sql
  migrations/next-release/502_crm-pipedrive-outbox-webhooks-audit.sql
  migrations/next-release/503_crm-connector-pull.sql
  migrations/next-release/504_crm-sync-guard-fixes.sql
  migrations/next-release/505_crm-providers.sql
  migrations/next-release/506_crm-webhooks.sql
  migrations/next-release/507_crm-universal-layer.sql
  migrations/next-release/508_crm-opt-out-addresses.sql
  migrations/next-release/441_brain-signals-finished-plays-scope.sql
  migrations/next-release/509_signals-scope-imported-deals.sql
  migrations/next-release/510_crm-app-fixes.sql
  migrations/next-release/515_crm-file-import-recovery.sql
  migrations/next-release/518_crm-import-undo-and-closed-deals.sql
  migrations/next-release/519_crm-import-undo-same-file.sql
  tests/fixtures/companies-by-hand-bootstrap.sql
  tests/fixtures/companies-by-hand-scope-before.sql
  migrations/next-release/520_companies-by-hand-queue-and-watch.sql
  tests/fixtures/crm-company-data-bootstrap.sql
  migrations/next-release/521_crm-import-company-data.sql
  tests/fixtures/campaign-emails-bootstrap.sql
)
M553=(
  migrations/next-release/553_crm-undo-keeps-emailed-contacts.sql
  migrations/next-release/rollback/553_crm-undo-keeps-emailed-contacts.rollback.sql
  migrations/next-release/553_crm-undo-keeps-emailed-contacts.sql
  migrations/next-release/553_crm-undo-keeps-emailed-contacts.sql
)
if [[ "${1:-}" == "--without-553" ]]; then M553=(); fi
SUITES=(
  tests/crm-undo-keeps-emailed-contacts-contract.sql
  tests/crm-import-company-data-contract.sql
  tests/crm-import-undo-same-file-contract.sql
  tests/crm-import-undo-contract.sql
  tests/crm-import-undo-locks.sql
  tests/crm-import-repeats-random.sql
  tests/crm-import-recovery-contract.sql
  tests/crm-csv-import-contract.sql
)

container="sellton-crm-undo-keeps-emailed-$$"
trap 'docker rm -f "$container" >/dev/null 2>&1 || true' EXIT
docker run --rm -d --name "$container" -e POSTGRES_HOST_AUTH_METHOD=trust postgres:15-alpine >/dev/null
for attempt in {1..30}; do
  if docker exec "$container" pg_isready -U postgres >/dev/null 2>&1; then break; fi
  sleep 1
done

n=0
for suite in "${SUITES[@]}"; do
  n=$((n + 1))
  db="crm_undo_emailed_$n"
  docker exec "$container" createdb -U postgres "$db"
  for sql in "${BASE[@]}" "${CORE[@]}" "${M553[@]}"; do
    docker exec -i "$container" psql -X -q -U postgres -d "$db" -v ON_ERROR_STOP=1 < "$sql" >/dev/null
  done
  echo "Checking $suite"
  docker exec -i "$container" psql -X -q -U postgres -d "$db" -v ON_ERROR_STOP=1 < "$suite"
done
echo 'D1-28 undo keeps emailed contacts contract (553) passed.'
