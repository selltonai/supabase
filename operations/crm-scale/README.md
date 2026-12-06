# CRM scale proof (DB-13)

A to Z plan 9.7 ("no full scans in hot paths") and 9.9 (the proof, C74). No migration: a seed, a check and a cleanup.

| File | What it does |
|---|---|
| `seed_crm_scale.sql` | 2,000 made-up workspaces (`org_crmscale_0001` to `_2000`, names `[CRM scale] ...`), 100,000 deals, 300,000 deal people, 1,000,000 deal activities, people at example.com. One workspace of 20,000 deals (5 owners, 2 pipelines), nine of 2,000, the rest about 31. 70% open, 20% Won, 10% Lost. Open deals have `next_nurture_at` in 2030, so nothing is due today. Deals are `source_kind = 'import'` (467 queues no summary) and every scale `crm_jobs` row is deleted at the end. Refuses to run twice. |
| `check_crm_scale.sql` | Runs each hot query in one statement, counts the full scans of the big tables in that statement (`pg_stat_get_xact_numscans`, sequential scans in this transaction) and its time, prints one line per check and fails when a big table was scanned in full or a budget is passed. |
| `cleanup_crm_scale.sql` | Deletes every scale row (by the `org_crmscale_` and `u_crmscale_` prefixes) and prints the counts left (all zero). |
| `run_crm_scale_proof_rolled_back.sql` | Seed and check inside one transaction that is rolled back: nothing stays, no other session ever sees a row. The way to run it on a shared database. |

Budgets (plan 9.9): a board page under 300 ms, reply routing under 50 ms, a pipeline report under 1 s, the due follow-up workspaces under 5 s, the nightly rollups under 10 minutes. Hot paths checked (plan 9.7): the board (column counts and sums, a column page of 50 and its count, the health of a page of cards), reply routing, the play scope hold check (500 companies in one call) and the signal owners, the follow-up dispatcher and its claim, the job claim, the rollups and stage medians, the pipeline report, the dashboard cards and a deal report.

Not covered here: the signals scope (441, needs Brain tables), the webhook inbox and the resolver page write (lane I's 481 and 482; their QA-4 checks).

## Run

On a disposable database (this PC has no Docker; the lane runs it on Modal):

```
tests/run-crm-scale-proof.sh
```

On a shared database (stage), only on the main session's word, from this folder:

```
psql -v ON_ERROR_STOP=1 -f run_crm_scale_proof_rolled_back.sql
```

If the seed is ever committed instead (seed, then check), run `cleanup_crm_scale.sql` the same day.
