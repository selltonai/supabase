#!/usr/bin/env bash
# D1-13 (537) contract: tasks extended for the engine, the old product's columns untouched. A disposable local
# Postgres only; never connects to any deployed environment. Applies 537, its rollback, and 537 twice, checking the
# old table after each.
#   PG_BIN=<dir with initdb, pg_ctl, psql> tests/run-tasks-extended-contract.sh
# On a PC without Postgres: run it in the image as user postgres, the repo mounted read-only at /w:
#   docker run --rm -u postgres --entrypoint bash -v "$PWD":/w:ro public.ecr.aws/supabase/postgres:15.8.1.100 \
#     -c 'cd /w && PG_BIN=/usr/bin bash tests/run-tasks-extended-contract.sh'
set -euo pipefail
export LC_ALL="${LC_ALL:-C}"
cd "$(dirname "$0")/.."
PG_BIN="${PG_BIN:-$(dirname "$(command -v postgres || echo /opt/homebrew/opt/postgresql@15/bin/postgres)")}"
data="$(mktemp -d)"; sock="$(mktemp -d /tmp/pgs.XXXXXX)"; port="${PG_TEST_PORT:-55537}"
trap '"$PG_BIN/pg_ctl" -D "$data" -m immediate stop >/dev/null 2>&1 || true; rm -rf "$data" "$sock"' EXIT
"$PG_BIN/initdb" -D "$data" -U postgres -A trust >/dev/null
"$PG_BIN/pg_ctl" -D "$data" -o "-p $port -k $sock -c listen_addresses=''" -l "$data/server.log" -w start >/dev/null || { cat "$data/server.log"; exit 1; }
run() { "$PG_BIN/psql" -X -q -h "$sock" -p "$port" -U postgres -v ON_ERROR_STOP=1 "$@"; }

M=migrations/next-release
UNCHANGED=tests/tasks-extended-unchanged-assert.sql
for sql in tests/fixtures/tasks-extended-bootstrap.sql \
           $M/537_tasks-extended-for-the-engine.sql $UNCHANGED \
           $M/rollback/537_tasks-extended-for-the-engine.rollback.sql $UNCHANGED tests/tasks-extended-rollback-assert.sql \
           $M/537_tasks-extended-for-the-engine.sql \
           $M/537_tasks-extended-for-the-engine.sql $UNCHANGED; do
  echo "Applying $sql"
  # One transaction per file, as the migration runner applies them (SET LOCAL needs it).
  run -1 -f "$sql" | { grep -E "^D1-1[03]" || true; }
done
echo "Checking tests/tasks-extended-contract.sql"
run -f tests/tasks-extended-contract.sql
echo 'D1-13 tasks extended contract passed.'
