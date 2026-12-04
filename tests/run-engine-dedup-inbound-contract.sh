#!/usr/bin/env bash
# D1-10 (536) contract: the dedup key on engine_actions and inbound_events. A disposable local Postgres only; never
# connects to any deployed environment. Applies 442 and 444 as they are, then 536, its rollback, and 536 twice.
#   PG_BIN=<dir with initdb, pg_ctl, psql> tests/run-engine-dedup-inbound-contract.sh
# On a PC without Postgres: run it in the image as user postgres, the repo mounted read-only at /w:
#   docker run --rm -u postgres --entrypoint bash -v "$PWD":/w:ro public.ecr.aws/supabase/postgres:15.8.1.100 \
#     -c 'cd /w && PG_BIN=/usr/bin bash tests/run-engine-dedup-inbound-contract.sh'
set -euo pipefail
export LC_ALL="${LC_ALL:-C}"
cd "$(dirname "$0")/.."
PG_BIN="${PG_BIN:-$(dirname "$(command -v postgres || echo /opt/homebrew/opt/postgresql@15/bin/postgres)")}"
data="$(mktemp -d)"; sock="$(mktemp -d /tmp/pgs.XXXXXX)"; port="${PG_TEST_PORT:-55536}"
trap '"$PG_BIN/pg_ctl" -D "$data" -m immediate stop >/dev/null 2>&1 || true; rm -rf "$data" "$sock"' EXIT
"$PG_BIN/initdb" -D "$data" -U postgres -A trust >/dev/null
"$PG_BIN/pg_ctl" -D "$data" -o "-p $port -k $sock -c listen_addresses=''" -l "$data/server.log" -w start >/dev/null || { cat "$data/server.log"; exit 1; }
run() { "$PG_BIN/psql" -X -q -h "$sock" -p "$port" -U postgres -v ON_ERROR_STOP=1 "$@"; }

M=migrations/next-release
for sql in tests/fixtures/engine-dedup-inbound-bootstrap.sql \
           $M/442_engine-tables.sql \
           $M/444_engine-state-tables.sql \
           $M/536_engine-dedup-key-and-inbound-events.sql \
           $M/rollback/536_engine-dedup-key-and-inbound-events.rollback.sql \
           tests/engine-dedup-inbound-rollback-assert.sql \
           $M/536_engine-dedup-key-and-inbound-events.sql \
           $M/536_engine-dedup-key-and-inbound-events.sql; do
  echo "Applying $sql"
  # One transaction per file, as the migration runner applies them (SET LOCAL needs it).
  run -1 -f "$sql" | { grep -E "^D1-1[03]" || true; }
done
echo "Checking tests/engine-dedup-inbound-contract.sql"
run -f tests/engine-dedup-inbound-contract.sql
echo 'D1-10 dedup and inbound contract passed.'
