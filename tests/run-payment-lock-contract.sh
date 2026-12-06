#!/usr/bin/env bash
# Migration 530: a disposable local Postgres only; never connects to any deployed environment.
# Applies the package bootstrap, 453 and 454, then 530 twice (it must be re-runnable), its contract, two sessions at
# once, the rollback against the schema before 530, then 530 again.
# PG_BIN, PG_TEST_PORT and PG_TEST_DIR may be set, as in run-package-activation-contract.sh.
set -euo pipefail
export LC_ALL="${LC_ALL:-C}"
cd "$(dirname "$0")/.."
PG_BIN="${PG_BIN:-$(dirname "$(command -v postgres || echo /opt/homebrew/opt/postgresql@15/bin/postgres)")}"
port="${PG_TEST_PORT:-55530}"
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
psql_ -c 'CREATE TABLE contract_fixture.schema_before AS SELECT * FROM contract_fixture.schema_items'
run migrations/next-release/530_payment-lock-and-grants.sql
run migrations/next-release/530_payment-lock-and-grants.sql
run migrations/next-release/532_free-workspaces-and-staff-domains.sql
run migrations/next-release/532_free-workspaces-and-staff-domains.sql
echo 'Checking tests/payment-lock-contract.sql'
psql_ -f tests/payment-lock-contract.sql >/dev/null

echo 'Checking two sessions at once: one grant code for two workspaces; a card and the end of a Grant'
psql_ >/dev/null <<'SQL'
INSERT INTO public.organization (id, name, payment_lock) VALUES ('r_1', 'R1', 'not_paid'), ('r_2', 'R2', 'not_paid'), ('r_3', 'R3', 'not_paid');
INSERT INTO public.package_codes (code, kind, grant_usd, validity_days, price_usd, email_domain, expires_at, created_by)
VALUES ('G-RACE', 'grant', 10, 5, 0, 'race.io', now() + interval '3 days', 's');
SELECT public.start_workspace_grant('r_3', 10, 5, 'x', 'a', 'race3', true);
INSERT INTO public.billing_customers (organization_id, stripe_payment_method_id) VALUES ('r_3', 'pm_race');
SQL
psql_ -At -c BEGIN -c "SELECT public.redeem_package_code('G-RACE', 'r_1', 'a@race.io', 'u')" -c 'SELECT pg_sleep(1.5)' -c COMMIT > "$data/a" &
pid=$!; sleep 0.5
psql_ -At -c "SELECT public.redeem_package_code('G-RACE', 'r_2', 'b@race.io', 'u')" > "$data/b"
wait "$pid"
grep -q '"used"' "$data/b" || { echo "two redemptions: $(cat "$data/b")"; exit 1; }
psql_ -At -c BEGIN -c "SELECT public.payment_lock_card_added('r_3')" -c 'SELECT pg_sleep(1.5)' -c COMMIT > /dev/null &
pid=$!; sleep 0.5
psql_ -At -c "SELECT public.end_workspace_grant((SELECT id FROM public.workspace_allowances WHERE organization_id = 'r_3'), 'spent', 'job', 10)" > /dev/null
wait "$pid"
test "$(psql_ -At -c "SELECT coalesce(payment_lock, 'open') FROM public.organization WHERE id = 'r_3'" | tr -d '\r')" = open || { echo 'a card and the end at once left a lock'; exit 1; }

run migrations/next-release/rollback/532_free-workspaces-and-staff-domains.rollback.sql
run migrations/next-release/rollback/530_payment-lock-and-grants.rollback.sql
run migrations/next-release/454_package-activation-functions.sql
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
END $$;
SQL
echo 'Checking the rollback: passed'
run migrations/next-release/530_payment-lock-and-grants.sql
run migrations/next-release/532_free-workspaces-and-staff-domains.sql
echo 'Checking 531: every new sign-up is locked, with no setting'
run migrations/next-release/531_lock-new-workspaces-always.sql
run migrations/next-release/531_lock-new-workspaces-always.sql
psql_ <<'SQL'
DO $$ BEGIN
  INSERT INTO public.billing_settings (key, value, unit) VALUES ('lock_new_workspaces', 0, 'count') ON CONFLICT (key) DO UPDATE SET value = 0;
  INSERT INTO public.organization (id, name) VALUES ('org_531xxxxxxxxxxxxxxxxxxxxxA', 'Locked anyway'), ('org_sim_531', 'Test id');
  INSERT INTO public.organization (id, name, signup_source) VALUES ('org_531xxxxxxxxxxxxxxxxxxxxxB', 'Phone', 'mobile');
  IF (SELECT payment_lock FROM public.organization WHERE id = 'org_531xxxxxxxxxxxxxxxxxxxxxA') IS DISTINCT FROM 'not_paid'
     OR (SELECT payment_lock FROM public.organization WHERE id = 'org_531xxxxxxxxxxxxxxxxxxxxxB') IS DISTINCT FROM 'not_paid'
     OR (SELECT payment_lock FROM public.organization WHERE id = 'org_sim_531') IS NOT NULL THEN
    RAISE EXCEPTION '531: a new sign-up was not locked, or a test id was';
  END IF;
END $$;
SQL
run migrations/next-release/rollback/531_lock-new-workspaces-always.rollback.sql
run migrations/next-release/531_lock-new-workspaces-always.sql
echo 'Payment lock contract passed.'
