#!/usr/bin/env bash
# 567 (GAP-701b: sixteen tables go with their workspace) on stage's schema (operations/schema-dumps/stage-schema.sql):
# 567, its rollback, 567 twice, then the contract; and in a second database an orphan, 567 (its key stays NOT VALID),
# the orphan checks, the rollback and its checks. A disposable container only; never connects to any deployed
# environment.
set -euo pipefail
cd "$(dirname "$0")/.."

IMAGE=public.ecr.aws/supabase/postgres:15.8.1.100   # stage's version
M=migrations/next-release/567_workspace-delete-cascades-sixteen-tables.sql
R=migrations/next-release/rollback/567_workspace-delete-cascades-sixteen-tables.rollback.sql
container="sellton-cascades-567-$$"
trap 'docker rm -f "$container" >/dev/null 2>&1 || true' EXIT
docker run --rm -d --name "$container" -e POSTGRES_PASSWORD=local-test-only "$IMAGE" >/dev/null
run() { docker exec -i -e PGPASSWORD=local-test-only "$container" psql -X -q -h localhost -U supabase_admin -v ON_ERROR_STOP=1 "$@"; }
ready=0; for _ in $(seq 1 120); do
  if run -d postgres -c 'select 1' >/dev/null 2>&1; then ready=$((ready + 1)); [[ $ready -ge 3 ]] && break; else ready=0; fi; sleep 1
done
apply() { (echo 'BEGIN;'; cat "$2"; echo 'COMMIT;') | run -d "$1" >/dev/null; }

for db in cascades_a cascades_b; do
  run -d postgres -c "CREATE DATABASE $db" >/dev/null
  run -d "$db" < operations/schema-dumps/stage-schema.sql >/dev/null 2>&1
done

apply cascades_a "$M"; apply cascades_a "$R"; apply cascades_a "$M"; apply cascades_a "$M"
echo 'Checking tests/workspace-delete-cascades-contract.sql'
run -d cascades_a < tests/workspace-delete-cascades-contract.sql

run -d cascades_b -c "INSERT INTO public.organization (id, name) VALUES ('org_o567_gone', 'G');
  INSERT INTO public.invitation_metadata (invitation_id, organization_id, email_address) VALUES ('inv_o_gone', 'org_o567_gone', 'g@example.test');
  DELETE FROM public.organization WHERE id = 'org_o567_gone';" >/dev/null
apply cascades_b "$M"
echo 'Checking tests/workspace-delete-cascades-orphan.sql'
run -d cascades_b < tests/workspace-delete-cascades-orphan.sql
apply cascades_b "$R"
echo 'Checking tests/workspace-delete-cascades-rollback.sql'
run -d cascades_b < tests/workspace-delete-cascades-rollback.sql
echo '567 workspace delete cascades contract passed.'
