#!/usr/bin/env bash
# Migration 545 (outreach_email_suppressions): a disposable local Postgres only; never connects to any deployed environment.
set -euo pipefail
export LC_ALL="${LC_ALL:-C}"
cd "$(dirname "$0")/.."
PG_BIN="${PG_BIN:-$(dirname "$(command -v postgres || echo /opt/homebrew/opt/postgresql@15/bin/postgres)")}"
data="$(mktemp -d)"; sock="$(mktemp -d /tmp/pgs.XXXX)"; port="${PG_TEST_PORT:-55445}"
trap '"$PG_BIN/pg_ctl" -D "$data" -m immediate stop >/dev/null 2>&1 || true; rm -rf "$data" "$sock"' EXIT
"$PG_BIN/initdb" -D "$data" -U postgres -A trust >/dev/null
"$PG_BIN/pg_ctl" -D "$data" -o "-p $port -k $sock -c listen_addresses=''" -l "$data/server.log" -w start >/dev/null || { cat "$data/server.log"; exit 1; }
# 545 twice: it must be safe to re-run. Each migration file runs in one transaction, as the migration runner does.
# Then the rollback, then 545 again.
for sql in tests/fixtures/outreach-email-suppressions-bootstrap.sql \
           migrations/next-release/545_outreach-email-suppressions.sql \
           migrations/next-release/545_outreach-email-suppressions.sql \
           tests/outreach-email-suppressions-contract.sql \
           migrations/next-release/rollback/545_outreach-email-suppressions.rollback.sql \
           migrations/next-release/545_outreach-email-suppressions.sql \
           tests/outreach-email-suppressions-contract.sql; do
  echo "Checking $sql"
  case "$sql" in
    migrations/*) "$PG_BIN/psql" -X -q -h "$sock" -p "$port" -U postgres -v ON_ERROR_STOP=1 -1 -f "$sql" ;;
    *)            "$PG_BIN/psql" -X -q -h "$sock" -p "$port" -U postgres -v ON_ERROR_STOP=1 -f "$sql" ;;
  esac
done
echo 'outreach_email_suppressions contract (545) passed.'
