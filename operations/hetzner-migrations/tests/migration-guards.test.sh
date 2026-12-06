#!/usr/bin/env bash
# Fails on every migration of 500 and up, and on every rollback of one, that remote-runner.sh would refuse at deploy: transaction
# control, statements that cannot run in a transaction, psql meta-commands. The patterns are read from the runner itself, so they
# cannot differ from it. No database and no Docker.
set -euo pipefail

readonly TEST_DIRECTORY="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
readonly RUNNER="$TEST_DIRECTORY/../remote-runner.sh"
cd "$TEST_DIRECTORY/../../.."

mapfile -t guards < <(sed -nE "s/^[[:space:]]*if grep (-Eiq|-Eq) '(.*)' \"\\\$migration_file\"; then\$/\1 \2/p" "$RUNNER")
[[ ${#guards[@]} -eq 3 ]] || { printf 'Expected three guards in remote-runner.sh, found %d\n' "${#guards[@]}" >&2; exit 1; }

refused() {
  local guard
  for guard in "${guards[@]}"; do
    if grep "${guard%% *}" "${guard#* }" "$1"; then return 0; fi
  done
  return 1
}

# the guards do refuse
probe="$(mktemp)"
trap 'rm -f "$probe"' EXIT
for line in 'BEGIN;' '  commit;' 'ROLLBACK ;' 'Start Transaction;' 'VACUUM crm_jobs;' 'CREATE INDEX CONCURRENTLY i ON t (c);' '\set x 1'; do
  printf 'SELECT 1;\n%s\n' "$line" > "$probe"
  refused "$probe" >/dev/null || { printf 'Not refused: %s\n' "$line" >&2; exit 1; }
done
printf 'DO $$\nBEGIN\n  PERFORM 1;\nEND;\n$$;\n' > "$probe"
if refused "$probe" >/dev/null; then printf 'A DO block was refused\n' >&2; exit 1; fi

mapfile -t files < <(find migrations/next-release migrations/next-release/rollback -maxdepth 1 -name '*.sql' | sort -V \
  | awk -F/ '{ split($NF, part, "_"); if (part[1] ~ /^[0-9]+$/ && part[1] + 0 >= 500) print }')
[[ ${#files[@]} -ge 2 ]] || { printf 'No migration of 500 and up found\n' >&2; exit 1; }
faults=0
for file in "${files[@]}"; do
  if refused "$file"; then
    printf 'The migration runner would refuse %s\n' "$file" >&2
    faults=$((faults + 1))
  fi
done
(( faults == 0 )) || exit 1
printf 'Migration guards passed for %d files.\n' "${#files[@]}"
