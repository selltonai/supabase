#!/usr/bin/env bash
# D1-28: stage's schema as one SQL file that loads into an empty Supabase Postgres, for test suites that need what stage
# really is (the engine's pg suite: its builder cannot replay the manifest from full_schema.sql, GAP-1062).
#
#   operations/schema-dumps/dump-stage-schema.sh [<migration.sql> ...]
#
# 1. Reads stage's schema over SSH (pg_dump --schema-only: no rows; read-only on stage).
# 2. Loads it into a local, throwaway supabase/postgres container, then applies the given migrations there in order
#    (for a migration that is merged but not yet on stage). Nothing is applied to any real database.
# 3. Dumps the local copy and writes operations/schema-dumps/stage-schema.sql: the extensions and auth helpers the
#    schema needs, then public, sellton and sellton_internal (no owners; grants kept). Refuses to write a file that
#    looks like it holds a key or a token.
#
# Needs: Docker, and SSH to supa-backoffice-stage (49.12.253.93) through an agent, as operations/hetzner-migrations does.
set -Eeuo pipefail
cd "$(dirname "$0")/../.."

HOST=${STAGE_SSH:-root@49.12.253.93}
IMAGE=public.ecr.aws/supabase/postgres:15.8.1.100   # stage's version
OUT=operations/schema-dumps/stage-schema.sql
SCHEMAS=(-n public -n sellton -n sellton_internal)  # sellton_migrations (the runner's ledger) stays private
C=sellton-stage-schema-$$
work=$(mktemp -d)
trap 'docker rm -f "$C" >/dev/null 2>&1 || true; rm -rf "$work"' EXIT

for f in "$@"; do [[ -f "$f" ]] || { echo "no such file: $f" >&2; exit 2; }; done

echo "reading stage's schema from $HOST" >&2
ssh -o BatchMode=yes "$HOST" "docker exec supabase-stage-db pg_dump -U supabase_admin -d postgres --schema-only --no-owner ${SCHEMAS[*]}" > "$work/stage.sql"
ssh -o BatchMode=yes "$HOST" "docker exec supabase-stage-db psql -X -At -U supabase_admin -d postgres -c \"select 'CREATE EXTENSION IF NOT EXISTS \\\"' || e.extname || '\\\" WITH SCHEMA \\\"' || n.nspname || '\\\";' from pg_extension e join pg_namespace n on n.oid = e.extnamespace where e.extname not in ('plpgsql', 'pg_cron', 'pg_net', 'supabase_vault', 'pg_graphql', 'pg_stat_statements', 'pgjwt') order by e.extname\"" > "$work/extensions.sql"
commit=$(git rev-parse --short HEAD)
# pg_dump -n writes CREATE SCHEMA for each named schema; public is always there
sed -i -E 's/^CREATE SCHEMA ([a-z_]+);$/CREATE SCHEMA IF NOT EXISTS \1;/' "$work/stage.sql"

cat > "$work/prelude.sql" <<'SQL'
SET check_function_bodies = false;
CREATE SCHEMA IF NOT EXISTS extensions;
CREATE SCHEMA IF NOT EXISTS auth;
-- supabase/postgres grants every new table, sequence and function in public to the API roles. The dump's grants are
-- written against Postgres' built-in defaults (it revokes from PUBLIC, never from anon), so without this a loaded copy
-- lets anon and authenticated run functions stage keeps to service_role. Start from none; the dump grants what stage
-- grants, and sets stage's default privileges again at its end.
DO $$
DECLARE r text; k text;
BEGIN
  FOREACH r IN ARRAY ARRAY['supabase_admin', 'postgres'] LOOP
    CONTINUE WHEN NOT EXISTS (SELECT 1 FROM pg_roles WHERE rolname = r);
    FOREACH k IN ARRAY ARRAY['TABLES', 'SEQUENCES', 'FUNCTIONS'] LOOP
      EXECUTE format('ALTER DEFAULT PRIVILEGES FOR ROLE %I IN SCHEMA public REVOKE ALL ON %s FROM anon, authenticated, service_role, postgres', r, k);
    END LOOP;
  END LOOP;
END;
$$;
SQL
cat "$work/extensions.sql" >> "$work/prelude.sql"
cat >> "$work/prelude.sql" <<'SQL'
-- auth's three helpers as Supabase Auth makes them (stage's bodies); the policies and functions of public call them
CREATE OR REPLACE FUNCTION auth.uid() RETURNS uuid LANGUAGE sql STABLE AS $$
  SELECT coalesce(nullif(current_setting('request.jwt.claim.sub', true), ''),
                  (nullif(current_setting('request.jwt.claims', true), '')::jsonb ->> 'sub'))::uuid
$$;
CREATE OR REPLACE FUNCTION auth.role() RETURNS text LANGUAGE sql STABLE AS $$
  SELECT coalesce(nullif(current_setting('request.jwt.claim.role', true), ''),
                  (nullif(current_setting('request.jwt.claims', true), '')::jsonb ->> 'role'))::text
$$;
CREATE OR REPLACE FUNCTION auth.jwt() RETURNS jsonb LANGUAGE sql STABLE AS $$
  SELECT coalesce(nullif(current_setting('request.jwt.claim', true), ''),
                  nullif(current_setting('request.jwt.claims', true), ''))::jsonb
$$;
SQL

echo "loading it into a local copy ($IMAGE)" >&2
docker run --rm -d --name "$C" -e POSTGRES_PASSWORD=local-copy-only "$IMAGE" >/dev/null
run() { docker exec -i -e PGPASSWORD=local-copy-only "$C" psql -X -q -h localhost -U supabase_admin -d postgres -v ON_ERROR_STOP=1 "$@"; }
ready=0; for _ in $(seq 1 120); do
  if run -c 'select 1' >/dev/null 2>&1; then ready=$((ready + 1)); [[ $ready -ge 3 ]] && break; else ready=0; fi; sleep 1
done
run < "$work/prelude.sql" >/dev/null
run < "$work/stage.sql" >/dev/null
applied=()
for f in "$@"; do
  run --single-transaction < "$f" >/dev/null
  applied+=("$(basename "$f")")
  echo "applied on the local copy: $f" >&2
done

docker exec -e PGPASSWORD=local-copy-only "$C" pg_dump -h localhost -U supabase_admin -d postgres --schema-only --no-owner "${SCHEMAS[@]}" > "$work/copy.sql"
sed -i -E 's/^CREATE SCHEMA ([a-z_]+);$/CREATE SCHEMA IF NOT EXISTS \1;/' "$work/copy.sql"

if grep -q -E 'eyJ[A-Za-z0-9_-]{20,}|sk-[A-Za-z0-9]{20,}|-----BEGIN [A-Z ]*PRIVATE KEY' "$work/copy.sql"; then
  echo "refused: the dump holds something that looks like a key or a token" >&2; exit 1
fi

{
  echo "-- Stage's schema (supa-backoffice-stage), written by operations/schema-dumps/dump-stage-schema.sh on $(date -u +%F) at supabase $commit."
  echo "-- No rows. Schemas public, sellton, sellton_internal; no owners; grants kept. Loads into an empty supabase/postgres"
  echo "-- (15.8 or later): the extensions and auth helpers first, then the dump."
  if [[ ${#applied[@]} -gt 0 ]]; then echo "-- Applied on top of stage before the dump (merged, not on stage yet): ${applied[*]}"; fi
  echo
  cat "$work/prelude.sql"
  echo
  cat "$work/copy.sql"
} > "$OUT"
echo "wrote $OUT ($(grep -c '^CREATE TABLE' "$OUT") tables)" >&2
