# Stage's schema, as one file

`stage-schema.sql` is stage Supabase's schema (supa-backoffice-stage), with no rows, for test suites that need the tables,
functions, grants and policies stage really has. The engine's `pg` suite is the first user: its builder replays
`migrations/full_schema.sql` and the deploy manifest, and from 344 on most entries fail on tables made outside the
manifest, so no CRM table and no `engine_*` table existed in its schema (GAP-1062, D1-28).

## What is in it

- Its first lines: the date, the supabase commit, and any migration that was applied on top of stage before the dump
  (merged here, not yet on stage).
- The extensions the schema needs (stage's, without pg_cron, pg_net, vault, pg_graphql, pg_stat_statements, pgjwt),
  and `auth.uid()`, `auth.role()`, `auth.jwt()` with stage's bodies.
- `public`, `sellton`, `sellton_internal`: `pg_dump --schema-only --no-owner`, grants kept. Not the runner's ledger
  (`sellton_migrations`), not `auth`, `storage` or any other Supabase schema.
- No rows: seed rows (for example `crm_providers`' `csv`) are not there. A test inserts what it needs.

## Loading it

Into an empty `supabase/postgres` (15.8, stage's version, or 17.6, the engine builder's), as `supabase_admin`:

```bash
psql -X -v ON_ERROR_STOP=1 -U supabase_admin -d postgres < operations/schema-dumps/stage-schema.sql
```

Checked on 2026-12-14 on both images: loads with no error; 231 tables; every function's grants and `SECURITY DEFINER`,
every table's grants and RLS flag and every policy of `public` equal stage's (916 lines compared). Two known
differences, both harmless: `crm_opt_out_secrets` shows "owner only" on stage and "default" in a copy (the same
access), and Postgres 17 adds its MAINTAIN privilege (`m`) to every table grant.

The file starts by clearing the image's default privileges in `public`: supabase/postgres grants every new object to
`anon` and `authenticated`, and pg_dump's grants only revoke from PUBLIC, so without it a copy would let the API roles
run functions stage keeps to `service_role`. Stage's own default privileges are set again at the file's end.

## Refreshing it

After migrations land on stage, or with a merged migration that is not on stage yet:

```bash
SSH_AUTH_SOCK=~/.ssh/claude-agent.sock ./operations/schema-dumps/dump-stage-schema.sh [migrations/next-release/NNN_*.sql ...]
```

It reads stage over SSH (read-only), loads it into a throwaway local container, applies the given files there,
dumps the copy and writes `stage-schema.sql`. It never writes to a real database, and refuses to write a file that
looks like it holds a key or a token. Production's schema is not dumped from here.
