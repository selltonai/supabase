#!/usr/bin/env bash
# Migration 573 (public_holidays, workspace_days_off, holiday settings): a disposable local Postgres only; never connects to any deployed environment.
set -euo pipefail
export LC_ALL="${LC_ALL:-C}"
cd "$(dirname "$0")/.."
PG_BIN="${PG_BIN:-$(dirname "$(command -v postgres || echo /opt/homebrew/opt/postgresql@15/bin/postgres)")}"
data="$(mktemp -d)"; sock="$(mktemp -d /tmp/pgs.XXXX)"; port="${PG_TEST_PORT:-55473}"
trap '"$PG_BIN/pg_ctl" -D "$data" -m immediate stop >/dev/null 2>&1 || true; rm -rf "$data" "$sock"' EXIT
"$PG_BIN/initdb" -D "$data" -U postgres -A trust >/dev/null
"$PG_BIN/pg_ctl" -D "$data" -o "-p $port -k $sock -c listen_addresses=''" -l "$data/server.log" -w start >/dev/null || { cat "$data/server.log"; exit 1; }
# 573 twice: it must be safe to re-run. Each migration file runs in one transaction, as the migration runner does.
# Then the rollback, then 573 again.
for sql in tests/fixtures/public-holidays-days-off-bootstrap.sql \
           migrations/next-release/573_public-holidays-and-workspace-days-off.sql \
           migrations/next-release/573_public-holidays-and-workspace-days-off.sql \
           tests/public-holidays-days-off-contract.sql \
           migrations/next-release/rollback/573_public-holidays-and-workspace-days-off.rollback.sql \
           migrations/next-release/573_public-holidays-and-workspace-days-off.sql \
           tests/public-holidays-days-off-contract.sql; do
  echo "Checking $sql"
  case "$sql" in
    migrations/*) "$PG_BIN/psql" -X -q -h "$sock" -p "$port" -U postgres -v ON_ERROR_STOP=1 -1 -f "$sql" ;;
    *)            "$PG_BIN/psql" -X -q -h "$sock" -p "$port" -U postgres -v ON_ERROR_STOP=1 -f "$sql" ;;
  esac
done
echo 'public_holidays and workspace_days_off contract (573) passed.'
