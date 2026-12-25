#!/usr/bin/env bash
# 554 (GAP-701 point 3: billing records survive a workspace delete) on stage's schema (operations/schema-dumps/
# stage-schema.sql): 554, its rollback, 554 twice, then the contract; and in a second database 554, an orphan, the
# rollback and its checks. A disposable container only; never connects to any deployed environment.
set -euo pipefail
cd "$(dirname "$0")/.."

IMAGE=public.ecr.aws/supabase/postgres:15.8.1.100   # stage's version
M=migrations/next-release/554_billing-records-survive-workspace-delete.sql
R=migrations/next-release/rollback/554_billing-records-survive-workspace-delete.rollback.sql
container="sellton-billing-554-$$"
trap 'docker rm -f "$container" >/dev/null 2>&1 || true' EXIT
docker run --rm -d --name "$container" -e POSTGRES_PASSWORD=local-test-only "$IMAGE" >/dev/null
run() { docker exec -i -e PGPASSWORD=local-test-only "$container" psql -X -q -h localhost -U supabase_admin -v ON_ERROR_STOP=1 "$@"; }
ready=0; for _ in $(seq 1 120); do
  if run -d postgres -c 'select 1' >/dev/null 2>&1; then ready=$((ready + 1)); [[ $ready -ge 3 ]] && break; else ready=0; fi; sleep 1
done
apply() { (echo 'BEGIN;'; cat "$2"; echo 'COMMIT;') | run -d "$1" >/dev/null; }

for db in billing_a billing_b; do
  run -d postgres -c "CREATE DATABASE $db" >/dev/null
  run -d "$db" < operations/schema-dumps/stage-schema.sql >/dev/null 2>&1
done

apply billing_a "$M"; apply billing_a "$R"; apply billing_a "$M"; apply billing_a "$M"
echo 'Checking tests/billing-records-survive-contract.sql'
run -d billing_a < tests/billing-records-survive-contract.sql

# The lock the key took: a delete of the workspace waits for an open transaction that wrote a billing row for it
echo 'Checking the workspace row lock (two sessions)'
run -d billing_a -c "INSERT INTO public.organization (id, name) VALUES ('org_l554', 'L')" >/dev/null
run -d billing_a -c "BEGIN; INSERT INTO public.billing_customers (organization_id) VALUES ('org_l554'); SELECT pg_sleep(4); ROLLBACK;" >/dev/null &
writer=$!
sleep 2
if out=$(run -d billing_a -c "SET lock_timeout = '1s'; DELETE FROM public.organization WHERE id = 'org_l554'" 2>&1); then
  echo "failed: the workspace was deleted under an open billing write" >&2; exit 1
fi
grep -q 'lock timeout' <<<"$out" || { echo "failed: unexpected error: $out" >&2; exit 1; }
wait "$writer"
run -d billing_a -c "DELETE FROM public.organization WHERE id = 'org_l554'" >/dev/null
echo 'the delete waited for the billing write, then went: passed'

apply billing_b "$M"
run -d billing_b -c "INSERT INTO public.organization (id, name) VALUES ('org_r554_gone', 'G');
  INSERT INTO public.billing_invoices (organization_id, period_start, period_end) VALUES ('org_r554_gone', now(), now());
  DELETE FROM public.organization WHERE id = 'org_r554_gone';" >/dev/null
apply billing_b "$R"
echo 'Checking tests/billing-records-survive-rollback.sql'
run -d billing_b < tests/billing-records-survive-rollback.sql
echo '554 billing records survive contract passed.'
