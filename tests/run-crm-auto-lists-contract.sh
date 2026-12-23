#!/usr/bin/env bash
# 571 automatic CRM lists, build 1 (PLAN_CRM_AUTO_LISTS_2026_12_18.md). A disposable database only; never connects to any
# deployed environment. The stage stack is the manifest from 456 on, as the stage box applies it, minus the
# numbers the box never ran (477 484 487 522 530 531 532), then the suite.
set -euo pipefail
cd "$(dirname "$0")/.."

BASE=(
  tests/fixtures/crm-core-bootstrap.sql
  tests/fixtures/crm-import-bootstrap.sql
  tests/fixtures/crm-connector-bootstrap.sql
  tests/fixtures/crm-signals-scope-bootstrap.sql
  migrations/release_1.3.0/349_crm-deals-foundation.sql
  tests/fixtures/crm-source-event-key-bootstrap.sql
  migrations/release_1.3.0/350_crm-deals-contact-projection.sql
  migrations/release_1.3.0/367_crm-deal-notes-and-stage-reasons.sql
  migrations/next-release/415_crm-deal-goal-and-note-clock.sql
  migrations/next-release/452_deal-hold-and-aged-close.sql
  tests/fixtures/crm-scale-bootstrap.sql
  tests/fixtures/crm-timeline-bootstrap.sql
  tests/fixtures/crm-imported-back-bootstrap.sql
  tests/fixtures/crm-notes-bootstrap.sql
  tests/fixtures/companies-by-hand-bootstrap.sql
  tests/fixtures/crm-signal-notes-bootstrap.sql
  migrations/next-release/441_brain-signals-finished-plays-scope.sql
)
SKIP=" 477 484 487 522 530 531 532 "
mapfile -t STACK < <(awk 'NF && $0 !~ /^#/' operations/hetzner-migrations/deploy-manifest.txt \
  | sed -n '/\/456_/,$p' | while read -r f; do n=$(basename "$f" | cut -c1-3); [[ "$SKIP" == *" $n "* ]] || echo "$f"; done)
SUITES=(
  tests/crm-auto-lists-contract.sql
)

container="sellton-crm-auto-lists-$$"
trap 'docker rm -f "$container" >/dev/null 2>&1 || true' EXIT
docker run --rm -d --name "$container" -e POSTGRES_HOST_AUTH_METHOD=trust postgres:15-alpine >/dev/null
for _ in $(seq 1 60); do
  if docker exec "$container" pg_isready -U postgres >/dev/null 2>&1; then break; fi
  sleep 1
done

db=autolists
docker exec "$container" createdb -U postgres "$db"
for sql in "${BASE[@]}" "${STACK[@]}"; do
  case "$sql" in
    */520_*) docker exec -i "$container" psql -X -q -U postgres -d "$db" -v ON_ERROR_STOP=1 < tests/fixtures/companies-by-hand-scope-before.sql >/dev/null ;;
    */521_*) docker exec -i "$container" psql -X -q -U postgres -d "$db" -v ON_ERROR_STOP=1 < tests/fixtures/crm-company-data-bootstrap.sql >/dev/null ;;
    */524_*) docker exec -i "$container" psql -X -q -U postgres -d "$db" -v ON_ERROR_STOP=1 < tests/fixtures/crm-owner-cut1-bootstrap.sql >/dev/null ;;
    */571_*) docker exec -i "$container" psql -X -q -U postgres -d "$db" -v ON_ERROR_STOP=1 < tests/fixtures/crm-auto-lists-bootstrap.sql >/dev/null ;;
  esac
  docker exec -i "$container" psql -X -q -U postgres -d "$db" -v ON_ERROR_STOP=1 < "$sql" >/dev/null
done
for suite in "${SUITES[@]}"; do
  docker exec -i "$container" psql -X -q -U postgres -d "$db" -v ON_ERROR_STOP=1 < "$suite"
done
