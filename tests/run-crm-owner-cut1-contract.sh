#!/usr/bin/env bash
# 523 and 524 (CRM deal owner, cut 1): the owner order, owner_missing, the account map and who is in touch with whom; the
# suites of the import and the sync on top; then both rollbacks restore 518's, 516's and 521's definitions, and 523 and 524
# apply again. A disposable database only; never connects to any deployed environment.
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
)
OWNER=(
  tests/fixtures/crm-owner-cut1-bootstrap.sql
  migrations/next-release/523_crm-default-owner.sql
  migrations/next-release/524_crm-account-map-and-touches.sql
)
SUITES=(
  tests/crm-owner-cut1-contract.sql
  tests/crm-csv-import-contract.sql
  tests/crm-connector-pull-contract.sql
  tests/crm-import-recovery-contract.sql
  tests/crm-import-undo-same-file-contract.sql
  tests/crm-providers-contract.sql
)
# The definitions 523 replaces, read before it and after both rollbacks.
DEFS="SELECT md5(string_agg(d, '|' ORDER BY d)) FROM (
  SELECT pg_get_functiondef(p.oid) AS d FROM pg_proc p WHERE p.oid IN (
    'public.crm_import_deals(text, uuid, jsonb)'::regprocedure, 'public.crm_sync_deals(text, uuid, uuid, jsonb)'::regprocedure)
  UNION ALL SELECT pg_get_constraintdef(c.oid) FROM pg_constraint c WHERE c.conname = 'crm_sync_issues_kind_check') x"
GONE="SELECT count(*) FROM pg_proc WHERE proname IN ('set_crm_connection_default_owner', 'crm_owner_defaulted_reason',
  'crm_member_touches', 'crm_nurture_contact_of', 'crm_account_map', 'crm_person_touches')
  UNION ALL SELECT count(*) FROM information_schema.columns WHERE column_name = 'default_owner_user_id'"

container="sellton-crm-owner-cut1-$$"
trap 'docker rm -f "$container" >/dev/null 2>&1 || true' EXIT
docker run --rm -d --name "$container" -e POSTGRES_HOST_AUTH_METHOD=trust postgres:15-alpine >/dev/null
for attempt in {1..30}; do
  if docker exec "$container" pg_isready -U postgres >/dev/null 2>&1; then break; fi
  sleep 1
done
q() { docker exec -i "$container" psql -X -q -A -t -U postgres -d "$1" -v ON_ERROR_STOP=1 -c "$2"; }
apply() {   # one transaction, as the deploy runner applies a file, for 523, 524 and their rollbacks (SET LOCAL)
  case "$2" in *52[34]_*) one=-1 ;; *) one= ;; esac
  docker exec -i "$container" psql -X -q -U postgres -d "$1" -v ON_ERROR_STOP=1 $one < "$2" >/dev/null
}

n=0
for suite in "${SUITES[@]}"; do
  n=$((n + 1))
  db="crm_owner_$n"
  docker exec "$container" createdb -U postgres "$db"
  for sql in "${BASE[@]}" "${CORE[@]}" "${OWNER[@]}"; do apply "$db" "$sql"; done
  echo "Checking $suite"
  docker exec -i "$container" psql -X -q -U postgres -d "$db" -v ON_ERROR_STOP=1 < "$suite"
done

echo "Checking the rollbacks"
db="crm_owner_rollback"
docker exec "$container" createdb -U postgres "$db"
for sql in "${BASE[@]}" "${CORE[@]}" tests/fixtures/crm-owner-cut1-bootstrap.sql; do apply "$db" "$sql"; done
before="$(q "$db" "$DEFS")"
apply "$db" migrations/next-release/523_crm-default-owner.sql
apply "$db" migrations/next-release/524_crm-account-map-and-touches.sql
[ "$(q "$db" "$DEFS")" != "$before" ] || { echo "523 changed nothing"; exit 1; }
apply "$db" migrations/next-release/rollback/524_crm-account-map-and-touches.rollback.sql
apply "$db" migrations/next-release/rollback/523_crm-default-owner.rollback.sql
[ "$(q "$db" "$DEFS")" = "$before" ] || { echo "the rollback did not restore 518's, 516's and 521's definitions"; exit 1; }
[ "$(q "$db" "$GONE" | tr -d '[:space:]')" = "00" ] || { echo "the rollback left a function or a column"; exit 1; }
apply "$db" migrations/next-release/523_crm-default-owner.sql
apply "$db" migrations/next-release/524_crm-account-map-and-touches.sql
echo 'CRM owner cut 1 contract passed.'
