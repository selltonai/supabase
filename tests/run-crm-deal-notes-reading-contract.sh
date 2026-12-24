#!/usr/bin/env bash
# 573 the notes of a deal read once (CONTRACT_CRM_DEAL_NOTES_2026_12_23.md). A disposable
# database only; never connects to any deployed environment. The stage stack is the manifest from 456 on, as the stage
# box applies it, minus the numbers the fixtures cannot carry (billing, the engine, storage: SKIP), then the suite.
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
SKIP=" 522 530 531 532 543 548 549 550 551 554 555 567 569 575 "
mapfile -t STACK < <(awk 'NF && $0 !~ /^#/' operations/hetzner-migrations/deploy-manifest.txt \
  | sed -n '/\/456_/,$p' | while read -r f; do n=$(basename "$f" | cut -c1-3); [[ "$SKIP" == *" $n "* ]] || echo "$f"; done)
SUITES=(
  tests/crm-deal-notes-reading-contract.sql
  tests/crm-deal-notes-reading-scale.sql
)

container="sellton-crm-deal-notes-$$"
trap 'docker rm -f "$container" >/dev/null 2>&1 || true' EXIT
docker run --rm -d --name "$container" -e POSTGRES_HOST_AUTH_METHOD=trust postgres:15-alpine >/dev/null
for _ in $(seq 1 60); do
  if docker exec "$container" pg_isready -U postgres >/dev/null 2>&1; then break; fi
  sleep 1
done

db=notes
docker exec "$container" createdb -U postgres "$db"
for sql in "${BASE[@]}" "${STACK[@]}"; do
  case "$sql" in
    */520_*) docker exec -i "$container" psql -X -q -U postgres -d "$db" -v ON_ERROR_STOP=1 < tests/fixtures/companies-by-hand-scope-before.sql >/dev/null ;;
    */521_*) docker exec -i "$container" psql -X -q -U postgres -d "$db" -v ON_ERROR_STOP=1 < tests/fixtures/crm-company-data-bootstrap.sql >/dev/null ;;
    */524_*) docker exec -i "$container" psql -X -q -U postgres -d "$db" -v ON_ERROR_STOP=1 < tests/fixtures/crm-owner-cut1-bootstrap.sql >/dev/null ;;
    */574_*) docker exec -i "$container" psql -X -q -U postgres -d "$db" -v ON_ERROR_STOP=1 <<< 'CREATE OR REPLACE FUNCTION public.update_updated_at_column() RETURNS trigger LANGUAGE plpgsql AS $$ BEGIN NEW.updated_at := now(); RETURN NEW; END; $$;' >/dev/null ;;   # the shared trigger function (release_1.0.0)
  esac
  docker exec -i "$container" psql -X -q -U postgres -d "$db" -v ON_ERROR_STOP=1 < "$sql" >/dev/null
done
for suite in "${SUITES[@]}"; do
  docker exec -i "$container" psql -X -q -U postgres -d "$db" -v ON_ERROR_STOP=1 < "$suite"
done
