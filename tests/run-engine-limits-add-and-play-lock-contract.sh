#!/usr/bin/env bash
# Migration 533: a disposable local Postgres only; never connects to any deployed environment.
# Applies the bootstrap and the real 444, then 533 twice (it must be re-runnable), its contract, many sessions at once
# (the race lane E saw: no count lost, one holder a play), the rollback against the schema before 533, then 533 again.
# PG_BIN, PG_TEST_PORT and PG_TEST_DIR may be set, as in run-payment-lock-contract.sh. Without a local Postgres, run it
# in the public.ecr.aws/supabase/postgres image as the postgres user with PG_BIN=$(dirname $(command -v postgres)).
set -euo pipefail
export LC_ALL="${LC_ALL:-C}"
cd "$(dirname "$0")/.."
PG_BIN="${PG_BIN:-$(dirname "$(command -v postgres || echo /opt/homebrew/opt/postgresql@15/bin/postgres)")}"
port="${PG_TEST_PORT:-55533}"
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
runq() {  # a migration: its verify query's rows are not shown
  echo "Checking $1"
  psql_ --single-transaction -f "$1" >/dev/null
}
M533=migrations/next-release/533_engine-limits-add-and-play-lock.sql
R533=migrations/next-release/rollback/533_engine-limits-add-and-play-lock.rollback.sql

run tests/fixtures/engine-limits-add-and-play-lock-bootstrap.sql
runq migrations/next-release/444_engine-state-tables.sql
psql_ -c 'CREATE TABLE contract_fixture.schema_before AS SELECT * FROM contract_fixture.schema_items'
runq "$M533"
runq "$M533"
echo 'Checking tests/engine-limits-add-and-play-lock-contract.sql'
psql_ -At -f tests/engine-limits-add-and-play-lock-contract.sql

# The race E-M1e met (B-1060): 8 processes, 50 adds each to one row, each add its own transaction (one RPC each), the
# row new at the start, so the first adds also meet on the insert. Every count must land.
echo 'Checking 8 sessions adding to one row at once: no count lost'
psql_ -c "INSERT INTO public.organization (id, name) VALUES ('org_race', 'Race')"
adds="$data/adds.sql"
{
  echo 'SET ROLE service_role;'
  for _ in $(seq 1 50); do
    echo "SELECT public.engine_limits_add('org_race', '', 'month', '2026-12', '{\"llm_in\": 1, \"llm_out\": 2}');"
  done
} > "$adds"
pids=()
for i in $(seq 1 8); do psql_ -At -f "$adds" > "$data/add.$i" & pids+=("$!"); done
for pid in "${pids[@]}"; do wait "$pid"; done
got="$(psql_ -At -c "SELECT counts::text FROM public.engine_limits WHERE organization_id = 'org_race' AND kind = 'month'" | tr -d '\r')"
test "$got" = '{"llm_in": 400, "llm_out": 800}' || { echo "8 x 50 adds left: $got"; exit 1; }
# Each answer is a count some add left: the last one each session saw grows, and the largest is the total.
best="$(cat "$data"/add.* | sed -n 's/.*"llm_in": \([0-9]*\).*/\1/p' | sort -n | tail -1)"
test "$best" = 400 || { echo "the largest answer was $best"; exit 1; }

echo 'Checking 8 sessions taking one play at once: one holder'
pids=()
for i in $(seq 1 8); do
  psql_ -At -c 'SET ROLE service_role' -c "SELECT public.engine_play_lock('org_race', 'play_race', 'holder_$i', 60)" \
    > "$data/lock.$i" & pids+=("$!")
done
for pid in "${pids[@]}"; do wait "$pid"; done
won="$(cat "$data"/lock.* | grep -c '^t$' || true)"
test "$won" = 1 || { echo "$won holders took the play"; exit 1; }
holder="$(psql_ -At -c "SELECT holder FROM public.engine_play_leases WHERE play_id = 'play_race'" | tr -d '\r')"
grep -q '^t$' "$data/lock.${holder#holder_}" || { echo "the row's holder $holder was not told t"; exit 1; }

echo 'Checking a take while another is still in its transaction: it waits for that one and is refused'
psql_ -At -c BEGIN -c 'SET LOCAL ROLE service_role' -c "SELECT public.engine_play_lock('org_race', 'play_slow', 'a', 60)" \
  -c 'SELECT pg_sleep(1.5)' -c COMMIT > "$data/slow.a" &
pid=$!; sleep 0.5
psql_ -At -c 'SET ROLE service_role' -c "SELECT public.engine_play_lock('org_race', 'play_slow', 'b', 60)" > "$data/slow.b"
wait "$pid"
grep -q '^t$' "$data/slow.a" && grep -q '^f$' "$data/slow.b" || { echo "a: $(cat "$data/slow.a") b: $(cat "$data/slow.b")"; exit 1; }

run "$R533"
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
test "$(psql_ -At -c "SELECT count(*) FROM public.engine_limits WHERE organization_id = 'org_race'" | tr -d '\r')" = 1 \
  || { echo 'the rollback took engine_limits rows'; exit 1; }
echo 'Checking the rollback: passed (444 and its rows as they were)'
run "$R533"
runq "$M533"
runq "$M533"
psql_ -At -c 'SET ROLE service_role' \
  -c "SELECT public.engine_limits_add('org_race', '', 'month', '2026-12', '{\"llm_in\": 1}')->>'llm_in'" \
  -c "SELECT public.engine_play_lock('org_race', 'play_race', 'again', 60)"
echo 'Engine limits add and play lock contract passed.'
