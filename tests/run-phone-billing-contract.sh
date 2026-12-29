#!/usr/bin/env bash
# Migration 569 (phone billing Z1 to Z5): a disposable local Postgres only; never connects to any deployed environment.
# The setup of run-payment-lock-contract.sh, then 530, 531 and 532, the phone bootstrap, 569 twice (it must be
# re-runnable), its contract, the rollback against the schema before 569, then 569 again.
# PG_BIN, PG_TEST_PORT and PG_TEST_DIR may be set, as in run-payment-lock-contract.sh.
set -euo pipefail
export LC_ALL="${LC_ALL:-C}"
cd "$(dirname "$0")/.."
PG_BIN="${PG_BIN:-$(dirname "$(command -v postgres || echo /opt/homebrew/opt/postgresql@15/bin/postgres)")}"
port="${PG_TEST_PORT:-55569}"
base="${PG_TEST_DIR:-${TMPDIR:-/tmp}}"
data="$(mktemp -d "$base/pgd.XXXX")"
if command -v cygpath >/dev/null 2>&1; then
  host=127.0.0.1; sock=""
  server_opts="-p $port -c listen_addresses=127.0.0.1"
else
  sock="$(mktemp -d /tmp/pgs.XXXX)"; host="$sock"
  server_opts="-p $port -k $sock -c listen_addresses=''"
fi
trap '"$PG_BIN/pg_ctl" -D "$data" -m immediate stop >/dev/null 2>&1 || true; rm -rf "$data" ${sock:+"$sock"}' EXIT
"$PG_BIN/initdb" -D "$data" -U postgres -A trust >/dev/null
"$PG_BIN/pg_ctl" -D "$data" -o "$server_opts" -l "$data/server.log" -w start >/dev/null || { cat "$data/server.log"; exit 1; }
psql_() { "$PG_BIN/psql" -X -q -h "$host" -p "$port" -U postgres -v ON_ERROR_STOP=1 "$@"; }
export PGCLIENTENCODING=UTF8
run() {
  echo "Checking $1"
  psql_ --single-transaction -f "$1"
}

run tests/fixtures/package-activation-bootstrap.sql
run tests/fixtures/payment-lock-bootstrap.sql
run migrations/release_1.2.0/307_create_activation_fees.sql
run migrations/next-release/422_backoffice-cs-agent-core.sql
run migrations/next-release/427_backoffice-cs-agent-commercial.sql
run migrations/next-release/428_backoffice-cs-agent-deletion.sql
run migrations/next-release/446_billing-v2-cycle-charges.sql
run migrations/next-release/453_billing-packages-and-codes.sql
run migrations/next-release/454_package-activation-functions.sql
run migrations/next-release/530_payment-lock-and-grants.sql
run migrations/next-release/531_lock-new-workspaces-always.sql
run migrations/next-release/532_free-workspaces-and-staff-domains.sql
run tests/fixtures/phone-billing-bootstrap.sql
psql_ -c 'CREATE TABLE contract_fixture.schema_before AS SELECT * FROM contract_fixture.schema_items'
run migrations/next-release/569_phone-billing-start-grant-and-state.sql
run migrations/next-release/569_phone-billing-start-grant-and-state.sql
echo 'Checking tests/phone-billing-contract.sql'
psql_ -f tests/phone-billing-contract.sql >/dev/null

echo 'Checking two sign-ups of one person at once: one grant'
psql_ >/dev/null <<'SQL'
INSERT INTO public.organization (id, name, signup_source) VALUES
  ('org_569racexxxxxxxxxxxxxxxxxxA', 'Race A', 'mobile'), ('org_569racexxxxxxxxxxxxxxxxxxB', 'Race B', 'mobile');
SQL
psql_ -At -c BEGIN -c "SELECT public.start_phone_grant('org_569racexxxxxxxxxxxxxxxxxxA', 'user_race', 'race@phone.io')" -c 'SELECT pg_sleep(1.5)' -c COMMIT > "$data/a" &
pid=$!; sleep 0.5
psql_ -At -c "SELECT public.start_phone_grant('org_569racexxxxxxxxxxxxxxxxxxB', 'user_race', 'race@phone.io')" > "$data/b"
wait "$pid"
grep -q '"already_given"' "$data/b" || { echo "two grants for one person: $(cat "$data/b")"; exit 1; }
test "$(psql_ -At -c "SELECT count(*) FROM public.workspace_allowances WHERE dedupe_key = 'phone-start:user_race'" | tr -d '\r')" = 1 || { echo 'two allowances for one person'; exit 1; }

run migrations/next-release/rollback/569_phone-billing-start-grant-and-state.rollback.sql
psql_ <<'SQL'
DO $$
DECLARE extra text; missing text;
BEGIN
  SELECT string_agg(kind || ' ' || item, '; ') INTO extra
    FROM (SELECT * FROM contract_fixture.schema_items EXCEPT SELECT * FROM contract_fixture.schema_before) s;
  SELECT string_agg(kind || ' ' || item, '; ') INTO missing
    FROM (SELECT * FROM contract_fixture.schema_before EXCEPT SELECT * FROM contract_fixture.schema_items) s;
  IF extra IS NOT NULL THEN RAISE EXCEPTION 'the rollback left: %', extra; END IF;
  IF missing IS NOT NULL THEN RAISE EXCEPTION 'the rollback removed: %', missing; END IF;
  IF EXISTS (SELECT 1 FROM public.billing_settings WHERE key = 'phone_start_grant_usd') THEN
    RAISE EXCEPTION 'the rollback left the billing setting';
  END IF;
END $$;
SQL
echo 'Checking the rollback: passed'
run migrations/next-release/569_phone-billing-start-grant-and-state.sql
echo 'Phone billing contract passed.'
